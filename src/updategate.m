#import "ka.h"
#include "store_root.h"

#if defined(KA_UPDATE_GATE_TESTING) && !defined(KA_UPDATE_GATE_TEST_OVERRIDES)
#define KA_UPDATE_GATE_TEST_OVERRIDES 1
#endif
#include <crt_externs.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <float.h>
#include <poll.h>
#include <signal.h>
#include <sys/fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static NSString *const KAUpdateStoreRoot = ARC_ALIVE_STORE_ROOT;
static NSString *const kGateStepsDone = @"ARC_ALIVE_UPDATE_GATE_STEPS_DONE";
static NSString *const kRunLockFD = @"ARC_ALIVE_UPDATE_RUN_LOCK_FD";
static NSTimeInterval KAUpdateCheckInterval = 8 * 60 * 60;
static NSTimeInterval KAUpdateOverdueDelay = 20;
static NSTimeInterval KAUpdateCommitDelay = 45;
static NSTimeInterval KAUpdateCommitRetryDelay = 30;
static NSTimeInterval KAUpdateBackupRetryDelay = 10;
static const NSUInteger KAUpdateCommitRetries = 3;
static NSTimeInterval KAUpdateActivateTimeout = 120;
static NSTimeInterval KAUpdateProfileCopyTimeout = 15 * 60;
static NSTimeInterval KAUpdateHelperTimeout = 5 * 60;
static NSTimeInterval KAUpdateNoticeDelay = 3;
static NSTimeInterval KAUpdateLockWait = 30;
static NSTimeInterval KAUpdateUserStateLockWait = 5;
static const NSUInteger KAHelperOutputLimit = 1 << 20;

enum {
    KAHelperSpawnFailed = -1,
    KAHelperSignaled = -2,
    KAHelperTimedOut = -3,
};

static int gRunLockDescriptor = -1;
static BOOL gNativeUI;
static BOOL gRunLockAdopted;
static NSString *gGateStoreRoot;
static BOOL gGateOwner;
static BOOL gLifecycleInstalled;
static dispatch_source_t gCheckTimer;
static NSMutableSet *gReapers;
static CFAbsoluteTime gGateStartedAt;
static CFUserNotificationRef gProgressNotice;

#ifdef KA_UPDATE_GATE_TESTING
static NSString *gTestStoreRoot;
static NSString *gTestUserStateFile;
static NSString *gTestHelperPath;
static BOOL gTestExecDisabled = YES;
static NSMutableArray *gTestNotices;
static NSMutableArray *gTestClearedRelaunchKeys;
static NSMutableArray *gTestProgressEvents;
static BOOL gTestProgressShown;

void KAUpdateGateTestSetHelperTimeouts(double activate, double profileCopy, double other, double noticeDelay) {
    KAUpdateActivateTimeout = activate;
    KAUpdateProfileCopyTimeout = profileCopy;
    KAUpdateHelperTimeout = other;
    KAUpdateNoticeDelay = noticeDelay;
}

NSArray *KAUpdateGateTestProgressEvents(void) {
    return [gTestProgressEvents copy];
}

void KAUpdateGateTestSetStoreRoot(NSString *root) {
    gTestStoreRoot = [root copy];
}

void KAUpdateGateTestSetHelperPath(NSString *path) {
    gTestHelperPath = [path copy];
}

void KAUpdateGateTestSetUserStateFile(NSString *path) {
    gTestUserStateFile = [path copy];
}

void KAUpdateGateTestSetExecEnabled(BOOL enabled) {
    gTestExecDisabled = !enabled;
}

NSArray *KAUpdateGateTestNotices(void) {
    return [gTestNotices copy];
}

NSArray *KAUpdateGateTestClearedRelaunchKeys(void) {
    return [gTestClearedRelaunchKeys copy];
}

void KAUpdateGateTestSetTiming(double overdue, double commit, double commitRetry, double backupRetry, double checkInterval) {
    KAUpdateOverdueDelay = overdue;
    KAUpdateCommitDelay = commit;
    KAUpdateCommitRetryDelay = commitRetry;
    KAUpdateBackupRetryDelay = backupRetry;
    KAUpdateCheckInterval = checkInterval;
}

void KAUpdateGateTestReset(void) {
    gTestStoreRoot = nil;
    gTestUserStateFile = nil;
    gTestExecDisabled = YES;
    gTestNotices = nil;
    gTestClearedRelaunchKeys = nil;
    gTestProgressEvents = nil;
}
#endif

static void KAGateProgressTick(void) {
    if (gGateStartedAt == 0) return;
    if (CFAbsoluteTimeGetCurrent() - gGateStartedAt < KAUpdateNoticeDelay) return;
#ifdef KA_UPDATE_GATE_TESTING
    if (gTestProgressShown) return;
    gTestProgressShown = YES;
    if (!gTestProgressEvents) gTestProgressEvents = [NSMutableArray array];
    [gTestProgressEvents addObject:@"shown"];
#else
    if (gProgressNotice) return;
    NSDictionary *content = @{
        (__bridge NSString *)kCFUserNotificationAlertHeaderKey : @"Finishing an update",
        (__bridge NSString *)kCFUserNotificationAlertMessageKey : @"Arc will open in a moment."
    };
    SInt32 error = 0;
    gProgressNotice = CFUserNotificationCreate(kCFAllocatorDefault, 0, kCFUserNotificationPlainAlertLevel | kCFUserNotificationNoDefaultButtonFlag, &error,
                                               (__bridge CFDictionaryRef)content);
    if (!gProgressNotice) {
        KALog(@"update gate: progress notice failed (%d)", (int)error);
        gGateStartedAt = 0;
    }
#endif
}

static void KAGateProgressDone(void) {
    gGateStartedAt = 0;
#ifdef KA_UPDATE_GATE_TESTING
    if (gTestProgressShown) {
        gTestProgressShown = NO;
        [gTestProgressEvents addObject:@"withdrawn"];
    }
#else
    if (gProgressNotice) {
        CFUserNotificationCancel(gProgressNotice);
        CFRelease(gProgressNotice);
        gProgressNotice = NULL;
    }
#endif
}

static void KAGateSleep(NSTimeInterval seconds) {
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + seconds;
    while (true) {
        CFAbsoluteTime remaining = deadline - CFAbsoluteTimeGetCurrent();
        if (remaining <= 0) return;
        KAGateProgressTick();
        usleep((useconds_t)(MIN(remaining, 0.1) * 1000000));
    }
}

static NSString *KAUpdateRoot(void) {
#ifdef KA_UPDATE_GATE_TESTING
    if (gTestStoreRoot) return gTestStoreRoot;
#endif
    return KAUpdateStoreRoot;
}

static NSString *KAUpdateSupportDirectory(void) {
    NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [base stringByAppendingPathComponent:@"Arc Alive"];
}

static NSString *KAUpdateUserStateFile(void) {
#ifdef KA_UPDATE_GATE_TESTING
    if (gTestUserStateFile) return gTestUserStateFile;
#endif
    return [KAUpdateSupportDirectory() stringByAppendingPathComponent:@"user-state.json"];
}

static NSString *KAUpdateProfileDirectory(void) {
    NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [base stringByAppendingPathComponent:@"Arc"];
}

static NSString *KAUpdateBackupRoot(void) {
    return [KAUpdateSupportDirectory() stringByAppendingPathComponent:@"Profile Backups"];
}

