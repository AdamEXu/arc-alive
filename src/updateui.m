#import "updatestandin.h"
#include "store_root.h"
#include <signal.h>
#include <sys/wait.h>

static const NSTimeInterval kUpdaterCreationGrace = 60;
static const NSUInteger kEventLineLimit = 1 << 20;

static BOOL gModeDecided;
static BOOL gNativeUI;
static BOOL gStandInCreated;
static BOOL gStandInStarted;
static BOOL gMinimalEntered;
static NSDictionary *gRewriteTable;
static NSString *gInstalledReleaseID;

static NSString *KANativeUIRefusal(void) {
    id enabled = KAConfigValue(@"updates.enabled");
    if ([enabled isKindOfClass:[NSNumber class]] && ![enabled boolValue]) return @"updates.enabled is false";
    id ui = KAConfigValue(@"updates.ui");
    if (ui && ![ui isEqual:@"arc"]) return [NSString stringWithFormat:@"updates.ui is %@", ui];
    NSInteger build = [[[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"] integerValue];
    NSArray *builds = KADefaultConfigValue(@"updates.nativeUI.arcBuilds");
    BOOL listed = NO;
    if ([builds isKindOfClass:[NSArray class]]) {
        for (id entry in builds) listed = listed || ([entry respondsToSelector:@selector(integerValue)] && [entry integerValue] == build);
    }
    if (!listed) return [NSString stringWithFormat:@"Arc build %ld is not verified for native update UI", (long)build];
    BOOL directory = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:ARC_ALIVE_STORE_ROOT isDirectory:&directory] || !directory) return @"no update store";
    NSString *reason = nil;
    @try {
        if (!KAUpdateSparkleClassesUsable(&reason)) return [@"self-test failed: " stringByAppendingString:reason ?: @"unknown"];
    } @catch (NSException *exception) {
        return [NSString stringWithFormat:@"self-test raised %@: %@", exception.name, exception.reason];
    }
    return nil;
}

void KAUpdateDecideUIMode(void) {
    if (gModeDecided) return;
    gModeDecided = YES;
    NSString *refusal = KANativeUIRefusal();
    gNativeUI = refusal == nil;
    KAUpdateGateSetNativeUI(gNativeUI);
    KALog(@"update ui: %@ mode%@", gNativeUI ? @"native" : @"minimal", refusal ? [NSString stringWithFormat:@" (%@)", refusal] : @"");
}

BOOL KAUpdateNativeUISelected(void) {
    return gNativeUI;
}

static void KAUpdateEnterMinimal(NSString *reason) {
    dispatch_block_t enter = ^{
        if (gMinimalEntered) return;
        gMinimalEntered = YES;
        KALog(@"update ui: minimal mode for the rest of this run (%@); updates stay automatic and silent", reason);
        KAUpdateStartMinimalChecks();
    };
    if ([NSThread isMainThread]) enter();
    else dispatch_async(dispatch_get_main_queue(), enter);
}

@interface KAUpdateHelperProcess : NSObject <KAUpdateHelperRun>
@property(atomic) pid_t pid;
@property(atomic) BOOL exited;
@end

@implementation KAUpdateHelperProcess
- (void)cancel {
    if (self.pid > 0 && !self.exited) kill(self.pid, SIGTERM);
}
@end

static void KADeliverLine(NSData *line, void (^onEvent)(NSDictionary *)) {
    if (!line.length) return;
    id object = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
    if (![object isKindOfClass:[NSDictionary class]]) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        onEvent(object);
    });
}

static void KAReadHelperEvents(KAUpdateHelperProcess *process, int fd, void (^onEvent)(NSDictionary *), void (^onExit)(int)) {
    dispatch_queue_t queue = dispatch_queue_create("arc-alive.update-events", DISPATCH_QUEUE_SERIAL);
    dispatch_async(queue, ^{
        NSMutableData *pending = [NSMutableData data];
        BOOL discarding = NO;
        uint8_t chunk[16384];
        while (true) {
            ssize_t count = read(fd, chunk, sizeof(chunk));
            if (count < 0 && errno == EINTR) continue;
            if (count <= 0) break;
            ssize_t start = 0;
            for (ssize_t i = 0; i < count; i++) {
                if (chunk[i] != '\n') continue;
                if (!discarding) {
                    [pending appendBytes:chunk + start length:(NSUInteger)(i - start)];
                    KADeliverLine(pending, onEvent);
                }
                pending = [NSMutableData data];
                discarding = NO;
                start = i + 1;
            }
            if (!discarding && start < count) [pending appendBytes:chunk + start length:(NSUInteger)(count - start)];
            if (pending.length > kEventLineLimit) {
                pending = [NSMutableData data];
                discarding = YES;
            }
        }
        if (!discarding) KADeliverLine(pending, onEvent);
        close(fd);
        int status = 0;
        while (waitpid(process.pid, &status, 0) < 0 && errno == EINTR) {
        }
        process.exited = YES;
        int code = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
        dispatch_async(dispatch_get_main_queue(), ^{
            onExit(code);
        });
    });
}

