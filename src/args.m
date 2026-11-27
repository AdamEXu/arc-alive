#import "ka.h"
#include <crt_externs.h>
#include <mach-o/dyld.h>
#include <unistd.h>

static const char *kReexecGuard = "ARC_KEEPALIVE_REEXEC";
static NSString *const kRulesSwitch = @"--host-resolver-rules=";

// Swift's synthesized main copies argc/argv before any of our code can extend
// them, so the only reliable way to add launch switches (which the app checks
// and forwards to the engine) is to exec ourselves again with them appended.
void KAInstallArgs(void) {
    if (getenv(kReexecGuard)) {
        unsetenv(kReexecGuard);
        KAUpdateGateFinalizeLaunch();
        return;
    }
    KACheckKeychain();
    int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    NSMutableArray<NSString *> *args = [NSMutableArray array];
    for (int i = 0; i < argc; i++) [args addObject:@(argv[i]) ?: @""];

    BOOL changed = NO;
    BOOL mock = KAMockKeychainEnabled();
    NSMutableArray *extra = [NSMutableArray array];
    id configured = KAConfigValue(@"extraArguments");
    if ([configured isKindOfClass:[NSArray class]]) [extra addObjectsFromArray:configured];
    if (mock) [extra addObject:KAMockKeychainSwitch];
    else if ([extra containsObject:KAMockKeychainSwitch]) {
        // Configs written before keychain.mode existed carry the switch.
        [extra removeObject:KAMockKeychainSwitch];
        KALog(@"ignoring %@ in extraArguments; set keychain.mode to \"mock\" to use it", KAMockKeychainSwitch);
    }
    for (NSString *a in extra) {
        if (![a isKindOfClass:[NSString class]] || [args containsObject:a]) continue;
        if (KAUpdateNativeUISelected() && [a isEqualToString:@"--disable-software-updater"]) continue;
        [args addObject:a];
        changed = YES;
    }

    NSString *rules = KAHostResolverRules();
    if (rules.length) {
        NSUInteger idx = [args indexOfObjectPassingTest:^BOOL(NSString *a, NSUInteger i, BOOL *stop) {
            return i > 0 && [a hasPrefix:kRulesSwitch];
        }];
        NSString *existing = idx == NSNotFound ? nil : [args[idx] substringFromIndex:kRulesSwitch.length];
        if (![existing hasPrefix:rules]) {
            // Chromium honours only the last instance of a switch, and its first
            // matching rule wins, so user rules are kept behind ours in one switch.
            NSString *merged = existing.length ? [NSString stringWithFormat:@"%@, %@", rules, existing] : rules;
            if (idx != NSNotFound) [args removeObjectAtIndex:idx];
            [args addObject:[kRulesSwitch stringByAppendingString:merged]];
            changed = YES;
        }
    }
    if (!changed) {
        KAUpdateGateFinalizeLaunch();
        return;
    }

    char path[PATH_MAX];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0) {
        KAUpdateGateFinalizeLaunch();
        return;
    }

    char **nargv = calloc(args.count + 1, sizeof(char *));
    for (NSUInteger i = 0; i < args.count; i++) nargv[i] = strdup(args[i].UTF8String);
    setenv(kReexecGuard, "1", 1);
    KAUpdateGatePrepareForReexec();
    execv(path, nargv);
    unsetenv(kReexecGuard);
    KAUpdateGateFinalizeLaunch();
    KALog(@"re-exec failed (%s); continuing without extra arguments", strerror(errno));
}