static NSString *KAUpdateHelperPath(NSString *root) {
#ifdef KA_UPDATE_GATE_TESTING
    if (gTestHelperPath) return gTestHelperPath;
#endif
#ifdef KA_UPDATE_GATE_TEST_OVERRIDES
    NSString *environmentPath = NSProcessInfo.processInfo.environment[@"ARC_ALIVE_UPDATE_TEST_HELPER"];
    if (environmentPath.length) return environmentPath;
#endif
    return [root stringByAppendingPathComponent:@"Active/Runtime/bin/arc-alive-update"];
}

static NSDictionary *KAReadJSONFile(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [object isKindOfClass:[NSDictionary class]] ? object : nil;
}

static NSDateFormatter *KAUpdateDateFormatter(void) {
    static dispatch_once_t once;
    static NSDateFormatter *formatter;
    dispatch_once(&once, ^{
        formatter = [NSDateFormatter new];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss'Z'";
    });
    return formatter;
}

static NSString *KAUpdateDateString(NSDate *date) {
    return [KAUpdateDateFormatter() stringFromDate:date];
}

static NSDate *KAUpdateDate(NSString *string) {
    if (![string isKindOfClass:[NSString class]]) return nil;
    NSDate *date = [KAUpdateDateFormatter() dateFromString:string];
    if (date) return date;
    NSISO8601DateFormatter *formatter = [NSISO8601DateFormatter new];
    formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    return [formatter dateFromString:string];
}

// user-state.json is decoded by the helper's UserState (UserState.swift). A
// value of the wrong JSON type there makes every helper command fail, so the
// dylib keeps only values that decode exactly as the helper expects. Checks
// may be stricter than JSONDecoder, never looser.
static BOOL KAJSONIsBool(id value) {
    return [value isKindOfClass:[NSNumber class]] && CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID();
}

static BOOL KAJSONIsInteger(id value, BOOL unsignedOnly) {
    if (![value isKindOfClass:[NSNumber class]] || KAJSONIsBool(value)) return NO;
    const char *type = [value objCType];
    if (strcmp(type, @encode(double)) == 0 || strcmp(type, @encode(float)) == 0) return NO;
    if (strcmp(type, @encode(unsigned long long)) == 0) return unsignedOnly;
    return !unsignedOnly || [value longLongValue] >= 0;
}

static BOOL KAJSONIsDate(id value) {
    static dispatch_once_t once;
    static NSISO8601DateFormatter *formatter;
    dispatch_once(&once, ^{
        formatter = [NSISO8601DateFormatter new];
    });
    return [value isKindOfClass:[NSString class]] && [formatter dateFromString:value] != nil;
}

typedef NS_ENUM(NSInteger, KAField) { KAFieldString, KAFieldBool, KAFieldInt, KAFieldUInt, KAFieldDate };

static BOOL KAFieldValid(id value, KAField type) {
    switch (type) {
        case KAFieldString: return [value isKindOfClass:[NSString class]];
        case KAFieldBool: return KAJSONIsBool(value);
        case KAFieldInt: return KAJSONIsInteger(value, NO);
        case KAFieldUInt: return KAJSONIsInteger(value, YES);
        case KAFieldDate: return KAJSONIsDate(value);
    }
    return NO;
}

static NSDictionary *KASchemaRecord(id value, NSDictionary<NSString *, NSNumber *> *required, NSDictionary<NSString *, NSNumber *> *optional) {
    if (![value isKindOfClass:[NSDictionary class]]) return nil;
    NSMutableDictionary *record = [NSMutableDictionary dictionary];
    for (NSString *key in required) {
        if (!KAFieldValid(value[key], required[key].integerValue)) return nil;
        record[key] = value[key];
    }
    for (NSString *key in optional) {
        id field = value[key];
        if (!field || field == [NSNull null]) continue;
        if (!KAFieldValid(field, optional[key].integerValue)) return nil;
        record[key] = field;
    }
    return record;
}

static NSDictionary *KASchemaFingerprint(id value) {
    NSDictionary *fingerprint = KASchemaRecord(value, @{ @"algorithm" : @(KAFieldInt) }, nil);
    NSArray *entries = [value isKindOfClass:[NSDictionary class]] ? value[@"entries"] : nil;
    if (!fingerprint || ![entries isKindOfClass:[NSArray class]]) return nil;
    NSMutableArray *checked = [NSMutableArray array];
    for (id entry in entries) {
        NSDictionary *record = KASchemaRecord(entry,
                                              @{ @"path" : @(KAFieldString), @"exists" : @(KAFieldBool), @"type" : @(KAFieldString), @"size" : @(KAFieldInt),
                                                 @"inode" : @(KAFieldUInt), @"mtime_nanoseconds" : @(KAFieldInt) },
                                              @{ @"symlink_target" : @(KAFieldString) });
        if (!record) return nil;
        [checked addObject:record];
    }
    NSMutableDictionary *result = [fingerprint mutableCopy];
    result[@"entries"] = checked;
    return result;
}

static NSString *const KAUserStateInstallFailedScope = @"install_failed";

// Older stand-ins wrote {"rollback:<at>": true}; such entries move to the
// install_failed list.
static NSDictionary *KASchemaAnnounced(id value, BOOL *repaired) {
    if (!value || value == [NSNull null]) return @{};
    if (![value isKindOfClass:[NSDictionary class]]) {
        *repaired = YES;
        return @{};
    }
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    NSMutableArray *legacy = [NSMutableArray array];
    for (id key in (NSDictionary *)value) {
        id entry = value[key];
        if ([entry isKindOfClass:[NSArray class]]) {
            NSMutableArray *strings = [NSMutableArray array];
            for (id item in (NSArray *)entry) {
                if ([item isKindOfClass:[NSString class]]) [strings addObject:item];
                else *repaired = YES;
            }
            result[key] = strings;
            continue;
        }
        *repaired = YES;
        if ([key hasPrefix:@"rollback:"] || [key hasPrefix:@"relaunch:"]) [legacy addObject:key];
    }
    if (legacy.count) {
        NSMutableArray *list = [result[KAUserStateInstallFailedScope] mutableCopy] ?: [NSMutableArray array];
        for (NSString *key in [legacy sortedArrayUsingSelector:@selector(compare:)]) {
            if (![list containsObject:key]) [list addObject:key];
        }
        result[KAUserStateInstallFailedScope] = list;
    }
    return result;
}

