#import "ka.h"
#include <crt_externs.h>
#include <mach-o/dyld.h>
#include <spawn.h>
#include <float.h>
#include <sys/fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static NSString *const KAUpdateStoreRoot = @"/Users/Shared/Arc Alive";
static NSString *const kGateStepsDone = @"ARC_ALIVE_UPDATE_GATE_STEPS_DONE";
static NSString *const kRunLockFD = @"ARC_ALIVE_UPDATE_RUN_LOCK_FD";
static NSTimeInterval KAUpdateCheckInterval = 8 * 60 * 60;
static NSTimeInterval KAUpdateOverdueDelay = 20;
static NSTimeInterval KAUpdateCommitDelay = 45;
static NSTimeInterval KAUpdateCommitRetryDelay = 30;
static NSTimeInterval KAUpdateBackupRetryDelay = 10;
static const NSUInteger KAUpdateCommitRetries = 3;

static int gRunLockDescriptor = -1;
static BOOL gRunLockAdopted;
static NSString *gGateStoreRoot;
static BOOL gGateOwner;
static BOOL gLifecycleInstalled;
static dispatch_source_t gCheckTimer;
static NSMutableSet *gReapers;

#ifdef KA_UPDATE_GATE_TESTING
static NSString *gTestStoreRoot;
static NSString *gTestUserStateFile;
static BOOL gTestExecDisabled = YES;
static NSMutableArray *gTestNotices;
static NSMutableArray *gTestClearedRelaunchKeys;

void KAUpdateGateTestSetStoreRoot(NSString *root) {
    gTestStoreRoot = [root copy];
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
}
#endif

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

