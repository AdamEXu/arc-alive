#import "../src/ka.h"

void KALog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    fprintf(stderr, "[harness] %s\n", line.UTF8String);
}

id KAConfigValue(NSString *keyPath) {
    if ([keyPath isEqualToString:@"updates.enabled"]) {
        const char *value = getenv("KA_TEST_UPDATES_ENABLED");
        return @(value && strcmp(value, "1") == 0);
    }
    if ([keyPath isEqualToString:@"updates.channel"]) return @"stable";
    if ([keyPath isEqualToString:@"updates.manifestURLs"]) return @[];
    return nil;
}

#define KA_UPDATE_GATE_TESTING 1
#include "../src/updategate.m"

static BOOL writeReport(id object, NSString *path) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:nil];
    return data && [data writeToFile:path atomically:YES];
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 5) {
            fprintf(stderr, "usage: updategate-harness run|lifecycle|reexec STORE USERSTATE REPORT\n");
            return 2;
        }
        NSString *mode = @(argv[1]);
        NSString *store = @(argv[2]);
        NSString *userState = @(argv[3]);
        NSString *reportPath = @(argv[4]);
        KAUpdateGateTestSetStoreRoot(store);
        KAUpdateGateTestSetUserStateFile(userState);
        if (getenv("KA_TEST_HELPER_PATH")) KAUpdateGateTestSetHelperPath(@(getenv("KA_TEST_HELPER_PATH")));
        KAUpdateGateTestSetTiming(0.05, 0.05, 0.05, 0.01, 0.1);
        const char *timeout = getenv("KA_TEST_HELPER_TIMEOUT");
        if (timeout) KAUpdateGateTestSetHelperTimeouts(atof(timeout), atof(timeout), atof(timeout), 0.2);
        if (getenv("KA_TEST_LEAK_FD")) {
            int fd = open("/dev/null", O_RDONLY);
            dup2(fd, 77);
        }
        if ([mode isEqualToString:@"reexec"]) KAUpdateGateTestSetExecEnabled(YES);
        NSDictionary *gate = KAUpdateGateRunForTesting();
        KAUpdateGateFinalizeLaunch();
        if ([mode isEqualToString:@"lifecycle"]) {
            KAUpdateGateTestLaunchFinished();
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.4]];
            KAUpdateGateTestWillTerminate();
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }
        NSMutableDictionary *report = [NSMutableDictionary dictionary];
        if (gate) report[@"gate"] = gate;
        report[@"notices"] = KAUpdateGateTestNotices() ?: @[];
        report[@"progress"] = KAUpdateGateTestProgressEvents() ?: @[];
        report[@"cleared_relaunch_keys"] = KAUpdateGateTestClearedRelaunchKeys() ?: @[];
        report[@"run_lock_adopted"] = @(KAUpdateGateTestRunLockAdopted());
        report[@"run_lock_cloexec"] = @(KAUpdateGateTestRunLockCloseOnExec());
        if (!writeReport(report, reportPath)) return 1;
        return 0;
    }
}