static NSMutableDictionary *KASanitizedUserStateReporting(NSDictionary *existing, NSMutableArray *repaired) {
    NSMutableDictionary *state = [NSMutableDictionary dictionaryWithObject:@1 forKey:@"version"];
    if (![existing isKindOfClass:[NSDictionary class]]) existing = @{};
    id version = existing[@"version"];
    if (KAFieldValid(version, KAFieldInt)) state[@"version"] = version;
    else if (version && version != [NSNull null]) [repaired addObject:@"version"];

    NSDictionary *scalars = @{
        @"last_engine_serial" : @(KAFieldUInt),
        @"clean_exit" : @(KAFieldBool),
        @"relaunch_requested_at" : @(KAFieldDate),
    };
    for (NSString *key in scalars) {
        id value = existing[key];
        if (!value || value == [NSNull null]) continue;
        if (KAFieldValid(value, [scalars[key] integerValue])) state[key] = value;
        else [repaired addObject:key];
    }

    NSDictionary *records = @{
        @"last_activation" : @[
            @{ @"release_id" : @(KAFieldString), @"from_generation" : @(KAFieldInt), @"to_generation" : @(KAFieldInt), @"at" : @(KAFieldDate),
               @"trigger" : @(KAFieldString), @"announced" : @(KAFieldBool) },
            @{ @"build" : @(KAFieldUInt) }
        ],
        @"pending_notice" : @[ @{ @"kind" : @(KAFieldString), @"at" : @(KAFieldDate) }, @{ @"release_id" : @(KAFieldString) } ],
        @"profile_restore" : @[
            @{ @"backup_path" : @(KAFieldString), @"profile_path" : @(KAFieldString), @"temporary_path" : @(KAFieldString), @"aside_path" : @(KAFieldString),
               @"copy_complete" : @(KAFieldBool), @"current_moved_aside" : @(KAFieldBool), @"restored" : @(KAFieldBool) },
            @{}
        ],
    };
    for (NSString *key in records) {
        id value = existing[key];
        if (!value || value == [NSNull null]) continue;
        NSDictionary *record = KASchemaRecord(value, records[key][0], records[key][1]);
        if (record) state[key] = record;
        else [repaired addObject:key];
    }

    id backup = existing[@"profile_backup"];
    if (backup && backup != [NSNull null]) {
        NSMutableDictionary *record = [KASchemaRecord(backup,
                                                      @{ @"id" : @(KAFieldString), @"path" : @(KAFieldString), @"profile_path" : @(KAFieldString), @"engine_serial" : @(KAFieldUInt),
                                                         @"generation" : @(KAFieldInt), @"engine_name" : @(KAFieldString), @"created_at" : @(KAFieldDate) },
                                                      nil) mutableCopy];
        NSDictionary *fingerprint = KASchemaFingerprint(backup[@"fingerprint"]);
        if (record && fingerprint) {
            record[@"fingerprint"] = fingerprint;
            state[@"profile_backup"] = record;
        } else {
            [repaired addObject:@"profile_backup"];
        }
    }

    BOOL announcedRepaired = NO;
    state[@"announced"] = KASchemaAnnounced(existing[@"announced"], &announcedRepaired);
    if (announcedRepaired) [repaired addObject:@"announced"];
    return state;
}

static NSMutableDictionary *KASanitizedUserState(NSDictionary *existing) {
    return KASanitizedUserStateReporting(existing, [NSMutableArray array]);
}

static BOOL KAWriteJSONObject(NSDictionary *object, NSString *path, mode_t mode) {
    NSError *error = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:NSJSONWritingSortedKeys error:&error];
    if (!data) return NO;
    NSString *directory = path.stringByDeletingLastPathComponent;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *temporary = [directory stringByAppendingPathComponent:[NSString stringWithFormat:@".%@.%@.tmp", path.lastPathComponent, NSUUID.UUID.UUIDString]];
    int fd = open(temporary.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode);
    if (fd < 0) return NO;
    BOOL ok = NO;
    const uint8_t *bytes = data.bytes;
    NSUInteger written = 0;
    while (written < data.length) {
        ssize_t count = write(fd, bytes + written, data.length - written);
        if (count < 0) {
            if (errno == EINTR) continue;
            goto done;
        }
        written += (NSUInteger)count;
    }
    if (fchmod(fd, mode) != 0 || fsync(fd) != 0) goto done;
    if (rename(temporary.fileSystemRepresentation, path.fileSystemRepresentation) != 0) goto done;
    int dirfd = open(directory.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
    if (dirfd >= 0) {
        fsync(dirfd);
        close(dirfd);
    }
    ok = YES;
done:
    close(fd);
    if (!ok) unlink(temporary.fileSystemRepresentation);
    return ok;
}

static BOOL KAFlockWithin(int fd, int operation, NSTimeInterval seconds) {
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + seconds;
    while (flock(fd, operation | LOCK_NB) != 0) {
        if (errno != EWOULDBLOCK && errno != EINTR) return NO;
        if (CFAbsoluteTimeGetCurrent() >= deadline) return NO;
        KAGateProgressTick();
        usleep(20000);
    }
    return YES;
}

static BOOL KAWithUserStateLock(BOOL (^body)(NSString *path)) {
    NSString *path = KAUpdateUserStateFile();
    NSString *directory = path.stringByDeletingLastPathComponent;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *lockPath = [path stringByAppendingPathExtension:@"lock"];
    int lockfd = open(lockPath.fileSystemRepresentation, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0600);
    if (lockfd < 0) return NO;
    if (!KAFlockWithin(lockfd, LOCK_EX, KAUpdateUserStateLockWait)) {
        KALog(@"update gate: user-state lock not available");
        close(lockfd);
        return NO;
    }
    BOOL ok = body(path);
    flock(lockfd, LOCK_UN);
    close(lockfd);
    return ok;
}

static BOOL KAUpdateUserState(BOOL (^mutator)(NSMutableDictionary *state)) {
    return KAWithUserStateLock(^BOOL(NSString *path) {
        NSMutableDictionary *state = KASanitizedUserState(KAReadJSONFile(path));
        BOOL changed = mutator ? mutator(state) : NO;
        return !changed || KAWriteJSONObject(KASanitizedUserState(state), path, 0600);
    });
}

// Runs before the first helper command of a launch: a user-state.json the
// helper cannot decode would fail backup-profile and rollback, and the gate
// would refuse to start Arc.
static void KARepairUserState(void) {
    KAWithUserStateLock(^BOOL(NSString *path) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data) return YES;
        id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![object isKindOfClass:[NSDictionary class]]) {
            NSString *aside = [path stringByAppendingPathExtension:@"unreadable"];
            if (rename(path.fileSystemRepresentation, aside.fileSystemRepresentation) != 0) return NO;
            KALog(@"update gate: unreadable user-state.json moved to %@", aside.lastPathComponent);
            return YES;
        }
        NSMutableArray *repaired = [NSMutableArray array];
        NSDictionary *state = KASanitizedUserStateReporting(object, repaired);
        if (!repaired.count) return YES;
        NSString *original = [path stringByAppendingPathExtension:@"before-repair"];
        [data writeToFile:original atomically:YES];
        chmod(original.fileSystemRepresentation, 0600);
        BOOL written = KAWriteJSONObject(state, path, 0600);
        KALog(@"update gate: user-state.json %@ (%@ did not match the helper's format); original kept as %@", written ? @"repaired" : @"could not be repaired",
              [repaired componentsJoinedByString:@", "], original.lastPathComponent);
        return written;
    });
}

static BOOL KAHasPendingProfileRestore(void) {
    return KAUpdateReadUserState()[@"profile_restore"] != nil;
}

static void KAGateNoticeAndQuit(NSString *message) {
    KAGateProgressDone();
#ifdef KA_UPDATE_GATE_TESTING
    if (!gTestNotices) gTestNotices = [NSMutableArray array];
    [gTestNotices addObject:message];
    KALog(@"update gate: %@", message);
    exit(42);
#else
    KALog(@"update gate: %@", message);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CFUserNotificationDisplayAlert(0, kCFUserNotificationStopAlertLevel, NULL, NULL, NULL,
                                   CFSTR("Arc Alive cannot start"), (__bridge CFStringRef)message,
                                   CFSTR("Quit"), NULL, NULL, NULL);
#pragma clang diagnostic pop
    exit(1);
#endif
}