static NSMutableDictionary *KASanitizedUserState(NSDictionary *existing) {
    NSMutableDictionary *state = [NSMutableDictionary dictionaryWithObject:@1 forKey:@"version"];
    for (NSString *key in @[ @"version", @"last_engine_serial", @"clean_exit", @"relaunch_requested_at", @"last_activation", @"pending_notice", @"announced", @"profile_backup", @"profile_restore" ]) {
        id value = existing[key];
        if (value && value != [NSNull null]) state[key] = value;
    }
    if (!state[@"announced"]) state[@"announced"] = @{};
    return state;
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

static BOOL KAUpdateUserState(BOOL (^mutator)(NSMutableDictionary *state)) {
    NSString *path = KAUpdateUserStateFile();
    NSString *directory = path.stringByDeletingLastPathComponent;
    [[NSFileManager defaultManager] createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *lockPath = [path stringByAppendingPathExtension:@"lock"];
    int lockfd = open(lockPath.fileSystemRepresentation, O_RDWR | O_CREAT | O_NOFOLLOW, 0600);
    if (lockfd < 0) return NO;
    if (flock(lockfd, LOCK_EX) != 0) {
        close(lockfd);
        return NO;
    }
    NSMutableDictionary *state = KASanitizedUserState(KAReadJSONFile(path));
    BOOL changed = mutator ? mutator(state) : NO;
    BOOL ok = !changed || KAWriteJSONObject(state, path, 0600);
    flock(lockfd, LOCK_UN);
    close(lockfd);
    return ok;
}

static BOOL KAHasPendingProfileRestore(void) {
    NSDictionary *state = KAReadJSONFile(KAUpdateUserStateFile());
    id restore = state[@"profile_restore"];
    return restore && restore != [NSNull null];
}

static void KAGateNoticeAndQuit(NSString *message) {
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

static BOOL KAUpdateStoreOwnedByUser(NSString *root) {
    NSNumber *owner = KAReadJSONFile([root stringByAppendingPathComponent:@"store.json"])[@"owner_uid"];
    return [owner respondsToSelector:@selector(unsignedIntValue)] && owner.unsignedIntValue == getuid();
}

static NSArray *KAUpdateHelperArguments(NSArray *command, NSString *root) {
    NSMutableArray *arguments = [command mutableCopy];
    [arguments addObjectsFromArray:@[ @"--store", root,
                                      @"--user-state", KAUpdateUserStateFile(),
                                      @"--profile", KAUpdateProfileDirectory(),
                                      @"--backup-root", KAUpdateBackupRoot() ]];
    return arguments;
}

static char **KAUpdateEnvironment(void) {
    char **environment = *_NSGetEnviron();
    NSUInteger count = 0;
    for (char **entry = environment; entry && *entry; entry++) count++;
    char **result = calloc(count + 1, sizeof(char *));
    NSUInteger out = 0;
    for (NSUInteger i = 0; i < count; i++) {
        NSString *item = @(environment[i]);
        if ([item hasPrefix:kGateStepsDone] || [item hasPrefix:kRunLockFD]) continue;
        result[out++] = environment[i];
    }
    return result;
}

static void KAUpdateFreeArguments(char **arguments) {
    if (!arguments) return;
    for (NSUInteger i = 0; arguments[i]; i++) free(arguments[i]);
    free(arguments);
}

static pid_t KASpawnHelper(NSString *root, NSArray *command, BOOL detached, NSData **stdoutData) {
    NSString *helper = KAUpdateHelperPath(root);
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:helper]) {
        KALog(@"update gate: helper missing at %@", helper);
        return -1;
    }
    NSArray *arguments = KAUpdateHelperArguments(command, root);
    int inputPipe[2] = {-1, -1};
    if (!detached && pipe(inputPipe) != 0) return -1;

    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    if (detached) posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSID);
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    if (detached) {
        posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0);
        posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0);
    } else {
        posix_spawn_file_actions_addclose(&actions, inputPipe[0]);
        posix_spawn_file_actions_adddup2(&actions, inputPipe[1], STDOUT_FILENO);
        posix_spawn_file_actions_addclose(&actions, inputPipe[1]);
    }
    if (gRunLockDescriptor >= 0) posix_spawn_file_actions_addclose(&actions, gRunLockDescriptor);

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
    if (!detached) close(inputPipe[1]);
    if (rc != 0) {
        if (!detached) close(inputPipe[0]);
        KALog(@"update gate: could not spawn %@ (%d)", helper, rc);
        return -1;
    }

    if (detached) {
        if (!gReapers) gReapers = [NSMutableSet set];
        dispatch_source_t reaper = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, pid, DISPATCH_PROC_EXIT, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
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
        return pid;
    }

    NSMutableData *output = [NSMutableData data];
    uint8_t buffer[4096];
    while (true) {
        ssize_t count = read(inputPipe[0], buffer, sizeof(buffer));
        if (count > 0) [output appendBytes:buffer length:(NSUInteger)count];
        else if (count == 0) break;
        else if (errno != EINTR) break;
    }
    close(inputPipe[0]);
    int status = 0;
    while (waitpid(pid, &status, 0) < 0 && errno == EINTR) {
    }
    if (stdoutData) *stdoutData = [output copy];
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    return -2;
}