@interface KAUpdateRealHost : NSObject <KAUpdateHost>
@end

@implementation KAUpdateRealHost

- (NSString *)storeRoot {
    return KAUpdateGateStoreRoot();
}

- (BOOL)isStoreOwner {
    return KAUpdateGateIsOwner();
}

- (BOOL)helperBusy {
    return KAUpdateHelperLockBusy();
}

- (NSArray *)checkCommandForKind:(NSString *)kind {
    return KAUpdateCheckCommand(kind);
}

- (id<KAUpdateHelperRun>)runHelper:(NSArray *)command onEvent:(void (^)(NSDictionary *))onEvent onExit:(void (^)(int))onExit {
    int fd = -1;
    pid_t pid = KAUpdateSpawnEventHelper(command, &fd);
    if (pid <= 0 || fd < 0) return nil;
    KAUpdateHelperProcess *process = [KAUpdateHelperProcess new];
    process.pid = pid;
    KALog(@"update ui: helper %d started (%@)", pid, [command componentsJoinedByString:@" "]);
    KAReadHelperEvents(process, fd, onEvent, onExit);
    return process;
}

- (BOOL)spawnRelaunchWaiter {
    return KAUpdateSpawnRelaunchWaiter();
}

- (void)requestQuit {
    Class running = objc_getClass("NSRunningApplication");
    id current = running ? ((id(*)(id, SEL))objc_msgSend)(running, NSSelectorFromString(@"currentApplication")) : nil;
    if (current) ((BOOL(*)(id, SEL))objc_msgSend)(current, NSSelectorFromString(@"terminate"));
}