static int KAActiveGenerationNumber(NSString *root) {
    NSString *link = [root stringByAppendingPathComponent:@"Active"];
    NSError *error = nil;
    NSString *target = [[NSFileManager defaultManager] destinationOfSymbolicLinkAtPath:link error:&error];
    if (!target) return 0;
    return target.lastPathComponent.intValue;
}

static NSDictionary *KAActiveGenerationMetadata(NSString *root) {
    return KAReadJSONFile([root stringByAppendingPathComponent:@"Active/generation.json"]);
}

static unsigned long long KAActiveEngineSerial(NSString *root) {
    NSNumber *serial = KAActiveGenerationMetadata(root)[@"engine_serial"];
    return [serial respondsToSelector:@selector(unsignedLongLongValue)] ? serial.unsignedLongLongValue : 0;
}

static NSString *KAUpdateStatePhase(NSString *root) {
    NSString *phase = KAReadJSONFile([root stringByAppendingPathComponent:@"state.json"])[@"phase"];
    return [phase isKindOfClass:[NSString class]] ? phase : nil;
}

static BOOL KAPathSafeForUser(const char *path, BOOL directory) {
    struct stat status;
    if (lstat(path, &status) != 0) return NO;
    if (status.st_uid != getuid() || (status.st_mode & (S_IWGRP | S_IWOTH))) return NO;
    return directory ? S_ISDIR(status.st_mode) : S_ISREG(status.st_mode);
}

static BOOL KAUpdateStoreOwnedByUser(NSString *root) {
    if (!KAPathSafeForUser(root.fileSystemRepresentation, YES)) return NO;
    NSNumber *owner = KAReadJSONFile([root stringByAppendingPathComponent:@"store.json"])[@"owner_uid"];
    return [owner respondsToSelector:@selector(unsignedIntValue)] && owner.unsignedIntValue == getuid();
}

static NSString *KAUpdateCurrentExecutablePath(void) {
    char path[PATH_MAX];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0) return nil;
    char resolved[PATH_MAX];
    if (realpath(path, resolved)) return @(resolved);
    return @(path);
}

static NSArray *KAUpdateHelperArguments(NSArray *command, NSString *root) {
    NSMutableArray *arguments = [command mutableCopy];
    [arguments addObjectsFromArray:@[ @"--store", root,
                                      @"--user-state", KAUpdateUserStateFile(),
                                      @"--profile", KAUpdateProfileDirectory(),
                                      @"--backup-root", KAUpdateBackupRoot() ]];
    NSString *executable = KAUpdateCurrentExecutablePath();
    if (executable) [arguments addObjectsFromArray:@[ @"--arc-binary", executable ]];
#ifdef KA_UPDATE_GATE_TEST_OVERRIDES
    NSDictionary *environment = NSProcessInfo.processInfo.environment;
    NSString *rootKeys = environment[@"ARC_ALIVE_UPDATE_TEST_ROOT_KEYS"];
    if (rootKeys.length) {
        [arguments addObjectsFromArray:@[ @"--allow-insecure-localhost", @"--test-root-keys", rootKeys ]];
    }
#endif
    return arguments;
}

static BOOL KAEnvironmentEntryNamed(const char *entry, NSString *name) {
    const char *key = name.UTF8String;
    size_t length = strlen(key);
    return strncmp(entry, key, length) == 0 && entry[length] == '=';
}

static char **KAUpdateEnvironment(void) {
    char **environment = *_NSGetEnviron();
    NSUInteger count = 0;
    for (char **entry = environment; entry && *entry; entry++) count++;
    char **result = calloc(count + 1, sizeof(char *));
    NSUInteger out = 0;
    for (NSUInteger i = 0; i < count; i++) {
        if (KAEnvironmentEntryNamed(environment[i], kGateStepsDone) || KAEnvironmentEntryNamed(environment[i], kRunLockFD)) continue;
        result[out++] = environment[i];
    }
    return result;
}

static NSTimeInterval KAHelperTimeout(NSString *command) {
    if ([command isEqualToString:@"activate"]) return KAUpdateActivateTimeout;
    if ([command isEqualToString:@"backup-profile"] || [command isEqualToString:@"rollback"]) return KAUpdateProfileCopyTimeout;
    return KAUpdateHelperTimeout;
}

static void KAWatchDetachedChild(pid_t pid) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gReapers = [NSMutableSet set];
    });
    dispatch_source_t reaper = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, pid, DISPATCH_PROC_EXIT, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    if (!reaper) return;
    __weak dispatch_source_t weakReaper = reaper;
    @synchronized(gReapers) {
        [gReapers addObject:reaper];
    }
    dispatch_source_set_event_handler(reaper, ^{
        dispatch_source_t strongReaper = weakReaper;
        if (!strongReaper) return;
        int status = 0;
        while (waitpid(pid, &status, WNOHANG) > 0) {
        }
        dispatch_source_cancel(strongReaper);
    });
    dispatch_source_set_cancel_handler(reaper, ^{
        dispatch_source_t strongReaper = weakReaper;
        if (!strongReaper) return;
        @synchronized(gReapers) {
            [gReapers removeObject:strongReaper];
        }
    });
    dispatch_activate(reaper);
    int status = 0;
    if (waitpid(pid, &status, WNOHANG) == pid) dispatch_source_cancel(reaper);
}

static int KAWaitForHelper(pid_t pid, int outputFD, NSTimeInterval timeout, NSMutableData *output) {
    CFAbsoluteTime deadline = CFAbsoluteTimeGetCurrent() + timeout;
    int status = 0;
    BOOL exited = NO;
    BOOL open = YES;
    uint8_t buffer[4096];
    while (!exited) {
        if (open) {
            struct pollfd descriptor = {.fd = outputFD, .events = POLLIN};
            int ready = poll(&descriptor, 1, 100);
            if (ready > 0) {
                ssize_t count = read(outputFD, buffer, sizeof(buffer));
                if (count > 0) {
                    if (output.length < KAHelperOutputLimit) [output appendBytes:buffer length:(NSUInteger)count];
                } else if (count == 0 || (errno != EINTR && errno != EAGAIN)) {
                    open = NO;
                }
            }
        } else {
            usleep(50000);
        }
        pid_t waited = waitpid(pid, &status, WNOHANG);
        if (waited < 0 && errno == ECHILD) return KAHelperSignaled;
        if (waited == pid) exited = YES;
        if (exited) break;
        KAGateProgressTick();
        if (CFAbsoluteTimeGetCurrent() >= deadline) {
            KALog(@"update gate: helper %d did not finish in %.0f s; stopping it", pid, timeout);
            kill(pid, SIGKILL);
            for (int i = 0; i < 40; i++) {
                if (waitpid(pid, &status, WNOHANG) != 0) return KAHelperTimedOut;
                usleep(50000);
            }
            KAWatchDetachedChild(pid);
            return KAHelperTimedOut;
        }
    }
    if (open) {
        fcntl(outputFD, F_SETFL, fcntl(outputFD, F_GETFL) | O_NONBLOCK);
        while (output.length < KAHelperOutputLimit) {
            ssize_t count = read(outputFD, buffer, sizeof(buffer));
            if (count > 0) [output appendBytes:buffer length:(NSUInteger)count];
            else if (count < 0 && errno == EINTR) continue;
            else break;
        }
    }
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    return KAHelperSignaled;
}

static void KAUpdateFreeArguments(char **arguments) {
    if (!arguments) return;
    for (NSUInteger i = 0; arguments[i]; i++) free(arguments[i]);
    free(arguments);
}

