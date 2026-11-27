#import "../src/ka.h"

void KALog(NSString *fmt, ...) {
    if (!getenv("KA_TEST_VERBOSE")) return;
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    fprintf(stderr, "[host] %s\n", line.UTF8String);
}

id KAConfigValue(NSString *keyPath) {
    if ([keyPath isEqualToString:@"updates.enabled"]) return @YES;
    if ([keyPath isEqualToString:@"updates.channel"]) return @"beta";
    if ([keyPath isEqualToString:@"updates.manifestURLs"]) return @[ @"https://example.invalid/m.json" ];
    return nil;
}

id KADefaultConfigValue(NSString *keyPath) {
    return nil;
}

BOOL KASwizzle(Class cls, SEL sel, id block, IMP *orig) {
    return NO;
}

#define KA_UPDATE_GATE_TESTING 1
#include "../src/updategate.m"
#include "../src/updateui.m"

static NSMutableArray *gFailures;

static void Check(BOOL condition, NSString *what) {
    if (!condition) [gFailures addObject:what];
}

static void SpinUntil(BOOL (^done)(void), NSTimeInterval timeout) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:timeout];
    while (!done() && [until timeIntervalSinceNow] > 0) [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) return 2;
        gFailures = [NSMutableArray array];
        NSString *store = @(argv[1]);
        KAUpdateGateTestSetStoreRoot(store);
        KAUpdateGateTestSetUserStateFile([store stringByAppendingPathComponent:@"../user-state.json"]);
        KAUpdateGateTestSetTiming(3600, 3600, 3600, 3600, 3600);
        KAUpdateGateSetNativeUI(YES);
        KAUpdateGateRunForTesting();
        KAUpdateGateFinalizeLaunch();
        Check(KAUpdateGateIsOwner(), @"store owned by this user");

        KAUpdateRealHost *host = [KAUpdateRealHost new];
        NSArray *command = [[host checkCommandForKind:@"manual"] arrayByAddingObject:@"--events"];
        Check([command isEqual:@[ @"check", @"--kind", @"manual", @"--channel", @"beta", @"--manifest-url", @"https://example.invalid/m.json", @"--events" ]], @"check command carries channel and manifest URLs");

        NSMutableArray *events = [NSMutableArray array];
        __block int exitCode = -100;
        __block BOOL mainThreadOnly = YES;
        [@"stream" writeToFile:[store stringByAppendingPathComponent:@"mode"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        id<KAUpdateHelperRun> run = [host runHelper:command onEvent:^(NSDictionary *event) {
            mainThreadOnly = mainThreadOnly && [NSThread isMainThread];
            [events addObject:event[@"event"] ?: @"?"];
        } onExit:^(int status) {
            mainThreadOnly = mainThreadOnly && [NSThread isMainThread];
            exitCode = status;
        }];
        Check(run != nil, @"helper started");
        SpinUntil(^BOOL { return exitCode != -100; }, 10);
        Check([events isEqual:@[ @"checking", @"update_found", @"result" ]], [NSString stringWithFormat:@"events in order, oversize line dropped, last line without newline kept: %@", events]);
        Check(exitCode == 3, [NSString stringWithFormat:@"exit status passed on (%d)", exitCode]);
        Check(mainThreadOnly, @"callbacks on the main thread");
        NSString *log = [NSString stringWithContentsOfFile:[store stringByAppendingPathComponent:@"helper-log"] encoding:NSUTF8StringEncoding error:nil];
        Check([log rangeOfString:@"check --kind manual --channel beta --manifest-url https://example.invalid/m.json --events --store"].location != NSNotFound, @"gate arguments appended");

        [events removeAllObjects];
        exitCode = -100;
        [@"wait" writeToFile:[store stringByAppendingPathComponent:@"mode"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
        run = [host runHelper:command onEvent:^(NSDictionary *event) {
            [events addObject:event[@"event"] ?: @"?"];
        } onExit:^(int status) {
            exitCode = status;
        }];
        SpinUntil(^BOOL { return events.count > 0; }, 10);
        [run cancel];
        SpinUntil(^BOOL { return exitCode != -100; }, 10);
        Check([events isEqual:@[ @"checking", @"result" ]], [NSString stringWithFormat:@"SIGTERM ends the run with a result: %@", events]);
        Check(exitCode == 0, @"cancelled helper exits cleanly");

        Check(!host.helperBusy, @"lock free");
        NSString *lockPath = [store stringByAppendingPathComponent:@"Staging/update.lock"];
        int fd = open(lockPath.fileSystemRepresentation, O_RDWR | O_CREAT, 0600);
        flock(fd, LOCK_EX);
        Check(host.helperBusy, @"lock held by another process is seen as busy");
        flock(fd, LOCK_UN);
        close(fd);
        Check(!host.helperBusy, @"lock released");

        Check([host spawnRelaunchWaiter], @"relaunch waiter spawned");
        NSString *pidText = [NSString stringWithFormat:@"relaunch --wait-pid %d --store", getpid()];
        SpinUntil(^BOOL {
            NSString *text = [NSString stringWithContentsOfFile:[store stringByAppendingPathComponent:@"helper-log"] encoding:NSUTF8StringEncoding error:nil];
            return [text rangeOfString:pidText].location != NSNotFound;
        }, 10);
        log = [NSString stringWithContentsOfFile:[store stringByAppendingPathComponent:@"helper-log"] encoding:NSUTF8StringEncoding error:nil];
        Check([log rangeOfString:pidText].location != NSNotFound, @"relaunch waiter gets this process id");

        for (NSString *failure in gFailures) fprintf(stderr, "FAIL %s\n", failure.UTF8String);
        if (gFailures.count) return 1;
        printf("update UI host tests passed\n");
        return 0;
    }
}
