#import "../src/ka.h"

void KALog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    fprintf(stderr, "[harness] %s\n", line.UTF8String);
}

NSString *KAArcSupportDir(void) { return @(getenv("KA_TEST_ARC_DIR")); }

#define KA_IMPORT_CLEANUP_TESTING 1
#include "../src/importcleanup.m"

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 4) {
            fprintf(stderr, "usage: importcleanup-harness check|launch SUPPORT ARCDIR\n");
            return 2;
        }
        NSString *support = @(argv[2]);
        NSString *arcDir = @(argv[3]);
        if (!strcmp(argv[1], "check")) {
            printf("%s\n", KAImportCleanupCheck(support, arcDir).UTF8String);
            return 0;
        }
        KAImportCleanupTestInstall(support, arcDir, 0.1);
        [[NSNotificationCenter defaultCenter] postNotificationName:@"NSApplicationDidFinishLaunchingNotification" object:nil];
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
        printf("%s\n", [[NSFileManager defaultManager] fileExistsAtPath:[support stringByAppendingPathComponent:@"import-pending.json"]] ? "pending" : "done");
        return 0;
    }
}