static NSString *KAHelperForRoot(NSString *root, NSString *generation) {
    NSString *helper = generation ? [root stringByAppendingPathComponent:[NSString stringWithFormat:@"Generations/%@/Runtime/bin/arc-alive-update", generation]]
                                  : KAUpdateHelperPath(root);
    char resolvedRoot[PATH_MAX];
    char resolvedHelper[PATH_MAX];
    if (!realpath(root.fileSystemRepresentation, resolvedRoot) || !realpath(helper.fileSystemRepresentation, resolvedHelper)) {
        KALog(@"update gate: helper missing at %@", helper);
        return nil;
    }
    size_t rootLength = strlen(resolvedRoot);
    if (strncmp(resolvedHelper, resolvedRoot, rootLength) != 0 || resolvedHelper[rootLength] != '/' || !KAPathSafeForUser(resolvedRoot, YES)) {
        KALog(@"update gate: helper %s is not inside a store this account owns", resolvedHelper);
        return nil;
    }
    NSString *current = @(resolvedRoot);
    NSArray *components = [@(resolvedHelper + rootLength + 1) pathComponents];
    for (NSUInteger i = 0; i < components.count; i++) {
        current = [current stringByAppendingPathComponent:components[i]];
        if (!KAPathSafeForUser(current.fileSystemRepresentation, i + 1 < components.count)) {
            KALog(@"update gate: refusing helper; %@ is not owned by this account or is writable by others", current);
            return nil;
        }
    }
    if (access(resolvedHelper, X_OK) != 0) {
        KALog(@"update gate: helper %s is not executable", resolvedHelper);
        return nil;
    }
    return @(resolvedHelper);
}

static pid_t KAStartHelperProcess(NSString *helper, NSString *root, NSArray *command, BOOL newSession, BOOL captureOutput, int *outputFD) {
    if (!helper) return KAHelperSpawnFailed;
    NSArray *arguments = KAUpdateHelperArguments(command, root);
    int outputPipe[2] = {-1, -1};
    if (captureOutput) {
        if (pipe(outputPipe) != 0) return KAHelperSpawnFailed;
        fcntl(outputPipe[0], F_SETFD, FD_CLOEXEC);
        fcntl(outputPipe[1], F_SETFD, FD_CLOEXEC);
    }

    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    short flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK;
    if (newSession) flags |= POSIX_SPAWN_SETSID;
    posix_spawnattr_setflags(&attributes, flags);
    sigset_t noSignals;
    sigset_t allSignals;
    sigemptyset(&noSignals);
    sigfillset(&allSignals);
    sigdelset(&allSignals, SIGKILL);
    sigdelset(&allSignals, SIGSTOP);
    posix_spawnattr_setsigmask(&attributes, &noSignals);
    posix_spawnattr_setsigdefault(&attributes, &allSignals);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    if (captureOutput) {
        posix_spawn_file_actions_adddup2(&actions, outputPipe[1], STDOUT_FILENO);
    } else {
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
    }
    posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);

    char **argv = calloc(arguments.count + 2, sizeof(char *));
    argv[0] = strdup(helper.fileSystemRepresentation);
    for (NSUInteger i = 0; i < arguments.count; i++) argv[i + 1] = strdup([arguments[i] fileSystemRepresentation]);
    char **environment = KAUpdateEnvironment();
    pid_t pid = -1;
    int rc = posix_spawn(&pid, helper.fileSystemRepresentation, &actions, &attributes, argv, environment);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attributes);
    KAUpdateFreeArguments(argv);
    free(environment);
    if (captureOutput) close(outputPipe[1]);
    if (rc != 0) {
        if (captureOutput) close(outputPipe[0]);
        KALog(@"update gate: could not spawn %@ (%d)", helper, rc);
        return KAHelperSpawnFailed;
    }
    if (outputFD) *outputFD = captureOutput ? outputPipe[0] : -1;
    return pid;
}

static pid_t KASpawnHelperAt(NSString *helper, NSString *root, NSArray *command, BOOL detached, NSData **stdoutData) {
    int outputFD = -1;
    pid_t pid = KAStartHelperProcess(helper, root, command, detached, !detached, &outputFD);
    if (pid <= 0) return pid;

    if (detached) {
        KAWatchDetachedChild(pid);
        return pid;
    }

    NSMutableData *output = [NSMutableData data];
    int result = KAWaitForHelper(pid, outputFD, KAHelperTimeout(command.firstObject), output);
    close(outputFD);
    if (stdoutData) *stdoutData = [output copy];
    return result;
}

static NSDictionary *KAUpdateLastJSONObject(NSData *output) {
    if (!output.length) return nil;
    NSString *text = [[NSString alloc] initWithData:output encoding:NSUTF8StringEncoding];
    NSArray *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    for (NSInteger i = (NSInteger)lines.count - 1; i >= 0; i--) {
        NSString *line = lines[(NSUInteger)i];
        if (!line.length) continue;
        id object = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if ([object isKindOfClass:[NSDictionary class]]) return object;
    }
    return nil;
}

static int KARunHelperAt(NSString *helper, NSString *root, NSArray *command, NSDictionary **object) {
    NSData *output = nil;
    int rc = KASpawnHelperAt(helper, root, command, NO, &output);
    if (object) *object = KAUpdateLastJSONObject(output);
    return rc;
}

static int KARunHelper(NSString *root, NSArray *command, NSDictionary **object) {
    return KARunHelperAt(KAHelperForRoot(root, nil), root, command, object);
}

static BOOL KASpawnDetachedHelper(NSString *root, NSArray *command) {
    return KASpawnHelperAt(KAHelperForRoot(root, nil), root, command, YES, NULL) > 0;
}

static BOOL KAValidateRunLockDescriptor(int fd, NSString *root) {
    struct stat lockStatus;
    struct stat fileStatus;
    if (fd < 0 || fstat(fd, &lockStatus) != 0) return NO;
    if (lstat([root stringByAppendingPathComponent:@"run.lock"].fileSystemRepresentation, &fileStatus) != 0) return NO;
    return lockStatus.st_dev == fileStatus.st_dev && lockStatus.st_ino == fileStatus.st_ino;
}

static BOOL KAAdoptRunLock(NSString *root) {
    const char *value = getenv(kRunLockFD.UTF8String);
    if (!value) return NO;
    int fd = atoi(value);
    if (!KAValidateRunLockDescriptor(fd, root)) return NO;
    gRunLockDescriptor = fd;
    gRunLockAdopted = YES;
    return YES;
}

static BOOL KAAcquireRunLock(NSString *root) {
    if (gRunLockDescriptor >= 0 || KAAdoptRunLock(root)) return YES;
    NSString *path = [root stringByAppendingPathComponent:@"run.lock"];
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) {
        KALog(@"update gate: could not open run.lock (%d)", errno);
        return NO;
    }
    struct stat status;
    if (fstat(fd, &status) != 0 || (status.st_mode & S_IFMT) != S_IFREG) {
        close(fd);
        KALog(@"update gate: run.lock is not a regular file");
        return NO;
    }
    if (!KAFlockWithin(fd, LOCK_SH, KAUpdateLockWait)) {
        KALog(@"update gate: could not lock run.lock (%d)", errno);
        close(fd);
        return NO;
    }
    gRunLockDescriptor = fd;
    return YES;
}