- (void)after:(NSTimeInterval)delay perform:(dispatch_block_t)block {
    dispatch_after(dispatch_walltime(NULL, (int64_t)(MAX(delay, 0) * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}

- (NSDictionary *)userState {
    return KAUpdateReadUserState();
}

- (void)mutateUserState:(BOOL (^)(NSMutableDictionary *))mutator {
    KAUpdateMutateUserState(mutator);
}

- (void)fallBackToMinimal:(NSString *)reason {
    KAUpdateEnterMinimal(reason);
}

- (id)defaults {
    return [NSUserDefaults standardUserDefaults];
}

- (NSDictionary *)hostInfo {
    return [NSBundle mainBundle].infoDictionary ?: @{};
}

- (void)updaterStarted {
    gStandInStarted = YES;
}

@end

static NSDictionary *KAActiveGeneration(void) {
    NSString *root = KAUpdateGateStoreRoot() ?: ARC_ALIVE_STORE_ROOT;
    NSData *data = [NSData dataWithContentsOfFile:[root stringByAppendingPathComponent:@"Active/generation.json"]];
    NSDictionary *generation = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    return [generation isKindOfClass:[NSDictionary class]] ? generation : nil;
}

NSString *KAUpdateInstalledReleaseID(void) {
    NSString *release = KAActiveGeneration()[@"release_id"];
    return [release isKindOfClass:[NSString class]] && release.length ? release : nil;
}

NSNumber *KAUpdateInstalledReleaseBuild(void) {
    NSNumber *build = KAActiveGeneration()[@"release_build"];
    return [build isKindOfClass:[NSNumber class]] && build.longLongValue > 0 ? build : nil;
}

static NSURL *KARewrittenURL(NSURL *url) {
    NSURL *target = KAUpdateRewriteURL(url, gRewriteTable, gInstalledReleaseID);
    if (target) KALog(@"update ui: link to %@ opened as %@", url.host, target.absoluteString);
    return target;
}

static id KARewriteNavigationTarget(id target) {
    if ([target isKindOfClass:[NSURL class]]) return KARewrittenURL(target) ?: target;
    if ([target isKindOfClass:[NSString class]]) return KARewrittenURL([NSURL URLWithString:target]).absoluteString ?: target;
    if ([target respondsToSelector:@selector(url)] && [target respondsToSelector:@selector(setUrl:)]) {
        id url = ((id(*)(id, SEL))objc_msgSend)(target, @selector(url));
        NSURL *rewritten = [url isKindOfClass:[NSURL class]] ? KARewrittenURL(url) : nil;
        if (rewritten) ((void (*)(id, SEL, id))objc_msgSend)(target, @selector(setUrl:), rewritten);
    }
    return target;
}

static NSString *KATypeShape(Method method) {
    NSMutableString *shape = [NSMutableString string];
    for (const char *c = method_getTypeEncoding(method); c && *c; c++) {
        if (*c >= '0' && *c <= '9') continue;
        [shape appendFormat:@"%c", *c == 'c' ? 'B' : *c];
    }
    return shape;
}

// The blocks below assume these argument types. A runtime or engine whose
// method has another shape keeps its own implementation: a wrong guess here
// would run on every page load.
static BOOL KASwizzleShaped(Class cls, SEL selector, NSString *shape, id block, IMP *original) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method) {
        KALog(@"update ui: link rewrite not installed, %s lacks %s", cls ? class_getName(cls) : "class", sel_getName(selector));
        return NO;
    }
    NSString *actual = KATypeShape(method);
    if (![actual isEqualToString:shape]) {
        KALog(@"update ui: link rewrite not installed, -[%s %s] has types %@", class_getName(cls), sel_getName(selector), actual);
        return NO;
    }
    return KASwizzle(cls, selector, block, original);
}

// "Download manually" goes through NSWorkspace; "What's New" and "Learn more
// about auto-updating" open an Arc tab and a Little Arc window, which reach
// the engine only through its navigation controller.
static void KAInstallURLRewrites(void) {
    NSMutableDictionary *table = [NSMutableDictionary dictionary];
    for (id source in @[ KADefaultConfigValue(@"updates.urlRewrites") ?: @{}, KAConfigValue(@"updates.urlRewrites") ?: @{} ]) {
        if ([source isKindOfClass:[NSDictionary class]]) [table addEntriesFromDictionary:source];
    }
    if (!table.count) return;
    gRewriteTable = [table copy];
    gInstalledReleaseID = KAUpdateInstalledReleaseID();

    Class workspace = objc_getClass("NSWorkspace");
    static IMP origOpen, origOpenConfiguration, origLoad, origLoadFull;
    SEL open = NSSelectorFromString(@"openURL:");
    KASwizzleShaped(workspace, open, @"B@:@", ^BOOL(id self, NSURL *url) {
        return ((BOOL(*)(id, SEL, id))origOpen)(self, open, KARewrittenURL(url) ?: url);
    }, &origOpen);
    SEL openConfiguration = NSSelectorFromString(@"openURL:configuration:completionHandler:");
    KASwizzleShaped(workspace, openConfiguration, @"v@:@@@?", ^(id self, NSURL *url, id configuration, id completion) {
        ((void (*)(id, SEL, id, id, id))origOpenConfiguration)(self, openConfiguration, KARewrittenURL(url) ?: url, configuration, completion);
    }, &origOpenConfiguration);

    Class navigation = objc_getClass("ArcWebContentsNavigationController");
    SEL load = NSSelectorFromString(@"load:initiatorOrigin:");
    KASwizzleShaped(navigation, load, @"@@:@@", ^id(id self, id target, id origin) {
        return ((id(*)(id, SEL, id, id))origLoad)(self, load, KARewriteNavigationTarget(target), origin);
    }, &origLoad);
    SEL loadFull = NSSelectorFromString(@"load:initiatorOrigin:transition:fromAddressBar:typedWithHttpScheme:");
    KASwizzleShaped(navigation, loadFull, @"@@:@@qBB", ^id(id self, id target, id origin, NSInteger transition, BOOL addressBar, BOOL typedHTTP) {
        return ((id(*)(id, SEL, id, id, NSInteger, BOOL, BOOL))origLoadFull)(self, loadFull, KARewriteNavigationTarget(target), origin, transition, addressBar, typedHTTP);
    }, &origLoadFull);
}

void KAInstallUpdateUI(void) {
    KAInstallURLRewrites();
    if (!gNativeUI) return;
    BOOL installed = KAUpdateInstallStandIn(^id<KAUpdateHost> {
        gStandInCreated = YES;
        return [KAUpdateRealHost new];
    }, ^(NSString *reason) {
        KAUpdateEnterMinimal(reason);
    });
    if (!installed) return;
    [[NSNotificationCenter defaultCenter] addObserverForName:@"NSApplicationDidFinishLaunchingNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kUpdaterCreationGrace * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (!gStandInStarted) KAUpdateEnterMinimal(gStandInCreated ? @"Arc did not start its updater" : @"Arc did not create its updater");
        });
    }];
}
