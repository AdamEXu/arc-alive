#import "ka.h"

// After an import from another browser (arc-alive-import), the previous Arc
// profile waits in the Arc Alive folder until Arc has run with the imported
// data. 45 seconds after launch, if the imported spaces are still in the
// sidebar, it is deleted and the record removed. Nothing else is touched.

static NSTimeInterval KAImportHealthDelay = 45;
static NSString *const KAImportRecordName = @"import-pending.json";
static NSString *const KAImportAsidePrefix = @"Arc profile before import ";
static BOOL gImportObserverInstalled;

static NSString *KAImportSupportDir(void) {
    NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [base stringByAppendingPathComponent:@"Arc Alive"];
}

static NSString *KAStandardPath(NSString *path) {
    return path.stringByStandardizingPath.stringByResolvingSymlinksInPath;
}

static BOOL KAImportAsideIsSafe(NSString *aside, NSString *support) {
    if (![aside isKindOfClass:[NSString class]] || !aside.length || !aside.isAbsolutePath) return NO;
    if (![aside.lastPathComponent hasPrefix:KAImportAsidePrefix]) return NO;
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:aside error:nil];
    if (attributes && ![attributes[NSFileType] isEqualToString:NSFileTypeDirectory]) return NO;
    return [KAStandardPath(aside.stringByDeletingLastPathComponent) isEqualToString:KAStandardPath(support)];
}

static BOOL KAImportedDataHealthy(NSDictionary *record, NSString *arcDir) {
    NSString *profile = record[@"profile"];
    if (![profile isKindOfClass:[NSString class]] || ![KAStandardPath(profile) isEqualToString:KAStandardPath(arcDir)]) return NO;
    NSData *data = [NSData dataWithContentsOfFile:[arcDir stringByAppendingPathComponent:@"StorableSidebar.json"]];
    if (!data || ![[NSJSONSerialization JSONObjectWithData:data options:0 error:nil] isKindOfClass:[NSDictionary class]]) return NO;
    NSArray *spaces = record[@"space_ids"];
    if (![spaces isKindOfClass:[NSArray class]] || spaces.count == 0) return YES;
    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    for (NSString *space in spaces) {
        if ([space isKindOfClass:[NSString class]] && space.length && [text containsString:space]) return YES;
    }
    return NO;
}

// Returns what happened, for the log and the tests.
static NSString *KAImportCleanupCheck(NSString *support, NSString *arcDir) {
    NSString *recordPath = [support stringByAppendingPathComponent:KAImportRecordName];
    NSData *data = [NSData dataWithContentsOfFile:recordPath];
    if (!data) return @"no_record";
    NSDictionary *record = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![record isKindOfClass:[NSDictionary class]] || ![record[@"state"] isEqual:@"imported"]) return @"not_imported";
    if (!KAImportedDataHealthy(record, arcDir)) {
        KALog(@"import cleanup: imported data not found in the sidebar; keeping the previous profile");
        return @"unhealthy";
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    id aside = record[@"aside"];
    if ([aside isKindOfClass:[NSString class]] && [fm fileExistsAtPath:aside]) {
        if (!KAImportAsideIsSafe(aside, support)) {
            KALog(@"import cleanup: refusing to delete unexpected path %@", aside);
            return @"unsafe";
        }
        NSError *error = nil;
        if (![fm removeItemAtPath:aside error:&error]) {
            KALog(@"import cleanup: could not delete %@: %@", aside, error.localizedDescription);
            return @"delete_failed";
        }
        KALog(@"import cleanup: deleted the previous Arc profile %@", aside);
    }
    [fm removeItemAtPath:recordPath error:nil];
    return @"deleted";
}

static void KAInstallImportCleanupAt(NSString *support, NSString *arcDir) {
    if (gImportObserverInstalled) return;
    if (![[NSFileManager defaultManager] fileExistsAtPath:[support stringByAppendingPathComponent:KAImportRecordName]]) return;
    gImportObserverInstalled = YES;
    [[NSNotificationCenter defaultCenter] addObserverForName:@"NSApplicationDidFinishLaunchingNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(KAImportHealthDelay * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            KALog(@"import cleanup: %@", KAImportCleanupCheck(support, arcDir));
        });
    }];
}

void KAInstallImportCleanup(void) {
    KAInstallImportCleanupAt(KAImportSupportDir(), KAArcSupportDir());
}

#ifdef KA_IMPORT_CLEANUP_TESTING
void KAImportCleanupTestInstall(NSString *support, NSString *arcDir, double delay) {
    KAImportHealthDelay = delay;
    gImportObserverInstalled = NO;
    KAInstallImportCleanupAt(support, arcDir);
}
#endif
