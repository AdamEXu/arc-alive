#import "../src/ka.h"

void KALog(NSString *fmt, ...) {
    if (!getenv("KA_TEST_VERBOSE")) return;
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    fprintf(stderr, "[contract] %s\n", line.UTF8String);
}

id KAConfigValue(NSString *keyPath) {
    if ([keyPath isEqualToString:@"updates.enabled"]) return @YES;
    if ([keyPath isEqualToString:@"updates.channel"]) return @"stable";
    if ([keyPath isEqualToString:@"updates.manifestURLs"]) return @[];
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

static void Spin(NSTimeInterval seconds) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([until timeIntervalSinceNow] > 0) [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
}

static BOOL WriteObject(id object, NSString *path) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:nil];
    return data && [data writeToFile:path atomically:YES];
}

static BOOL Snapshot(NSString *userState, NSString *path) {
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    return [[NSFileManager defaultManager] copyItemAtPath:userState toPath:path error:nil];
}

static id Call(id object, NSString *selector) {
    return ((id(*)(id, SEL))objc_msgSend)(object, NSSelectorFromString(selector));
}

static KAUpdateSession *StartSession(void) {
    KAUpdateRealHost *host = [KAUpdateRealHost new];
    KAUpdateSession *session = [[KAUpdateSession alloc] initWithUpdater:[NSObject new] delegate:nil userDriver:nil host:host];
    [session startUpdater];
    Spin(1.4);
    return session;
}

static int Write(NSString *store, NSString *userState, NSString *out, NSString *corrupt) {
    KARecordLastActivation(store, nil);
    if (!Snapshot(userState, [out stringByAppendingPathComponent:@"activation.json"])) return 1;
    KAWriteCleanExit();
    if (!Snapshot(userState, [out stringByAppendingPathComponent:@"clean-exit.json"])) return 1;
    StartSession();
    if (!Snapshot(userState, [out stringByAppendingPathComponent:@"standin-1.json"])) return 1;
    StartSession();
    if (!Snapshot(userState, [out stringByAppendingPathComponent:@"standin-2.json"])) return 1;

    NSString *repairedDir = [out stringByAppendingPathComponent:@"repaired"];
    [[NSFileManager defaultManager] createDirectoryAtPath:repairedDir withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableDictionary *repairs = [NSMutableDictionary dictionary];
    for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:corrupt error:nil]) {
        if (![name hasSuffix:@".json"]) continue;
        NSString *input = [corrupt stringByAppendingPathComponent:name];
        [[NSFileManager defaultManager] removeItemAtPath:userState error:nil];
        [[NSFileManager defaultManager] removeItemAtPath:[userState stringByAppendingPathExtension:@"before-repair"] error:nil];
        [[NSFileManager defaultManager] copyItemAtPath:input toPath:userState error:nil];
        NSMutableArray *fields = [NSMutableArray array];
        KASanitizedUserStateReporting(KAReadJSONFile(input), fields);
        repairs[name] = fields;
        KARepairUserState();
        if (!Snapshot(userState, [repairedDir stringByAppendingPathComponent:name])) return 1;
        NSData *kept = [NSData dataWithContentsOfFile:[userState stringByAppendingPathExtension:@"before-repair"]];
        if (fields.count && ![kept isEqualToData:[NSData dataWithContentsOfFile:input]]) return 1;
    }
    return WriteObject(repairs, [out stringByAppendingPathComponent:@"repairs.json"]) ? 0 : 1;
}

static id OrNull(id value) {
    return value ?: [NSNull null];
}

static int Read(NSString *store, NSString *userState, NSString *reportPath) {
    NSMutableDictionary *report = [NSMutableDictionary dictionary];
    NSDictionary *raw = KAReadJSONFile(userState);
    NSMutableArray *repaired = [NSMutableArray array];
    NSDictionary *sanitized = KASanitizedUserStateReporting(raw, repaired);
    report[@"repaired"] = repaired;
    NSMutableDictionary *expected = [raw mutableCopy];
    if (!expected[@"announced"]) expected[@"announced"] = @{};
    report[@"user_state_unchanged"] = @([sanitized isEqual:expected]);
    report[@"pending_restore"] = @(KAHasPendingProfileRestore());
    report[@"recent_rollback_notice"] = @(KARecentRollbackNotice(store, nil));
    report[@"relaunch_activated_nothing"] = @(KARecentRelaunchActivatedNothing(nil));
    report[@"owner"] = @(KAUpdateStoreOwnedByUser(store));
    report[@"phase"] = OrNull(KAUpdateStatePhase(store));
    report[@"active_generation"] = @(KAActiveGenerationNumber(store));
    report[@"active_engine_serial"] = @(KAActiveEngineSerial(store));
    report[@"probation_activation"] = OrNull(KAProbationActivation(store));
    report[@"needs_profile_backup"] = @(KAProbationNeedsProfileBackup(store));

    KAUpdateSession *session = [[KAUpdateSession alloc] initWithUpdater:[NSObject new] delegate:nil userDriver:nil host:[KAUpdateRealHost new]];
    Call(session, @"refreshLastCheckDate");
    NSDate *lastCheck = session.lastUpdateCheckDate;
    report[@"last_check_at"] = lastCheck ? @([lastCheck timeIntervalSince1970]) : [NSNull null];
    report[@"staged_release"] = OrNull(Call(session, @"stagedRelease"));
    report[@"installed_release"] = OrNull(Call(session, @"installedRelease"));
    return WriteObject(report, reportPath) ? 0 : 1;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 5) {
            fprintf(stderr, "usage: state-contract-harness write STORE USERSTATE OUT CORRUPT | read STORE USERSTATE REPORT\n");
            return 2;
        }
        NSString *mode = @(argv[1]);
        NSString *store = @(argv[2]);
        NSString *userState = @(argv[3]);
        KAUpdateGateTestSetStoreRoot(store);
        KAUpdateGateTestSetUserStateFile(userState);
        gGateStoreRoot = store;
        gGateOwner = YES;
        if ([mode isEqualToString:@"write"] && argc >= 6) return Write(store, userState, @(argv[4]), @(argv[5]));
        if ([mode isEqualToString:@"read"]) return Read(store, userState, @(argv[4]));
        return 2;
    }
}