static NSDictionary *KAUpdateLastJSONObject(NSData *output) {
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

static int KARunHelper(NSString *root, NSArray *command, NSDictionary **object) {
    NSData *output = nil;
    int rc = KASpawnHelper(root, command, NO, &output);
    if (object) *object = KAUpdateLastJSONObject(output);
    return rc;
}

static BOOL KASpawnDetachedHelper(NSString *root, NSArray *command) {
    return KASpawnHelper(root, command, YES, NULL) > 0;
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
    int fd = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW);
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
    if (flock(fd, LOCK_SH) != 0) {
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

static void KASpawnAutomaticCheck(NSString *root) {
    NSMutableArray *command = [NSMutableArray arrayWithArray:@[ @"check", @"--kind", @"automatic", @"--channel", KAUpdateChannel() ]];
    id urls = KAConfigValue(@"updates.manifestURLs");
    if ([urls isKindOfClass:[NSArray class]]) {
        for (NSString *url in urls) {
            if ([url isKindOfClass:[NSString class]] && url.length) [command addObjectsFromArray:@[ @"--manifest-url", url ]];
        }
    }
    if (!KASpawnDetachedHelper(root, command)) KALog(@"update gate: automatic check did not start");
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
    KAInstallAutomaticCheckTimer(root);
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

    NSDictionary *userState = KAReadJSONFile(KAUpdateUserStateFile());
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
        usleep((useconds_t)(KAUpdateBackupRetryDelay * 1000000));
        rc = KARunHelper(root, @[ @"backup-profile" ], output);
    }
    return rc;
}

static BOOL KABackupResultUsable(NSDictionary *output) {
    NSString *result = output[@"result"];
    return [result isEqualToString:@"created"] || [result isEqualToString:@"present"] || [result isEqualToString:@"not_needed"];
}

static void KAClearArcRelaunchKeys(void) {
    NSArray *keys = @[ @"softwareUpdaterWillRelaunchApp", @"automaticUpdateWillRelaunchApp" ];
#ifdef KA_UPDATE_GATE_TESTING
    if (!gTestClearedRelaunchKeys) gTestClearedRelaunchKeys = [NSMutableArray array];
    [gTestClearedRelaunchKeys addObjectsFromArray:keys];
    return;
#else
    NSString *suite = [NSBundle mainBundle].bundleIdentifier;
    if (!suite.length) return;
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
    for (NSString *key in keys) {
        [defaults removeObjectForKey:key];
    }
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

    if (KAHasPendingProfileRestore()) {
        KAGateNoticeAndQuit(@"A profile restore after an update rollback did not finish. Arc cannot start safely until the restore is completed.");
    }

    if (!skipSteps) {
        if (owner) {
            int activateRC = KARunHelper(root, @[ @"activate" ], &activationOutput);
            report[@"activate_rc"] = @(activateRC);
            if (activationOutput) report[@"activate_result"] = activationOutput[@"result"];
            rollbackSeen = [activationOutput[@"result"] isEqualToString:@"rolled_back"];

            unsigned long long activeSerial = KAActiveEngineSerial(root);
            NSNumber *lastSerial = KAReadJSONFile(KAUpdateUserStateFile())[@"last_engine_serial"];
            BOOL needsBackup = activeSerial != 0 && (![lastSerial respondsToSelector:@selector(unsignedLongLongValue)] || lastSerial.unsignedLongLongValue != activeSerial);
            if (needsBackup) {
                NSDictionary *backupOutput = nil;
                int backupRC = KARunBackupWithRetry(root, &backupOutput);
                report[@"backup_rc"] = @(backupRC);
                if (backupOutput) report[@"backup_result"] = backupOutput[@"result"];
                if (!(backupRC == 0 && KABackupResultUsable(backupOutput))) {
                    NSDictionary *rollbackOutput = nil;
                    int rollbackRC = KARunHelper(root, @[ @"rollback" ], &rollbackOutput);
                    report[@"rollback_rc"] = @(rollbackRC);
                    if (rollbackOutput) report[@"rollback_result"] = rollbackOutput[@"result"];
                    if (!(rollbackRC == 0 && [rollbackOutput[@"result"] isEqualToString:@"rolled_back"])) {
                        KAGateNoticeAndQuit(@"Arc Alive could not protect your profile before starting an updated engine, and the update could not be rolled back.");
                    }
                    rollbackAfterBackupFailure = YES;
                    rollbackSeen = YES;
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

    if (KAHasPendingProfileRestore()) {
        KAGateNoticeAndQuit(@"A profile restore after an update rollback did not finish. Arc cannot start safely until the restore is completed.");
    }

    if (owner && rollbackSeen) KAClearArcRelaunchKeys();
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

void KAUpdateRelaunchAndQuit(void) {
    NSString *root = gGateStoreRoot ?: KAUpdateRoot();
    if (!gGateOwner) return;
    NSString *pid = [NSString stringWithFormat:@"%d", getpid()];
    if (!KASpawnDetachedHelper(root, @[ @"relaunch", @"--wait-pid", pid ])) {
        KALog(@"update gate: relaunch helper did not start");
        return;
    }
    Class applicationClass = objc_getClass("NSApplication");
    if (!applicationClass) return;
    id application = ((id (*)(id, SEL))objc_msgSend)(applicationClass, @selector(sharedApplication));
    if (!application) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        ((void (*)(id, SEL, id))objc_msgSend)(application, @selector(terminate:), nil);
    });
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