void KAUpdateGatePrepareForReexec(void) {
    if (gRunLockDescriptor >= 0) {
        int flags = fcntl(gRunLockDescriptor, F_GETFD);
        if (flags >= 0) fcntl(gRunLockDescriptor, F_SETFD, flags & ~FD_CLOEXEC);
        setenv(kRunLockFD.UTF8String, [NSString stringWithFormat:@"%d", gRunLockDescriptor].UTF8String, 1);
    }
    setenv(kGateStepsDone.UTF8String, "1", 1);
}

void KAUpdateGateFinalizeLaunch(void) {
    if (gRunLockDescriptor >= 0) {
        int flags = fcntl(gRunLockDescriptor, F_GETFD);
        if (flags >= 0) fcntl(gRunLockDescriptor, F_SETFD, flags | FD_CLOEXEC);
    }
    unsetenv(kGateStepsDone.UTF8String);
    unsetenv(kRunLockFD.UTF8String);
}

static NSString *KAUpdateChannel(void) {
    id configured = KAConfigValue(@"updates.channel");
    return [configured isKindOfClass:[NSString class]] && [configured length] ? configured : @"stable";
}

static BOOL KAUpdateAutomaticChecksEnabled(void) {
    id enabled = KAConfigValue(@"updates.enabled");
    return ![enabled isKindOfClass:[NSNumber class]] || [enabled boolValue];
}

static void KAAppendManifestOptions(NSMutableArray *command) {
    [command addObjectsFromArray:@[ @"--channel", KAUpdateChannel() ]];
    id urls = KAConfigValue(@"updates.manifestURLs");
    if ([urls isKindOfClass:[NSArray class]]) {
        for (NSString *url in urls) {
            if ([url isKindOfClass:[NSString class]] && url.length) [command addObjectsFromArray:@[ @"--manifest-url", url ]];
        }
    }
}

NSArray *KAUpdateCheckCommand(NSString *kind) {
    NSMutableArray *command = [NSMutableArray arrayWithArray:@[ @"check", @"--kind", kind ]];
    KAAppendManifestOptions(command);
    return command;
}

static NSArray *KAUpdateActivateCommand(void) {
    NSMutableArray *command = [NSMutableArray arrayWithArray:@[ @"activate", @"--pid", [NSString stringWithFormat:@"%d", getpid()] ]];
    KAAppendManifestOptions(command);
    if (!KAUpdateAutomaticChecksEnabled()) [command addObject:@"--no-manifest-refresh"];
    return command;
}

static void KASpawnAutomaticCheck(NSString *root) {
    if (!KASpawnDetachedHelper(root, KAUpdateCheckCommand(@"automatic"))) KALog(@"update gate: automatic check did not start");
}

static void KAInstallAutomaticCheckTimer(NSString *root) {
    if (!KAUpdateAutomaticChecksEnabled() || gCheckTimer) return;
    NSTimeInterval delay = KAUpdateOverdueDelay;
    NSDictionary *state = KAReadJSONFile([root stringByAppendingPathComponent:@"state.json"]);
    NSDate *last = KAUpdateDate(state[@"last_check_at"]);
    if (last) {
        NSTimeInterval due = [last timeIntervalSinceReferenceDate] + KAUpdateCheckInterval;
        NSTimeInterval remaining = due - [NSDate timeIntervalSinceReferenceDate];
        if (remaining > 0) delay = remaining;
    }
    dispatch_queue_t queue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    gCheckTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(gCheckTimer, dispatch_walltime(NULL, (int64_t)(delay * NSEC_PER_SEC)), (uint64_t)(KAUpdateCheckInterval * NSEC_PER_SEC), (uint64_t)(60 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(gCheckTimer, ^{
        KASpawnAutomaticCheck(root);
    });
    dispatch_activate(gCheckTimer);
}

static void KAScheduleProbationCommit(NSString *root, NSUInteger attempt, NSTimeInterval delay) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (![KAUpdateStatePhase(root) isEqualToString:@"probation"]) return;
        NSDictionary *output = nil;
        int rc = KARunHelper(root, @[ @"commit" ], &output);
        if (rc == 3 && attempt < KAUpdateCommitRetries) {
            KAScheduleProbationCommit(root, attempt + 1, KAUpdateCommitRetryDelay);
            return;
        }
        KALog(@"update gate: commit finished rc=%d result=%@", rc, output[@"result"] ?: @"unknown");
    });
}

static void KAWriteCleanExit(void) {
    KAUpdateUserState(^BOOL(NSMutableDictionary *state) {
        state[@"clean_exit"] = @YES;
        return YES;
    });
}

static void KAInstallLifecycle(NSString *root, BOOL owner) {
    if (!owner || gLifecycleInstalled) return;
    gLifecycleInstalled = YES;
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserverForName:@"NSApplicationDidFinishLaunchingNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
        if ([KAUpdateStatePhase(root) isEqualToString:@"probation"]) KAScheduleProbationCommit(root, 0, KAUpdateCommitDelay);
    }];
    [center addObserverForName:@"NSApplicationWillTerminateNotification" object:nil queue:nil usingBlock:^(NSNotification *note) {
        KAWriteCleanExit();
    }];
    if (!gNativeUI) KAInstallAutomaticCheckTimer(root);
}

static BOOL KANumberEqual(id left, id right) {
    return [left respondsToSelector:@selector(unsignedLongLongValue)] && [right respondsToSelector:@selector(unsignedLongLongValue)] &&
           [left unsignedLongLongValue] == [right unsignedLongLongValue];
}

static void KARecordLastActivation(NSString *root, NSDictionary *activationOutput) {
    NSDictionary *stateFile = KAReadJSONFile([root stringByAppendingPathComponent:@"state.json"]);
    NSDictionary *activation = [stateFile[@"activation"] isKindOfClass:[NSDictionary class]] ? stateFile[@"activation"] : nil;
    BOOL fromOutput = [activationOutput[@"result"] isEqualToString:@"activated"];
    if (!fromOutput && ![KAUpdateStatePhase(root) isEqualToString:@"probation"]) return;
    if (!fromOutput && !activation) return;

    id fromGeneration = fromOutput ? activationOutput[@"from_generation"] : activation[@"from_generation"];
    id toGeneration = fromOutput ? activationOutput[@"to_generation"] : activation[@"to_generation"];
    if (!fromGeneration || !toGeneration) return;
    if (!KANumberEqual(toGeneration, @(KAActiveGenerationNumber(root)))) return;
    NSString *releaseID = fromOutput ? activationOutput[@"release_id"] : activation[@"release_id"];
    NSDictionary *generation = KAActiveGenerationMetadata(root);
    if (![releaseID isKindOfClass:[NSString class]] || !releaseID.length) releaseID = generation[@"release_id"];
    if (![releaseID isKindOfClass:[NSString class]] || !releaseID.length) return;

    NSDictionary *userState = KAUpdateReadUserState();
    NSDictionary *existing = [userState[@"last_activation"] isKindOfClass:[NSDictionary class]] ? userState[@"last_activation"] : nil;
    if (KANumberEqual(existing[@"from_generation"], fromGeneration) && KANumberEqual(existing[@"to_generation"], toGeneration)) return;

    NSDate *at = KAUpdateDate(activation[@"activated_at"]) ?: KAUpdateDate(activation[@"started_at"]) ?: [NSDate date];
    NSDate *relaunch = KAUpdateDate(userState[@"relaunch_requested_at"]);
    NSTimeInterval sinceRelaunch = relaunch ? [[NSDate date] timeIntervalSinceDate:relaunch] : DBL_MAX;
    NSString *trigger = sinceRelaunch >= 0 && sinceRelaunch <= 600 ? @"relaunch" : @"launch";
    NSMutableDictionary *record = [@{
        @"release_id" : releaseID,
        @"from_generation" : fromGeneration,
        @"to_generation" : toGeneration,
        @"at" : KAUpdateDateString(at),
        @"trigger" : trigger,
        @"announced" : @NO
    } mutableCopy];
    if ([generation[@"release_build"] respondsToSelector:@selector(unsignedLongLongValue)]) record[@"build"] = generation[@"release_build"];
    KAUpdateUserState(^BOOL(NSMutableDictionary *mutableState) {
        mutableState[@"last_activation"] = record;
        return YES;
    });
}

static int KARunBackupWithRetry(NSString *root, NSDictionary **output) {
    int rc = KARunHelper(root, @[ @"backup-profile" ], output);
    if (rc == 3) {
        KALog(@"update gate: profile backup lock busy; retrying");
        KAGateSleep(KAUpdateBackupRetryDelay);
        rc = KARunHelper(root, @[ @"backup-profile" ], output);
    }
    return rc;
}

static NSDictionary *KAProbationActivation(NSString *root) {
    NSDictionary *state = KAReadJSONFile([root stringByAppendingPathComponent:@"state.json"]);
    if (![state[@"phase"] isEqual:@"probation"]) return nil;
    NSDictionary *activation = state[@"activation"];
    return [activation isKindOfClass:[NSDictionary class]] ? activation : nil;
}

static BOOL KAProbationNeedsProfileBackup(NSString *root) {
    NSDictionary *activation = KAProbationActivation(root);
    if (!activation || activation[@"commit_started_at"]) return NO;
    if (!KANumberEqual(activation[@"to_generation"], @(KAActiveGenerationNumber(root)))) return NO;
    return !KANumberEqual(activation[@"from_engine_serial"], activation[@"to_engine_serial"]);
}

static BOOL KAHelperCouldNotRun(int rc) {
    return rc == KAHelperSpawnFailed || rc == KAHelperSignaled;
}

static int KARunRollback(NSString *root, NSDictionary **output) {
    NSDictionary *activation = KAProbationActivation(root);
    int rc = KARunHelper(root, @[ @"rollback" ], output);
    id previous = activation[@"from_generation"];
    if (KAHelperCouldNotRun(rc) && [previous respondsToSelector:@selector(intValue)] && [previous intValue] > 0) {
        KALog(@"update gate: active helper could not run rollback (%d); using generation %@", rc, previous);
        rc = KARunHelperAt(KAHelperForRoot(root, [NSString stringWithFormat:@"%d", [previous intValue]]), root, @[ @"rollback" ], output);
    }
    return rc;
}

static BOOL KARecentRollbackNotice(NSString *root, NSDictionary *activationOutput) {
    NSDictionary *userState = KAUpdateReadUserState();
    NSDictionary *notice = userState[@"pending_notice"];
    if (![notice isKindOfClass:[NSDictionary class]] || ![notice[@"kind"] isEqual:@"rollback"]) return NO;
    NSDate *at = KAUpdateDate(notice[@"at"]);
    NSTimeInterval age = at ? [[NSDate date] timeIntervalSinceDate:at] : -1;
    if (age < 0 || age > 600) return NO;
    if ([activationOutput[@"result"] isEqualToString:@"activated"]) return NO;

    NSDictionary *activation = [userState[@"last_activation"] isKindOfClass:[NSDictionary class]] ? userState[@"last_activation"] : nil;
    NSString *noticeRelease = [notice[@"release_id"] isKindOfClass:[NSString class]] ? notice[@"release_id"] : nil;
    NSString *activationRelease = [activation[@"release_id"] isKindOfClass:[NSString class]] ? activation[@"release_id"] : nil;
    BOOL failedActivation = noticeRelease && activationRelease && [noticeRelease isEqualToString:activationRelease];
    NSDate *activated = KAUpdateDate(activation[@"at"]);
    BOOL activeTarget = root && KANumberEqual(activation[@"to_generation"], @(KAActiveGenerationNumber(root)));
    if (!failedActivation && activeTarget && activated && [activated compare:at] != NSOrderedAscending) return NO;

    NSString *atText = [notice[@"at"] isKindOfClass:[NSString class]] ? notice[@"at"] : nil;
    NSString *key = atText ? [@"rollback:" stringByAppendingString:atText] : nil;
    NSArray *announced = [userState[@"announced"][KAUserStateInstallFailedScope] isKindOfClass:[NSArray class]] ? userState[@"announced"][KAUserStateInstallFailedScope] : nil;
    return !key || ![announced containsObject:key];
}

// Arc writes softwareUpdaterWillRelaunchApp before Install and Relaunch. A
// relaunch that activated nothing (deferred, discarded, failed) would show
// "Arc Updated!" for an update that was not installed.
static BOOL KARecentRelaunchActivatedNothing(NSDictionary *activationOutput) {
    if ([activationOutput[@"result"] isEqualToString:@"activated"]) return NO;
    NSDictionary *userState = KAUpdateReadUserState();
    NSDate *requested = KAUpdateDate(userState[@"relaunch_requested_at"]);
    NSTimeInterval age = requested ? [[NSDate date] timeIntervalSinceDate:requested] : -DBL_MAX;
    if (age < -60 || age > 600) return NO;
    NSDictionary *activation = [userState[@"last_activation"] isKindOfClass:[NSDictionary class]] ? userState[@"last_activation"] : nil;
    NSDate *activated = KAUpdateDate(activation[@"at"]);
    return !activated || [activated compare:requested] == NSOrderedAscending;
}

static BOOL KABackupResultUsable(NSDictionary *output) {
    NSString *result = output[@"result"];
    return [result isEqualToString:@"created"] || [result isEqualToString:@"present"] || [result isEqualToString:@"not_needed"];
}

static void KAClearArcRelaunchKeys(void) {
    // Arc resets automaticUpdateWillRelaunchApp itself at launch; only this key
    // would announce "Arc Updated!" for an update that was rolled back.
    NSArray *keys = @[ @"softwareUpdaterWillRelaunchApp" ];
#ifdef KA_UPDATE_GATE_TESTING
    if (!gTestClearedRelaunchKeys) gTestClearedRelaunchKeys = [NSMutableArray array];
    [gTestClearedRelaunchKeys addObjectsFromArray:keys];
    return;
#else
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    for (NSString *key in keys) {
        [defaults removeObjectForKey:key];
    }
    [defaults synchronize];
#endif
}

static void KAReexecCurrentImage(void) {
#ifdef KA_UPDATE_GATE_TESTING
    if (gTestExecDisabled) return;
#endif
    char path[PATH_MAX];
    uint32_t size = sizeof(path);
    if (_NSGetExecutablePath(path, &size) != 0) return;
    int argc = *_NSGetArgc();
    char **argv = *_NSGetArgv();
    (void)argc;
    KAUpdateGatePrepareForReexec();
    execv(path, argv);
    KALog(@"update gate: re-exec failed (%d)", errno);
    KAGateNoticeAndQuit(@"Arc Alive activated an update but could not restart Arc on the updated engine.");
}

static NSMutableDictionary *KAUpdateGateRun(NSString *root) {
    NSMutableDictionary *report = [NSMutableDictionary dictionary];
    BOOL isDirectory = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:root isDirectory:&isDirectory] || !isDirectory) {
        report[@"skipped"] = @"no_store";
        return report;
    }

    BOOL owner = KAUpdateStoreOwnedByUser(root);
    BOOL skipSteps = getenv(kGateStepsDone.UTF8String) != NULL;
    int startingGeneration = KAActiveGenerationNumber(root);
    NSDictionary *activationOutput = nil;
    BOOL rollbackAfterBackupFailure = NO;
    BOOL rollbackSeen = NO;
    report[@"owner"] = @(owner);
    report[@"reexec_skip"] = @(skipSteps);
    gGateStoreRoot = [root copy];
    gGateOwner = owner;

    if (!skipSteps) {
        if (owner) {
            gGateStartedAt = CFAbsoluteTimeGetCurrent();
            KARepairUserState();
            int activateRC = KARunHelper(root, KAUpdateActivateCommand(), &activationOutput);
            report[@"activate_rc"] = @(activateRC);
            if (activationOutput) report[@"activate_result"] = activationOutput[@"result"];
            rollbackSeen = [activationOutput[@"result"] isEqualToString:@"rolled_back"];

            unsigned long long activeSerial = KAActiveEngineSerial(root);
            NSNumber *lastSerial = KAUpdateReadUserState()[@"last_engine_serial"];
            BOOL needsBackup = activeSerial != 0 && (![lastSerial respondsToSelector:@selector(unsignedLongLongValue)] || lastSerial.unsignedLongLongValue != activeSerial);
            if (needsBackup) {
                NSDictionary *backupOutput = nil;
                int backupRC = KARunBackupWithRetry(root, &backupOutput);
                report[@"backup_rc"] = @(backupRC);
                if (backupOutput) report[@"backup_result"] = backupOutput[@"result"];
                if (!(backupRC == 0 && KABackupResultUsable(backupOutput))) {
                    if (KAProbationNeedsProfileBackup(root)) {
                        NSDictionary *rollbackOutput = nil;
                        int rollbackRC = KARunRollback(root, &rollbackOutput);
                        report[@"rollback_rc"] = @(rollbackRC);
                        if (rollbackOutput) report[@"rollback_result"] = rollbackOutput[@"result"];
                        if (!(rollbackRC == 0 && [rollbackOutput[@"result"] isEqualToString:@"rolled_back"])) {
                            KAGateNoticeAndQuit(rollbackRC == 3 || backupRC == 3
                                                    ? @"Arc is finishing an update while it is open in another account on this Mac. Quit Arc in the other account, then open Arc again."
                                                    : @"Arc Alive could not protect your profile before starting an updated engine, and the update could not be rolled back.");
                        }
                        rollbackAfterBackupFailure = YES;
                        rollbackSeen = YES;
                    } else {
                        KALog(@"update gate: profile backup failed (%d) with no engine change in probation; continuing", backupRC);
                    }
                }
            }
        }
        KAAcquireRunLock(root);
        if (owner && [KAUpdateStatePhase(root) isEqualToString:@"probation"]) {
            NSString *pid = [NSString stringWithFormat:@"%d", getpid()];
            if (!KASpawnDetachedHelper(root, @[ @"supervise", @"--pid", pid ])) KALog(@"update gate: supervisor did not start");
        }
    } else {
        KAAcquireRunLock(root);
    }
    KAGateProgressDone();

    if (KAHasPendingProfileRestore()) {
        KAGateNoticeAndQuit(@"A profile restore after an update rollback did not finish. Arc cannot start safely until the restore is completed.");
    }

    if (owner && (rollbackSeen || KARecentRollbackNotice(root, activationOutput) || (!skipSteps && KARecentRelaunchActivatedNothing(activationOutput)))) KAClearArcRelaunchKeys();
    if (owner) KARecordLastActivation(root, activationOutput);
    KAUpdateGatePrepareForReexec();
    KAInstallLifecycle(root, owner);

    int endingGeneration = KAActiveGenerationNumber(root);
    report[@"starting_generation"] = @(startingGeneration);
    report[@"ending_generation"] = @(endingGeneration);
    if (!skipSteps && startingGeneration > 0 && endingGeneration > 0 && (endingGeneration != startingGeneration || rollbackAfterBackupFailure)) {
        report[@"reexec"] = @YES;
        KAReexecCurrentImage();
    }
    return report;
}

void KAInstallUpdateGate(void) {
    KAUpdateGateRun(KAUpdateRoot());
}

void KAUpdateGateSetNativeUI(BOOL native) {
    gNativeUI = native;
}

void KAUpdateStartMinimalChecks(void) {
    if (!gGateOwner || !gGateStoreRoot || !gLifecycleInstalled) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        KAInstallAutomaticCheckTimer(gGateStoreRoot);
    });
}

NSString *KAUpdateGateStoreRoot(void) {
    return gGateStoreRoot;
}

BOOL KAUpdateGateIsOwner(void) {
    return gGateOwner;
}

pid_t KAUpdateSpawnEventHelper(NSArray *command, int *outputFD) {
    NSString *root = gGateStoreRoot;
    if (!gGateOwner || !root) return KAHelperSpawnFailed;
    return KAStartHelperProcess(KAHelperForRoot(root, nil), root, command, YES, YES, outputFD);
}

BOOL KAUpdateSpawnRelaunchWaiter(void) {
    NSString *root = gGateStoreRoot;
    if (!gGateOwner || !root) return NO;
    NSString *pid = [NSString stringWithFormat:@"%d", getpid()];
    if (!KASpawnDetachedHelper(root, @[ @"relaunch", @"--wait-pid", pid ])) {
        KALog(@"update gate: relaunch helper did not start");
        return NO;
    }
    return YES;
}

BOOL KAUpdateHelperLockBusy(void) {
    NSString *root = gGateStoreRoot;
    if (!root) return NO;
    NSString *path = [root stringByAppendingPathComponent:@"Staging/update.lock"];
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return NO;
    BOOL busy = NO;
    if (flock(fd, LOCK_EX | LOCK_NB) == 0) {
        flock(fd, LOCK_UN);
    } else {
        busy = errno == EWOULDBLOCK;
    }
    close(fd);
    return busy;
}

NSDictionary *KAUpdateReadUserState(void) {
    return KASanitizedUserState(KAReadJSONFile(KAUpdateUserStateFile()));
}

BOOL KAUpdateMutateUserState(BOOL (^mutator)(NSMutableDictionary *state)) {
    return KAUpdateUserState(mutator);
}

#ifdef KA_UPDATE_GATE_TESTING
NSDictionary *KAUpdateGateRunForTesting(void) {
    return KAUpdateGateRun(KAUpdateRoot());
}

BOOL KAUpdateGateTestRunLockAdopted(void) {
    return gRunLockAdopted;
}

BOOL KAUpdateGateTestRunLockCloseOnExec(void) {
    if (gRunLockDescriptor < 0) return NO;
    int flags = fcntl(gRunLockDescriptor, F_GETFD);
    return flags >= 0 && (flags & FD_CLOEXEC) != 0;
}

void KAUpdateGateTestLaunchFinished(void) {
    [[NSNotificationCenter defaultCenter] postNotificationName:@"NSApplicationDidFinishLaunchingNotification" object:nil];
}

void KAUpdateGateTestWillTerminate(void) {
    [[NSNotificationCenter defaultCenter] postNotificationName:@"NSApplicationWillTerminateNotification" object:nil];
}
#endif
