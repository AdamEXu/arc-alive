#import "../src/updatestandin.h"
#include <dlfcn.h>

static NSMutableArray<NSString *> *gLog;
static NSMutableArray<NSString *> *gFailures;
static NSString *gCurrentTest;
static NSMutableArray<NSString *> *gKALines;

void KALog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    [gKALines addObject:line];
    if (getenv("KA_TEST_VERBOSE")) fprintf(stderr, "[stand-in] %s\n", line.UTF8String);
}

static void Record(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void Record(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    if (![NSThread isMainThread]) line = [line stringByAppendingString:@" [background]"];
    [gLog addObject:line];
}

static NSString *ItemSummary(id item) {
    return item ? [item valueForKey:@"displayVersionString"] : @"nil";
}

static NSString *ErrorSummary(NSError *error) {
    return [NSString stringWithFormat:@"%@ %ld", error.domain, (long)error.code];
}

#ifndef KA_TEST_REAL_SPARKLE

@interface SUStandardVersionComparator : NSObject
+ (instancetype)defaultComparator;
- (NSComparisonResult)compareVersion:(NSString *)a toVersion:(NSString *)b;
@end

@implementation SUStandardVersionComparator
+ (instancetype)defaultComparator {
    static id shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [self new]; });
    return shared;
}
- (NSComparisonResult)compareVersion:(NSString *)a toVersion:(NSString *)b {
    return [a compare:b options:NSNumericSearch];
}
@end

@interface SPUAppcastItemStateResolver : NSObject
- (instancetype)initWithHostVersion:(NSString *)host applicationVersionComparator:(id)app standardVersionComparator:(id)standard;
@property(copy) NSString *hostVersion;
@end

@implementation SPUAppcastItemStateResolver
- (instancetype)initWithHostVersion:(NSString *)host applicationVersionComparator:(id)app standardVersionComparator:(id)standard {
    if ((self = [super init])) _hostVersion = [host copy];
    return self;
}
@end

@interface SUAppcastItem : NSObject
@property(copy) NSString *title, *versionString, *displayVersionString, *itemDescription, *minimumSystemVersion, *channel;
@property(strong) NSURL *fileURL, *fullReleaseNotesURL;
@property unsigned long long contentLength;
@property(getter=isCriticalUpdate) BOOL criticalUpdate;
@property(getter=isMajorUpgrade) BOOL majorUpgrade;
@end

@implementation SUAppcastItem
- (instancetype)initWithDictionary:(NSDictionary *)d relativeToURL:(NSURL *)base failureReason:(NSString **)reason {
    if (!(self = [super init])) return nil;
    _title = d[@"title"];
    _versionString = d[@"sparkle:version"];
    _displayVersionString = d[@"sparkle:shortVersionString"];
    _itemDescription = d[@"description"];
    _fileURL = [NSURL URLWithString:d[@"enclosure"][@"url"]];
    _contentLength = [d[@"enclosure"][@"length"] longLongValue];
    _criticalUpdate = d[@"sparkle:criticalUpdate"] != nil;
    _minimumSystemVersion = d[@"sparkle:minimumSystemVersion"];
    _fullReleaseNotesURL = [NSURL URLWithString:d[@"sparkle:fullReleaseNotesLink"] ?: @""];
    return self;
}
@end

@interface SUAppcast : NSObject
@property(copy) NSArray *items;
@end

@implementation SUAppcast
- (instancetype)initWithXMLData:(NSData *)data relativeToURL:(NSURL *)base stateResolver:(id)resolver signingValidationStatus:(NSInteger)status error:(NSError **)error {
    if (!(self = [super init])) return nil;
    NSXMLDocument *document = [[NSXMLDocument alloc] initWithData:data options:0 error:error];
    NSMutableArray *items = [NSMutableArray array];
    for (NSXMLElement *element in [document nodesForXPath:@"//item" error:nil]) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        for (NSXMLNode *child in element.children) {
            if (child.kind != NSXMLElementKind) continue;
            if ([child.name isEqualToString:@"enclosure"]) {
                NSXMLElement *enclosure = (NSXMLElement *)child;
                d[@"enclosure"] = @{ @"url" : [enclosure attributeForName:@"url"].stringValue ?: @"", @"length" : [enclosure attributeForName:@"length"].stringValue ?: @"0" };
            } else {
                d[child.name] = child.stringValue ?: @"";
            }
        }
        [items addObject:[[SUAppcastItem alloc] initWithDictionary:d relativeToURL:base failureReason:NULL]];
    }
    _items = items;
    return self;
}
@end

@interface SPUUserUpdateState : NSObject
@property(readonly) NSInteger stage;
@property(readonly) BOOL userInitiated;
@end

@implementation SPUUserUpdateState
- (instancetype)initWithStage:(NSInteger)stage userInitiated:(BOOL)userInitiated {
    if ((self = [super init])) {
        _stage = stage;
        _userInitiated = userInitiated;
    }
    return self;
}
@end

@interface SPUUpdater : NSObject
@end

@implementation SPUUpdater {
    NSBundle *_hostBundle;
}
- (instancetype)initWithHostBundle:(NSBundle *)host applicationBundle:(NSBundle *)app userDriver:(id)driver delegate:(id)delegate {
    if ((self = [super init])) _hostBundle = host;
    return self;
}
#define ENGINE(sel) Record(@"ENGINE %@", @#sel)
- (BOOL)startUpdater:(NSError **)error { ENGINE(startUpdater:); return YES; }
- (NSString *)description { return @"<SPUUpdater fake>"; }
- (NSDate *)lastUpdateCheckDate { ENGINE(lastUpdateCheckDate); return nil; }
- (void)updaterTimerDidFire { ENGINE(updaterTimerDidFire); }
- (void)checkForUpdatesInBackground { ENGINE(checkForUpdatesInBackground); }
- (void)checkForUpdates { ENGINE(checkForUpdates); }
- (void)checkForUpdateInformation { ENGINE(checkForUpdateInformation); }
- (void)cancelNextUpdateCycle { ENGINE(cancelNextUpdateCycle); }
- (void)resetUpdateCycle { ENGINE(resetUpdateCycle); }
- (void)resetUpdateCycleAfterShortDelay { ENGINE(resetUpdateCycleAfterShortDelay); }
- (void)setAutomaticallyChecksForUpdates:(BOOL)v { ENGINE(setAutomaticallyChecksForUpdates:); }
- (BOOL)automaticallyChecksForUpdates { ENGINE(automaticallyChecksForUpdates); return NO; }
- (void)updateAutomaticCheckSettingChanged:(id)x { ENGINE(updateAutomaticCheckSettingChanged:); }
- (void)setAutomaticallyDownloadsUpdates:(BOOL)v { ENGINE(setAutomaticallyDownloadsUpdates:); }
- (BOOL)automaticallyDownloadsUpdates { ENGINE(automaticallyDownloadsUpdates); return NO; }
- (BOOL)allowsAutomaticUpdates { ENGINE(allowsAutomaticUpdates); return NO; }
- (void)setFeedURL:(NSURL *)url { ENGINE(setFeedURL:); }
- (NSURL *)clearFeedURLFromUserDefaults { ENGINE(clearFeedURLFromUserDefaults); return nil; }
- (NSURL *)feedURL { ENGINE(feedURL); return nil; }
- (void)setSendsSystemProfile:(BOOL)v { ENGINE(setSendsSystemProfile:); }
- (BOOL)sendsSystemProfile { ENGINE(sendsSystemProfile); return NO; }
- (NSArray *)systemProfileArray { ENGINE(systemProfileArray); return nil; }
- (void)setUpdateCheckInterval:(NSTimeInterval)v { ENGINE(setUpdateCheckInterval:); }
- (NSTimeInterval)updateCheckInterval { ENGINE(updateCheckInterval); return 0; }
- (NSBundle *)hostBundle { return _hostBundle; }
- (NSString *)userAgentString { return @"Arc/91540 Sparkle/2059"; }
- (void)setUserAgentString:(NSString *)s {}
- (NSDictionary *)httpHeaders { ENGINE(httpHeaders); return nil; }
- (void)setHttpHeaders:(NSDictionary *)h { ENGINE(setHttpHeaders:); }
- (BOOL)sessionInProgress { ENGINE(sessionInProgress); return NO; }
- (void)setSessionInProgress:(BOOL)v { ENGINE(setSessionInProgress:); }
- (BOOL)canCheckForUpdates { ENGINE(canCheckForUpdates); return NO; }
- (void)setCanCheckForUpdates:(BOOL)v { ENGINE(setCanCheckForUpdates:); }
@end

#endif

@interface FakeManager : NSObject
@property BOOL refuse;
@property(copy) void (^immediateBlock)(void);
@property BOOL acceptInstallOnQuit;
@property(copy) NSString *raiseIn;
@end

@implementation FakeManager
- (instancetype)init {
    if ((self = [super init])) _acceptInstallOnQuit = YES;
    return self;
}
- (void)maybeRaise:(NSString *)name {
    if ([self.raiseIn isEqualToString:name]) [NSException raise:@"FakeArcException" format:@"raised in %@", name];
}
- (BOOL)updater:(id)u mayPerformUpdateCheck:(NSInteger)kind error:(NSError **)error {
    Record(@"D mayPerformUpdateCheck %ld", (long)kind);
    if (self.refuse && error) *error = [NSError errorWithDomain:@"ArcRefusal" code:7 userInfo:nil];
    return !self.refuse;
}
- (NSString *)feedURLStringForUpdater:(id)u { Record(@"D feedURLStringForUpdater:"); return @"https://releases.arc.net/updates.xml"; }
- (NSSet *)allowedChannelsForUpdater:(id)u { Record(@"D allowedChannelsForUpdater:"); return [NSSet set]; }
- (id)versionComparatorForUpdater:(id)u { Record(@"D versionComparatorForUpdater:"); return [NSClassFromString(@"SUStandardVersionComparator") performSelector:@selector(defaultComparator)]; }
- (void)updater:(id)u didFindValidUpdate:(id)item { Record(@"D didFindValidUpdate %@", ItemSummary(item)); [self maybeRaise:@"didFindValidUpdate"]; }
- (void)updaterDidNotFindUpdate:(id)u { Record(@"D updaterDidNotFindUpdate:"); }
- (void)updater:(id)u willDownloadUpdate:(id)item withRequest:(NSMutableURLRequest *)request {
    Record(@"D willDownloadUpdate %@ %@ %@ UA=%@", ItemSummary(item), request.HTTPMethod, request.URL.absoluteString, [[request valueForHTTPHeaderField:@"User-Agent"] containsString:@"Sparkle/"] ? @"sparkle" : @"none");
}
- (void)userDidCancelDownload:(id)u { Record(@"D userDidCancelDownload:"); }
- (void)updater:(id)u didDownloadUpdate:(id)item { Record(@"D didDownloadUpdate %@", ItemSummary(item)); }
- (void)updater:(id)u willExtractUpdate:(id)item { Record(@"D willExtractUpdate %@", ItemSummary(item)); }
- (void)updater:(id)u didExtractUpdate:(id)item { Record(@"D didExtractUpdate %@", ItemSummary(item)); }
- (void)updater:(id)u failedToDownloadUpdate:(id)item error:(NSError *)error { Record(@"D failedToDownloadUpdate %@ %@", ItemSummary(item), ErrorSummary(error)); }
- (void)updater:(id)u willInstallUpdate:(id)item { Record(@"D willInstallUpdate %@", ItemSummary(item)); }
- (void)updaterWillRelaunchApplication:(id)u { Record(@"D updaterWillRelaunchApplication:"); }
- (void)updater:(id)u didAbortWithError:(NSError *)error {
    NSMutableString *line = [NSMutableString stringWithFormat:@"D didAbortWithError %@", ErrorSummary(error)];
    if (error.userInfo[@"SPUNoUpdateUserInitiated"]) [line appendFormat:@" user %@", error.userInfo[@"SPUNoUpdateUserInitiated"]];
    Record(@"%@", line);
}
- (BOOL)updater:(id)u willInstallUpdateOnQuit:(id)item immediateInstallationBlock:(void (^)(void))block {
    Record(@"D willInstallUpdateOnQuit %@", ItemSummary(item));
    self.immediateBlock = block;
    return self.acceptInstallOnQuit;
}
@end

@interface FakeDriver : NSObject
@property(copy) void (^cancellation)(void);
@property(copy) void (^acknowledgement)(void);
@property(copy) void (^reply)(NSInteger);
@property(copy) void (^retry)(void);
@property(strong) id lastItem;
@property(strong) NSError *lastError;
@property(copy) NSString *raiseIn;
@end

@implementation FakeDriver
- (void)maybeRaise:(NSString *)name {
    if ([self.raiseIn isEqualToString:name]) [NSException raise:@"FakeArcException" format:@"raised in %@", name];
}
- (void)showUpdatePermissionRequest:(id)request reply:(id)reply { Record(@"UD showUpdatePermissionRequest"); }
- (void)showUserInitiatedUpdateCheckWithCancellation:(void (^)(void))c { Record(@"UD showUserInitiatedUpdateCheck"); self.cancellation = c; }
- (void)dismissUserInitiatedUpdateCheck { Record(@"UD dismissUserInitiatedUpdateCheck"); }
- (void)showUpdateInFocus { Record(@"UD showUpdateInFocus"); }
- (void)showUpdateFoundWithAppcastItem:(id)item state:(id)state reply:(void (^)(NSInteger))reply {
    Record(@"UD showUpdateFound %@ stage %@ user %@", ItemSummary(item), [state valueForKey:@"stage"], [state valueForKey:@"userInitiated"]);
    self.lastItem = item;
    self.reply = reply;
    [self maybeRaise:@"showUpdateFound"];
}
- (void)showUpdateReleaseNotesWithDownloadData:(id)data { Record(@"UD showUpdateReleaseNotesWithDownloadData"); }
- (void)showUpdateReleaseNotesFailedToDownloadWithError:(NSError *)e { Record(@"UD showUpdateReleaseNotesFailed"); }
- (void)showUpdateNotFoundWithError:(NSError *)error acknowledgement:(void (^)(void))ack {
    Record(@"UD showUpdateNotFound %@ reason %@ user %@ latest %@", ErrorSummary(error), error.userInfo[@"SUNoUpdateFoundReason"], error.userInfo[@"SPUNoUpdateUserInitiated"],
           ItemSummary(error.userInfo[@"SULatestAppcastItemFound"]));
    self.lastError = error;
    self.acknowledgement = ack;
}
- (void)showUpdaterError:(NSError *)error acknowledgement:(void (^)(void))ack {
    Record(@"UD showUpdaterError %@", ErrorSummary(error));
    self.lastError = error;
    self.acknowledgement = ack;
}
- (void)showDownloadInitiatedWithCancellation:(void (^)(void))c { Record(@"UD showDownloadInitiated"); self.cancellation = c; }
- (void)showDownloadDidReceiveExpectedContentLength:(uint64_t)length { Record(@"UD expectedContentLength %llu", length); }
- (void)showDownloadDidReceiveDataOfLength:(uint64_t)length { Record(@"UD dataOfLength %llu", length); }
- (void)showDownloadDidStartExtractingUpdate { Record(@"UD startExtracting"); }
- (void)showExtractionReceivedProgress:(double)progress { Record(@"UD extractionProgress %.2f", progress); }
- (void)showReadyToInstallAndRelaunch:(void (^)(NSInteger))reply { Record(@"UD showReadyToInstallAndRelaunch"); self.reply = reply; }
- (void)showInstallingUpdateWithApplicationTerminated:(BOOL)terminated retryTerminatingApplication:(void (^)(void))retry {
    Record(@"UD showInstallingUpdate terminated %d", terminated);
    self.retry = retry;
}
- (void)showSendingTerminationSignal { Record(@"UD showSendingTerminationSignal"); }
- (void)showUpdateInstalledAndRelaunched:(BOOL)relaunched acknowledgement:(void (^)(void))ack { Record(@"UD showUpdateInstalledAndRelaunched"); }
- (void)dismissUpdateInstallation { Record(@"UD dismissUpdateInstallation"); }
@end

@interface FakeDefaults : NSObject
@property(strong) NSMutableDictionary *values;
@end

@implementation FakeDefaults
- (instancetype)init {
    if ((self = [super init])) _values = [NSMutableDictionary dictionary];
    return self;
}
- (id)objectForKey:(NSString *)key { return self.values[key]; }
- (void)setBool:(BOOL)v forKey:(NSString *)key { self.values[key] = @(v); }
- (void)setDouble:(double)v forKey:(NSString *)key { self.values[key] = @(v); }
@end

@class FakeHost;

@interface FakeRun : NSObject <KAUpdateHelperRun>
@property(strong) NSMutableArray *steps;
@property(copy) void (^onEvent)(NSDictionary *);
@property(copy) void (^onExit)(int);
@property BOOL cancelled, paused, finished;
@property(weak) FakeHost *host;
- (void)resume;
@end

@interface FakeHost : NSObject <KAUpdateHost>
@property(copy) NSString *root;
@property BOOL owner, busy, relaunchWorks;
@property(strong) NSMutableArray<NSArray *> *scripts;
@property(strong) FakeRun *currentRun;
@property(strong) NSMutableDictionary *state;
@property(strong) FakeDefaults *fakeDefaults;
@property(copy) NSString *fallbackReason;
@property NSUInteger startedCount;
@end

@implementation FakeRun
- (void)cancel {
    Record(@"HELPER cancel");
    self.cancelled = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.finished) return;
        self.finished = YES;
        self.onEvent(@{ @"event" : @"result", @"outcome" : @"error", @"reason" : @"cancelled" });
        self.onExit(0);
    });
}
- (void)step {
    if (self.cancelled || self.paused || self.finished) return;
    if (!self.steps.count) {
        self.finished = YES;
        self.onExit(0);
        return;
    }
    id step = self.steps.firstObject;
    [self.steps removeObjectAtIndex:0];
    if ([step isEqual:@"pause"]) {
        self.paused = YES;
        return;
    }
    if ([step isKindOfClass:[NSDictionary class]] && step[@"write_state"]) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:step[@"write_state"] options:0 error:nil];
        [data writeToFile:[self.host.root stringByAppendingPathComponent:@"state.json"] atomically:YES];
    } else if ([step isKindOfClass:[NSDictionary class]] && step[@"exit_now"]) {
        self.finished = YES;
        self.onExit([step[@"exit_now"] intValue]);
        return;
    } else {
        self.onEvent(step);
    }
    dispatch_async(dispatch_get_main_queue(), ^{ [self step]; });
}
- (void)resume {
    self.paused = NO;
    dispatch_async(dispatch_get_main_queue(), ^{ [self step]; });
}
@end

@implementation FakeHost
- (instancetype)init {
    if ((self = [super init])) {
        _owner = YES;
        _relaunchWorks = YES;
        _scripts = [NSMutableArray array];
        _state = [@{ @"version" : @1, @"announced" : @{} } mutableCopy];
        _fakeDefaults = [FakeDefaults new];
        _fakeDefaults.values[@"SUEnableAutomaticChecks"] = @NO;
    }
    return self;
}
- (NSString *)storeRoot { return self.root; }
- (BOOL)isStoreOwner { return self.owner; }
- (BOOL)helperBusy { return self.busy; }
- (NSArray *)checkCommandForKind:(NSString *)kind { return @[ @"check", @"--kind", kind, @"--channel", @"stable" ]; }
- (id<KAUpdateHelperRun>)runHelper:(NSArray *)command onEvent:(void (^)(NSDictionary *))onEvent onExit:(void (^)(int))onExit {
    Record(@"HELPER %@", [command componentsJoinedByString:@" "]);
    if (!self.scripts.count) {
        Record(@"HELPER spawn failed");
        return nil;
    }
    FakeRun *run = [FakeRun new];
    run.steps = [self.scripts.firstObject mutableCopy];
    [self.scripts removeObjectAtIndex:0];
    run.onEvent = onEvent;
    run.onExit = onExit;
    run.host = self;
    self.currentRun = run;
    dispatch_async(dispatch_get_main_queue(), ^{ [run step]; });
    return run;
}
- (BOOL)spawnRelaunchWaiter { Record(@"HOST relaunch-waiter"); return self.relaunchWorks; }
- (void)requestQuit { Record(@"HOST quit"); }
- (void)after:(NSTimeInterval)delay perform:(dispatch_block_t)block {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * 0.001 * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}
- (NSDictionary *)userState { return [self.state copy]; }
- (void)mutateUserState:(BOOL (^)(NSMutableDictionary *))mutator {
    NSMutableDictionary *copy = [self.state mutableCopy];
    if (mutator(copy)) self.state = copy;
}
- (void)fallBackToMinimal:(NSString *)reason { Record(@"HOST minimal %@", reason); self.fallbackReason = reason; }
- (id)defaults { return self.fakeDefaults; }
- (void)updaterStarted { self.startedCount++; }
- (NSDictionary *)hostInfo {
    return @{ @"CFBundleVersion" : @"91540", @"CFBundleName" : @"Arc", @"SUEnableAutomaticChecks" : @YES, @"SUAutomaticallyUpdate" : @YES,
              @"SUScheduledCheckInterval" : @28800, @"SUFeedURL" : @"https://releases.arc.net/updates.xml" };
}
@end

@interface KVORecorder : NSObject
@end

@implementation KVORecorder
- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if ([keyPath isEqualToString:@"canCheckForUpdates"]) Record(@"KVO canCheckForUpdates %@", change[NSKeyValueChangeNewKey]);
}
@end

static NSString *gTestRoot;

static void Check(BOOL condition, NSString *what) {
    if (!condition) [gFailures addObject:[NSString stringWithFormat:@"%@: %@", gCurrentTest, what]];
}

static void Spin(NSTimeInterval seconds) {
    NSDate *until = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([until timeIntervalSinceNow] > 0) [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.005]];
}

static NSArray *Interesting(NSArray *log) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *line in log) {
        if ([line hasPrefix:@"D feedURLStringForUpdater"] || [line hasPrefix:@"D allowedChannelsForUpdater"] || [line hasPrefix:@"D versionComparatorForUpdater"]) continue;
        [out addObject:line];
    }
    return out;
}

static void ExpectLog(NSArray *expected) {
    NSArray *actual = Interesting(gLog);
    if ([actual isEqualToArray:expected]) return;
    NSMutableString *diff = [NSMutableString stringWithString:@"callback sequence differs\n  expected:\n"];
    for (NSString *line in expected) [diff appendFormat:@"    %@\n", line];
    [diff appendString:@"  actual:\n"];
    for (NSString *line in actual) [diff appendFormat:@"    %@\n", line];
    [gFailures addObject:[NSString stringWithFormat:@"%@: %@", gCurrentTest, diff]];
}

static void WriteJSON(id object, NSString *path) {
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSJSONSerialization dataWithJSONObject:object options:0 error:nil] writeToFile:path atomically:YES];
}

static NSString *MakeStore(NSString *name) {
    NSString *root = [gTestRoot stringByAppendingPathComponent:name];
    [[NSFileManager defaultManager] removeItemAtPath:root error:nil];
    WriteJSON(@{ @"release_id" : @"2026.47.2", @"release_build" : @100002, @"critical" : @NO, @"engine_serial" : @1 }, [root stringByAppendingPathComponent:@"Generations/1/generation.json"]);
    [@"<p>Installed release.</p>" writeToFile:[root stringByAppendingPathComponent:@"Generations/1/release-notes.html"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    [[NSFileManager defaultManager] createSymbolicLinkAtPath:[root stringByAppendingPathComponent:@"Active"] withDestinationPath:@"Generations/1" error:nil];
    WriteJSON(@{ @"version" : @1, @"phase" : @"idle", @"last_check_at" : @"2026-11-27T08:00:00Z" }, [root stringByAppendingPathComponent:@"state.json"]);
    return root;
}

static void StageGeneration(NSString *root, NSString *notes) {
    WriteJSON(@{ @"release_id" : @"2026.48.1", @"release_build" : @100003, @"critical" : @NO, @"engine_serial" : @2 }, [root stringByAppendingPathComponent:@"Generations/2/generation.json"]);
    [notes ?: @"<h2>Chromium 159</h2><ul><li>Fixes.</li></ul>" writeToFile:[root stringByAppendingPathComponent:@"Generations/2/release-notes.html"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static NSDictionary *StagedState(void) {
    return @{ @"version" : @1, @"phase" : @"staged", @"staged_generation" : @2, @"staged_release_id" : @"2026.48.1", @"last_check_at" : @"2026-11-27T09:00:00Z" };
}

static NSDictionary *UpdateFound(void) {
    return @{
        @"schema" : @1,
        @"event" : @"update_found",
        @"release" : @{ @"id" : @"2026.48.1", @"build" : @100003, @"title" : @"Ignored title", @"critical" : @NO, @"notes_html" : @"<h2>Chromium 159</h2><ul><li>Fixes.</li></ul>",
                        @"notes_url" : @"https://arc.axu.dev/release-notes/2026.48.1" },
        @"engine" : @{ @"serial" : @2, @"name" : @"159.0.1-r1", @"chromium" : @"159.0.1", @"min_macos" : @"12.0" },
        @"runtime" : @{ @"serial" : @3, @"version" : @"1.0.1" },
        @"download_bytes" : @1000,
        @"first_asset_url" : @"https://github.com/AdamEXu/arc-alive/releases/download/engine-2/ArcCore.zip",
        @"unknown_field" : @"ignored"
    };
}

static NSDictionary *Result(NSString *outcome, NSString *reason) {
    NSMutableDictionary *d = [@{ @"schema" : @1, @"event" : @"result", @"outcome" : outcome } mutableCopy];
    if (reason) d[@"reason"] = reason;
    d[@"message"] = reason ?: outcome;
    return d;
}

static NSDictionary *Event(NSString *name, NSDictionary *fields) {
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithDictionary:fields ?: @{}];
    d[@"schema"] = @1;
    d[@"event"] = name;
    return d;
}

static NSArray *StagingSteps(NSString *root) {
    return @[
        Event(@"checking", nil), UpdateFound(), Event(@"download_started", @{ @"total_bytes" : @1000, @"resumed_bytes" : @0 }),
        Event(@"download_progress", @{ @"received_bytes" : @250 }), Event(@"download_progress", @{ @"received_bytes" : @1000 }), Event(@"download_complete", nil),
        Event(@"verify_progress", @{ @"fraction" : @0.0 }), Event(@"verify_progress", @{ @"fraction" : @0.5 }), Event(@"verify_progress", @{ @"fraction" : @1.0 }),
        @{ @"write_state" : StagedState() }, Event(@"staged", @{ @"generation" : @2 }), Result(@"staged", nil)
    ];
}

typedef struct {
    __unsafe_unretained id updater;
    __unsafe_unretained FakeManager *manager;
    __unsafe_unretained FakeDriver *driver;
    __unsafe_unretained FakeHost *host;
} Rig;

static NSMutableArray *gKeepAlive;
static FakeHost *gNextHost;

static Rig MakeRig(NSString *name) {
    FakeManager *manager = [FakeManager new];
    FakeDriver *driver = [FakeDriver new];
    FakeHost *host = [FakeHost new];
    host.root = MakeStore(name);
    gNextHost = host;
    Class updaterClass = NSClassFromString(@"SPUUpdater");
    id updater = ((id(*)(id, SEL, id, id, id, id))objc_msgSend)([updaterClass alloc], NSSelectorFromString(@"initWithHostBundle:applicationBundle:userDriver:delegate:"),
                                                                 [NSBundle mainBundle], [NSBundle mainBundle], driver, manager);
    KVORecorder *recorder = [KVORecorder new];
    [updater addObserver:recorder forKeyPath:@"canCheckForUpdates" options:NSKeyValueObservingOptionNew context:NULL];
    [gKeepAlive addObjectsFromArray:@[ manager, driver, host, updater, recorder ]];
    Rig rig = { updater, manager, driver, host };
    return rig;
}

static void Begin(NSString *name) {
    gCurrentTest = name;
    [gLog removeAllObjects];
}

static void Start(Rig rig) {
    NSError *error = nil;
    ((BOOL(*)(id, SEL, NSError **))objc_msgSend)(rig.updater, NSSelectorFromString(@"startUpdater:"), &error);
    Spin(0.05);
    [gLog removeAllObjects];
}

static void Call(id updater, NSString *selector) {
    ((void (*)(id, SEL))objc_msgSend)(updater, NSSelectorFromString(selector));
}

static void TestClassSwap(void) {
    Begin(@"class swap, traps and pass-through");
    Rig rig = MakeRig(@"swap");
    Check([NSStringFromClass(object_getClass(rig.updater)) hasSuffix:KAUpdateUpdaterClassName], @"instance is the stand-in subclass");
    Check([rig.updater isKindOfClass:NSClassFromString(@"SPUUpdater")], @"still an SPUUpdater");
    Check([rig.updater valueForKey:@"hostBundle"] == [NSBundle mainBundle], @"hostBundle passes through");
    Check(rig.host.startedCount == 0, @"not started before startUpdater:");
    Start(rig);
    Check(rig.host.startedCount == 1, @"host told that Arc started its updater");
    for (NSString *name in @[ @"updaterTimerDidFire", @"cancelNextUpdateCycle" ]) Call(rig.updater, name);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(rig.updater, NSSelectorFromString(@"setSessionInProgress:"), YES);
    ((void (*)(id, SEL, id))objc_msgSend)(rig.updater, NSSelectorFromString(@"updateAutomaticCheckSettingChanged:"), nil);
    ((void (*)(id, SEL, NSDictionary *))objc_msgSend)(rig.updater, NSSelectorFromString(@"setHttpHeaders:"), @{ @"X-BCNY-User-Token" : @"t" });
    Check([[rig.updater valueForKey:@"httpHeaders"] isEqual:@{ @"X-BCNY-User-Token" : @"t" }], @"httpHeaders stored");
    Check(((BOOL(*)(id, SEL))objc_msgSend)(rig.updater, NSSelectorFromString(@"canCheckForUpdates")), @"canCheckForUpdates YES when idle");
    Check(!((BOOL(*)(id, SEL))objc_msgSend)(rig.updater, NSSelectorFromString(@"sessionInProgress")), @"no session when idle");
    Check(((double (*)(id, SEL))objc_msgSend)(rig.updater, NSSelectorFromString(@"updateCheckInterval")) == 28800, @"interval from Info.plist");
    Check([[rig.updater valueForKey:@"feedURL"] isEqual:[NSURL URLWithString:@"https://releases.arc.net/updates.xml"]], @"feedURL from the delegate");
    Check([rig.updater valueForKey:@"lastUpdateCheckDate"] != nil, @"lastUpdateCheckDate from state.json");
    Class base = NSClassFromString(@"SPUUpdater");
    Class standIn = KAUpdateStandInClass();
    NSSet *passThrough = [NSSet setWithArray:@[ @"hostBundle", @"sparkleBundle", @"userAgentString", @"setUserAgentString:", @"description", @"dealloc" ]];
    unsigned count = 0;
    Method *methods = class_copyMethodList(base, &count);
    for (unsigned i = 0; i < count; i++) {
        SEL selector = method_getName(methods[i]);
        NSString *name = NSStringFromSelector(selector);
        if ([passThrough containsObject:name] || [name hasPrefix:@"init"] || [name hasPrefix:@"."]) continue;
        Check(class_getMethodImplementation(standIn, selector) != class_getMethodImplementation(base, selector), [@"not overridden: " stringByAppendingString:name]);
    }
    free(methods);
    NSArray *trapped = KAUpdateTrappedSelectors();
    for (NSString *name in @[ @"updaterTimerDidFire", @"cancelNextUpdateCycle", @"setSessionInProgress:", @"updateAutomaticCheckSettingChanged:" ])
        Check([trapped containsObject:name], [@"trapped " stringByAppendingString:name]);
    for (NSString *line in gLog) Check(![line hasPrefix:@"ENGINE"], [@"engine reached: " stringByAppendingString:line]);
}

static void TestManualNoUpdate(void) {
    Begin(@"G1 manual check, no update");
    Rig rig = MakeRig(@"g1");
    [rig.host.scripts addObject:@[ Event(@"checking", nil), Result(@"no_update", @"already_current") ]];
    Start(rig);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.1);
    rig.driver.acknowledgement();
    Spin(0.05);
    ExpectLog(@[
        @"D mayPerformUpdateCheck 0", @"UD showUserInitiatedUpdateCheck", @"HELPER check --kind manual --channel stable --no-stage --events",
        @"UD dismissUserInitiatedUpdateCheck", @"D updaterDidNotFindUpdate:", @"UD showUpdateNotFound SUSparkleErrorDomain 1001 reason 1 user 1 latest 2026.47.2",
        @"UD dismissUpdateInstallation", @"D didAbortWithError SUSparkleErrorDomain 1001 user 1"
    ]);
    Check([rig.driver.lastError.localizedDescription isEqualToString:@"You’re up to date!"], @"Sparkle's up-to-date text");
}

static void TestManualUpdateToRelaunch(void) {
    Begin(@"G2 manual check, download, ready, install and relaunch");
    Rig rig = MakeRig(@"g2");
    StageGeneration(rig.host.root, nil);
    [rig.host.scripts addObject:@[ Event(@"checking", nil), UpdateFound(), Result(@"available", nil) ]];
    [rig.host.scripts addObject:StagingSteps(rig.host.root)];
    Start(rig);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.1);
    id item = rig.driver.lastItem;
    Check([[item valueForKey:@"title"] isEqual:@"Arc Alive 2026.48.1"], @"item title");
    Check([[item valueForKey:@"versionString"] isEqual:@"100003"], @"item version is release.build");
    Check([[item valueForKey:@"displayVersionString"] isEqual:@"2026.48.1"], @"item display version is the release id");
    Check([[item valueForKey:@"itemDescription"] isEqual:@"<h2>Chromium 159</h2><ul><li>Fixes.</li></ul>"], @"inline notes");
    rig.driver.reply(KAUpdateChoiceInstall);
    Spin(0.15);
    rig.driver.reply(KAUpdateChoiceInstall);
    Spin(0.1);
    ExpectLog(@[
        @"D mayPerformUpdateCheck 0", @"UD showUserInitiatedUpdateCheck", @"HELPER check --kind manual --channel stable --no-stage --events",
        @"UD dismissUserInitiatedUpdateCheck", @"D didFindValidUpdate 2026.48.1", @"UD showUpdateFound 2026.48.1 stage 0 user 1",
        @"D willDownloadUpdate 2026.48.1 GET https://github.com/AdamEXu/arc-alive/releases/download/engine-2/ArcCore.zip UA=sparkle",
        @"UD showDownloadInitiated", @"HELPER check --kind manual --channel stable --events",
        @"UD expectedContentLength 1000", @"UD dataOfLength 250", @"UD dataOfLength 750",
        @"D didDownloadUpdate 2026.48.1", @"D willExtractUpdate 2026.48.1", @"UD startExtracting", @"D didExtractUpdate 2026.48.1",
        @"UD extractionProgress 0.00", @"UD extractionProgress 0.50", @"UD extractionProgress 1.00", @"UD showReadyToInstallAndRelaunch",
        @"D willInstallUpdate 2026.48.1", @"D updaterWillRelaunchApplication:", @"UD showInstallingUpdate terminated 0", @"HOST relaunch-waiter", @"HOST quit"
    ]);
    [gLog removeAllObjects];
    rig.driver.retry();
    Spin(0.05);
    ExpectLog(@[ @"HOST relaunch-waiter", @"HOST quit" ]);
}

static void TestDismissAndCheckAgain(void) {
    Begin(@"G3 remind me later, then check again");
    Rig rig = MakeRig(@"g3");
    for (int i = 0; i < 2; i++) [rig.host.scripts addObject:@[ UpdateFound(), Result(@"available", nil) ]];
    Start(rig);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.1);
    rig.driver.reply(KAUpdateChoiceDismiss);
    Spin(0.05);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.1);
    NSArray *found = @[
        @"D mayPerformUpdateCheck 0", @"UD showUserInitiatedUpdateCheck", @"HELPER check --kind manual --channel stable --no-stage --events",
        @"UD dismissUserInitiatedUpdateCheck", @"D didFindValidUpdate 2026.48.1", @"UD showUpdateFound 2026.48.1 stage 0 user 1"
    ];
    ExpectLog([[found arrayByAddingObject:@"UD dismissUpdateInstallation"] arrayByAddingObjectsFromArray:found]);
}

static void TestCancelDuringCheck(void) {
    Begin(@"G4 cancel during the check");
    Rig rig = MakeRig(@"g4a");
    [rig.host.scripts addObject:@[ Event(@"checking", nil), @"pause", Result(@"no_update", @"already_current") ]];
    Start(rig);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.05);
    rig.driver.cancellation();
    Spin(0.05);
    ExpectLog(@[
        @"D mayPerformUpdateCheck 0", @"UD showUserInitiatedUpdateCheck", @"HELPER check --kind manual --channel stable --no-stage --events", @"HELPER cancel",
        @"UD dismissUserInitiatedUpdateCheck", @"UD dismissUpdateInstallation"
    ]);
}

static void TestCancelDuringDownload(void) {
    Begin(@"G4 cancel during the download");
    Rig rig = MakeRig(@"g4b");
    [rig.host.scripts addObject:@[ UpdateFound(), Result(@"available", nil) ]];
    [rig.host.scripts addObject:@[ UpdateFound(), Event(@"download_started", @{ @"total_bytes" : @1000, @"resumed_bytes" : @100 }), @"pause", Result(@"staged", nil) ]];
    Start(rig);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.1);
    rig.driver.reply(KAUpdateChoiceInstall);
    Spin(0.05);
    [gLog removeAllObjects];
    rig.driver.cancellation();
    Spin(0.05);
    ExpectLog(@[ @"HELPER cancel", @"D userDidCancelDownload:", @"UD dismissUpdateInstallation" ]);
}

static void TestAutomaticBannerRestart(void) {
    Begin(@"G5 automatic download, banner, restart from the banner");
    Rig rig = MakeRig(@"g5");
    StageGeneration(rig.host.root, nil);
    [rig.host.scripts addObject:StagingSteps(rig.host.root)];
    Start(rig);
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.15);
    ExpectLog(@[
        @"D mayPerformUpdateCheck 1", @"KVO canCheckForUpdates 0", @"HELPER check --kind automatic --channel stable --events", @"D didFindValidUpdate 2026.48.1",
        @"D willDownloadUpdate 2026.48.1 GET https://github.com/AdamEXu/arc-alive/releases/download/engine-2/ArcCore.zip UA=sparkle",
        @"D didDownloadUpdate 2026.48.1", @"D willExtractUpdate 2026.48.1", @"D didExtractUpdate 2026.48.1", @"D willInstallUpdateOnQuit 2026.48.1"
    ]);
    [gLog removeAllObjects];
    void (^block)(void) = rig.manager.immediateBlock;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), block);
    Spin(0.1);
    ExpectLog(@[ @"D willInstallUpdate 2026.48.1", @"D updaterWillRelaunchApplication:", @"HOST relaunch-waiter", @"HOST quit" ]);
    [gLog removeAllObjects];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), block);
    Spin(0.05);
    ExpectLog(@[ @"HOST relaunch-waiter", @"HOST quit" ]);
}

static void TestManualCheckWhileWorking(void) {
    Begin(@"G12 checks during a session");
    Rig rig = MakeRig(@"g12");
    [rig.host.scripts addObject:@[ UpdateFound(), @"pause", Result(@"no_update", @"already_current") ]];
    [rig.host.scripts addObject:@[ UpdateFound(), Result(@"available", nil) ]];
    Start(rig);
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.05);
    Check(!((BOOL(*)(id, SEL))objc_msgSend)(rig.updater, NSSelectorFromString(@"canCheckForUpdates")), @"canCheckForUpdates NO while an automatic download runs");
    Check(((BOOL(*)(id, SEL))objc_msgSend)(rig.updater, NSSelectorFromString(@"sessionInProgress")), @"session in progress while working");
    [gLog removeAllObjects];
    Call(rig.updater, @"checkForUpdates");
    Spin(0.02);
    ExpectLog(@[]);
    [rig.host.currentRun resume];
    Spin(0.05);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.1);
    [gLog removeAllObjects];
    Call(rig.updater, @"checkForUpdates");
    Spin(0.02);
    ExpectLog(@[ @"UD showUpdateInFocus" ]);
}

static void TestAutomaticNoUpdate(void) {
    Begin(@"G1 automatic check, no update");
    Rig rig = MakeRig(@"auto-none");
    [rig.host.scripts addObject:@[ Event(@"checking", nil), Result(@"no_update", @"already_current") ]];
    Start(rig);
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.1);
    ExpectLog(@[
        @"D mayPerformUpdateCheck 1", @"KVO canCheckForUpdates 0", @"HELPER check --kind automatic --channel stable --events", @"KVO canCheckForUpdates 1",
        @"D updaterDidNotFindUpdate:", @"D didAbortWithError SUSparkleErrorDomain 1001 user 0"
    ]);
}

static void TestInstallOnQuitAndRelaunchShowNothing(void) {
    Begin(@"G7 and G2 new process: nothing after install on quit or relaunch");
    for (NSString *trigger in @[ @"launch", @"relaunch" ]) {
        Rig rig = MakeRig([@"after-" stringByAppendingString:trigger]);
        rig.host.state[@"last_activation"] = @{ @"release_id" : @"2026.47.2", @"from_generation" : @0, @"to_generation" : @1, @"at" : @"2026-11-27T09:00:00Z", @"trigger" : trigger, @"announced" : @NO };
        rig.host.state[@"relaunch_requested_at"] = @"2026-11-27T08:59:00Z";
        [gLog removeAllObjects];
        NSError *error = nil;
        ((BOOL(*)(id, SEL, NSError **))objc_msgSend)(rig.updater, NSSelectorFromString(@"startUpdater:"), &error);
        Spin(0.1);
        ExpectLog(@[]);
        Check([rig.host.state[@"last_activation"][@"announced"] boolValue], @"activation marked announced");
    }
}

static void TestStagedAtLaunch(void) {
    Begin(@"A9 update still staged at launch");
    Rig rig = MakeRig(@"a9");
    StageGeneration(rig.host.root, nil);
    WriteJSON(StagedState(), [rig.host.root stringByAppendingPathComponent:@"state.json"]);
    [gLog removeAllObjects];
    NSError *error = nil;
    ((BOOL(*)(id, SEL, NSError **))objc_msgSend)(rig.updater, NSSelectorFromString(@"startUpdater:"), &error);
    Spin(0.1);
    ExpectLog(@[ @"D didFindValidUpdate 2026.48.1", @"D willInstallUpdateOnQuit 2026.48.1", @"KVO canCheckForUpdates 0" ]);
}

static BOOL CanCheck(Rig rig) {
    return ((BOOL(*)(id, SEL))objc_msgSend)(rig.updater, NSSelectorFromString(@"canCheckForUpdates"));
}

static void TestCanCheckWhileStaged(void) {
    Begin(@"G6 canCheckForUpdates stays NO while an update is staged");
    Rig rig = MakeRig(@"g6");
    StageGeneration(rig.host.root, nil);
    [rig.host.scripts addObject:StagingSteps(rig.host.root)];
    [rig.host.scripts addObject:@[ Event(@"checking", nil), Result(@"staged", nil) ]];
    [rig.host.scripts addObject:@[ Event(@"checking", nil), Result(@"no_update", @"already_current") ]];
    Start(rig);
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.15);
    Check(!CanCheck(rig), @"NO after staging");
    [gLog removeAllObjects];
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.1);
    Check(!CanCheck(rig), @"NO after a later check finds the same staged update");
    Check(![gLog containsObject:@"KVO canCheckForUpdates 1"], @"no YES notification while staged");
    WriteJSON(@{ @"version" : @1, @"phase" : @"idle", @"last_check_at" : @"2026-11-27T10:00:00Z" }, [rig.host.root stringByAppendingPathComponent:@"state.json"]);
    [gLog removeAllObjects];
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.1);
    Check(CanCheck(rig), @"YES once nothing is staged any more");
    Check([gLog containsObject:@"KVO canCheckForUpdates 1"], @"YES notified");
}

static void TestInstallFailureRecordedSilently(void) {
    Begin(@"P3 and P4 install failure recorded once, nothing shown");
    for (NSString *kind in @[ @"rollback", @"deferred" ]) {
        Rig rig = MakeRig([@"p-" stringByAppendingString:kind]);
        NSString *now = [[NSISO8601DateFormatter new] stringFromDate:[NSDate dateWithTimeIntervalSinceNow:-30]];
        NSString *key = nil;
        if ([kind isEqual:@"rollback"]) {
            rig.host.state[@"pending_notice"] = @{ @"kind" : @"rollback", @"release_id" : @"2026.48.1", @"at" : now };
            key = [@"rollback:" stringByAppendingString:now];
        } else {
            rig.host.state[@"relaunch_requested_at"] = now;
            key = [@"relaunch:" stringByAppendingString:now];
        }
        rig.host.state[@"announced"] = @{ @"install_failed" : @[ @"rollback:older" ], @"2026.48.0" : @[ @"low_disk_space" ] };
        [gLog removeAllObjects];
        NSError *error = nil;
        ((BOOL(*)(id, SEL, NSError **))objc_msgSend)(rig.updater, NSSelectorFromString(@"startUpdater:"), &error);
        Spin(0.1);
        ExpectLog(@[]);
        NSDictionary *expected = @{ @"install_failed" : @[ @"rollback:older", key ], @"2026.48.0" : @[ @"low_disk_space" ] };
        Check([rig.host.state[@"announced"] isEqual:expected], [NSString stringWithFormat:@"%@ recorded in the helper's shape: %@", kind, rig.host.state[@"announced"]]);
        Check(![kind isEqual:@"rollback"] || !rig.host.state[@"pending_notice"], @"rollback notice consumed once recorded");
        FakeHost *host = rig.host;
        Rig again = MakeRig([@"p2-" stringByAppendingString:kind]);
        again.host.state = host.state;
        [gLog removeAllObjects];
        ((BOOL(*)(id, SEL, NSError **))objc_msgSend)(again.updater, NSSelectorFromString(@"startUpdater:"), &error);
        Spin(0.1);
        ExpectLog(@[]);
        Check([again.host.state[@"announced"] isEqual:expected], @"recorded once");
    }
    Rig rig = MakeRig(@"p-limit");
    NSMutableArray *many = [NSMutableArray array];
    for (int i = 0; i < 20; i++) [many addObject:[NSString stringWithFormat:@"rollback:old-%02d", i]];
    rig.host.state[@"announced"] = @{ @"install_failed" : many };
    rig.host.state[@"pending_notice"] = @{ @"kind" : @"rollback", @"at" : @"2026-11-27T09:00:00Z" };
    Start(rig);
    Spin(0.05);
    NSArray *list = rig.host.state[@"announced"][@"install_failed"];
    Check(list.count == 20 && [list.lastObject isEqual:@"rollback:2026-11-27T09:00:00Z"] && [list.firstObject isEqual:@"rollback:old-01"], @"list keeps the newest 20");
}

static void TestManualErrors(void) {
    struct {
        __unsafe_unretained NSString *name;
        __unsafe_unretained NSString *reason;
        __unsafe_unretained NSString *message;
        __unsafe_unretained NSString *expected;
        __unsafe_unretained NSString *text;
    } cases[] = {
        { @"offline", @"offline", @"offline", @"SUSparkleErrorDomain 2001", @"An error occurred in retrieving update information. Please try again later." },
        { @"http", @"manifest_invalid", @"no usable manifest: HTTP 503 for https://arc.axu.dev/update/v1/stable.json", @"SUSparkleErrorDomain 2001", nil },
        { @"invalid", @"manifest_invalid", @"no usable manifest: signature", @"SUSparkleErrorDomain 1000", @"An error occurred while parsing the update feed." },
        { @"shell", @"shell_format", @"no_update", @"SUSparkleErrorDomain 4005", @"This update needs the Arc Alive installer. Download the new installer to keep Arc up to date." },
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
        Begin([NSString stringWithFormat:@"G8 manual check error %@", cases[i].name]);
        Rig rig = MakeRig([@"g8-" stringByAppendingString:cases[i].name]);
        NSDictionary *result = [cases[i].reason isEqual:@"shell_format"] ? Result(@"no_update", @"shell_format") : Result(@"error", cases[i].reason);
        NSMutableDictionary *withMessage = [result mutableCopy];
        withMessage[@"message"] = cases[i].message;
        [rig.host.scripts addObject:@[ Event(@"checking", nil), withMessage ]];
        Start(rig);
        Call(rig.updater, @"checkForUpdates");
        Spin(0.1);
        rig.driver.acknowledgement();
        Spin(0.05);
        ExpectLog(@[
            @"D mayPerformUpdateCheck 0", @"UD showUserInitiatedUpdateCheck", @"HELPER check --kind manual --channel stable --no-stage --events", @"UD dismissUserInitiatedUpdateCheck",
            [@"UD showUpdaterError " stringByAppendingString:cases[i].expected], @"UD dismissUpdateInstallation",
            [@"D didAbortWithError " stringByAppendingString:cases[i].expected]
        ]);
        if (cases[i].text) Check([rig.driver.lastError.localizedDescription isEqualToString:cases[i].text], @"error text");
    }
}

static void TestManualDownloadErrors(void) {
    Begin(@"G8 manual download drops midway");
    Rig rig = MakeRig(@"g8-download");
    [rig.host.scripts addObject:@[ UpdateFound(), Result(@"available", nil) ]];
    [rig.host.scripts addObject:@[ UpdateFound(), Event(@"download_started", @{ @"total_bytes" : @1000, @"resumed_bytes" : @0 }), Event(@"download_progress", @{ @"received_bytes" : @300 }),
                                   Result(@"error", @"download_failed") ]];
    Start(rig);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.1);
    rig.driver.reply(KAUpdateChoiceInstall);
    Spin(0.1);
    rig.driver.acknowledgement();
    Spin(0.05);
    NSArray *log = Interesting(gLog);
    NSUInteger from = [log indexOfObject:@"UD expectedContentLength 1000"];
    gLog = from == NSNotFound ? [log mutableCopy] : [[log subarrayWithRange:NSMakeRange(from, log.count - from)] mutableCopy];
    ExpectLog(@[
        @"UD expectedContentLength 1000", @"UD dataOfLength 300", @"D failedToDownloadUpdate 2026.48.1 NSURLErrorDomain -1005", @"UD showUpdaterError SUSparkleErrorDomain 2001",
        @"UD dismissUpdateInstallation", @"D didAbortWithError SUSparkleErrorDomain 2001"
    ]);
}

static void TestManualVerificationFailure(void) {
    for (NSNumber *afterComplete in @[ @YES, @NO ]) {
        Begin([NSString stringWithFormat:@"G8 manual signature failure %@ download_complete", afterComplete.boolValue ? @"after" : @"before"]);
        Rig rig = MakeRig([NSString stringWithFormat:@"g8-sig-%@", afterComplete]);
        [rig.host.scripts addObject:@[ UpdateFound(), Result(@"available", nil) ]];
        NSMutableArray *steps = [@[ UpdateFound(), Event(@"download_started", @{ @"total_bytes" : @1000, @"resumed_bytes" : @0 }), Event(@"download_progress", @{ @"received_bytes" : @1000 }) ] mutableCopy];
        if (afterComplete.boolValue) [steps addObject:Event(@"download_complete", nil)];
        [steps addObject:Result(@"error", @"verification_failed")];
        [rig.host.scripts addObject:steps];
        Start(rig);
        Call(rig.updater, @"checkForUpdates");
        Spin(0.1);
        rig.driver.reply(KAUpdateChoiceInstall);
        Spin(0.1);
        rig.driver.acknowledgement();
        Spin(0.05);
        NSArray *log = Interesting(gLog);
        NSUInteger start = [log indexOfObject:@"UD dataOfLength 1000"];
        gLog = start == NSNotFound ? [log mutableCopy] : [[log subarrayWithRange:NSMakeRange(start + 1, log.count - start - 1)] mutableCopy];
        ExpectLog(@[
            @"D didDownloadUpdate 2026.48.1", @"D willExtractUpdate 2026.48.1", @"UD startExtracting", @"D didExtractUpdate 2026.48.1", @"UD showUpdaterError SUSparkleErrorDomain 4005",
            @"UD dismissUpdateInstallation", @"D didAbortWithError SUSparkleErrorDomain 4005"
        ]);
        Check([rig.driver.lastError.localizedDescription hasPrefix:@"The update is improperly signed"], @"signature text");
    }
}

static void TestAutomaticErrors(void) {
    Begin(@"G8 automatic download failure");
    Rig rig = MakeRig(@"auto-err");
    [rig.host.scripts addObject:@[ UpdateFound(), Event(@"download_started", @{ @"total_bytes" : @1000, @"resumed_bytes" : @0 }), Result(@"error", @"download_failed") ]];
    [rig.host.scripts addObject:@[ Result(@"error", @"offline") ]];
    Start(rig);
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.1);
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.1);
    NSMutableArray *filtered = [NSMutableArray array];
    for (NSString *line in gLog)
        if (![line hasPrefix:@"KVO"] && ![line hasPrefix:@"HELPER"]) [filtered addObject:line];
    gLog = filtered;
    ExpectLog(@[
        @"D mayPerformUpdateCheck 1", @"D didFindValidUpdate 2026.48.1",
        @"D willDownloadUpdate 2026.48.1 GET https://github.com/AdamEXu/arc-alive/releases/download/engine-2/ArcCore.zip UA=sparkle",
        @"D failedToDownloadUpdate 2026.48.1 NSURLErrorDomain -1005", @"D didAbortWithError SUSparkleErrorDomain 2001", @"D mayPerformUpdateCheck 1",
        @"D didAbortWithError SUSparkleErrorDomain 2001"
    ]);
}

static void TestRefusedChecks(void) {
    Begin(@"G9 refused checks");
    Rig rig = MakeRig(@"refused");
    rig.manager.refuse = YES;
    Start(rig);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.05);
    rig.driver.acknowledgement();
    Spin(0.05);
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.05);
    ExpectLog(@[
        @"D mayPerformUpdateCheck 0", @"UD showUpdaterError ArcRefusal 7", @"UD dismissUpdateInstallation", @"D didAbortWithError ArcRefusal 7", @"D mayPerformUpdateCheck 1",
        @"D didAbortWithError ArcRefusal 7"
    ]);
}

static void TestNotOwner(void) {
    Begin(@"manual check from another account");
    Rig rig = MakeRig(@"not-owner");
    rig.host.owner = NO;
    Start(rig);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.05);
    rig.driver.acknowledgement();
    Spin(0.05);
    ExpectLog(@[
        @"D mayPerformUpdateCheck 0", @"UD showUserInitiatedUpdateCheck", @"UD dismissUserInitiatedUpdateCheck", @"UD showUpdaterError SUSparkleErrorDomain 4005",
        @"UD dismissUpdateInstallation", @"D didAbortWithError SUSparkleErrorDomain 4005"
    ]);
    Check([rig.driver.lastError.localizedDescription isEqualToString:@"Arc is updated from another account on this Mac."], @"not-owner text");
    Check(!((BOOL(*)(id, SEL))objc_msgSend)(rig.updater, NSSelectorFromString(@"allowsAutomaticUpdates")), @"no automatic updates for another account");
}

static void TestStagedManualCheck(void) {
    Begin(@"M0 manual check with an update already staged");
    Rig rig = MakeRig(@"m0");
    StageGeneration(rig.host.root, nil);
    Start(rig);
    WriteJSON(StagedState(), [rig.host.root stringByAppendingPathComponent:@"state.json"]);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.05);
    rig.driver.reply(KAUpdateChoiceInstall);
    Spin(0.05);
    ExpectLog(@[
        @"D mayPerformUpdateCheck 0", @"D didFindValidUpdate 2026.48.1", @"UD showUpdateFound 2026.48.1 stage 2 user 1", @"D willInstallUpdate 2026.48.1",
        @"D updaterWillRelaunchApplication:", @"UD showInstallingUpdate terminated 0", @"HOST relaunch-waiter", @"HOST quit"
    ]);
}

static void TestAutomaticDownloadsOff(void) {
    Begin(@"automatic downloads off: offer without downloading");
    Rig rig = MakeRig(@"no-auto-download");
    rig.host.fakeDefaults.values[@"SUAutomaticallyUpdate"] = @NO;
    [rig.host.scripts addObject:@[ UpdateFound(), Result(@"available", nil) ]];
    Start(rig);
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.1);
    ExpectLog(@[
        @"D mayPerformUpdateCheck 1", @"KVO canCheckForUpdates 0", @"HELPER check --kind automatic --channel stable --no-stage --events", @"KVO canCheckForUpdates 1",
        @"D didFindValidUpdate 2026.48.1", @"UD showUpdateFound 2026.48.1 stage 0 user 0"
    ]);
}

static void TestFollowingBusyHelper(void) {
    Begin(@"R3 follow a helper this process did not start");
    Rig rig = MakeRig(@"follow");
    StageGeneration(rig.host.root, nil);
    [rig.host.scripts addObject:@[ Result(@"error", @"busy") ]];
    Start(rig);
    rig.host.busy = YES;
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.05);
    Check(!((BOOL(*)(id, SEL))objc_msgSend)(rig.updater, NSSelectorFromString(@"canCheckForUpdates")), @"canCheckForUpdates NO while following");
    WriteJSON(StagedState(), [rig.host.root stringByAppendingPathComponent:@"state.json"]);
    rig.host.busy = NO;
    Spin(0.1);
    NSMutableArray *filtered = [NSMutableArray array];
    for (NSString *line in gLog)
        if (![line hasPrefix:@"KVO"]) [filtered addObject:line];
    gLog = filtered;
    ExpectLog(@[ @"D mayPerformUpdateCheck 1", @"HELPER check --kind automatic --channel stable --events", @"D didFindValidUpdate 2026.48.1", @"D willInstallUpdateOnQuit 2026.48.1" ]);
}

static void TestChecksWaitForProbation(void) {
    Begin(@"D4 automatic checks wait for the probation commit, then run at once");
    Rig rig = MakeRig(@"probation");
    rig.host.fakeDefaults.values[@"SUEnableAutomaticChecks"] = @YES;
    NSString *statePath = [rig.host.root stringByAppendingPathComponent:@"state.json"];
    WriteJSON(@{ @"version" : @1, @"phase" : @"probation", @"last_check_at" : @"2026-11-27T08:00:00Z" }, statePath);
    [rig.host.scripts addObject:@[ Result(@"error", @"busy") ]];
    [rig.host.scripts addObject:@[ Event(@"checking", nil), Result(@"no_update", @"already_current") ]];
    Start(rig);
    Spin(0.1);
    Check(![gLog containsObject:@"HELPER check --kind automatic --channel stable --events"], @"no scheduled check during probation");
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.05);
    Check(CanCheck(rig), @"a busy answer during probation is not followed");
    [gLog removeAllObjects];
    Spin(0.1);
    ExpectLog(@[]);
    WriteJSON(@{ @"version" : @1, @"phase" : @"idle", @"last_check_at" : @"2026-11-27T08:00:00Z" }, statePath);
    Spin(0.02);
    ExpectLog(@[
        @"D mayPerformUpdateCheck 1", @"KVO canCheckForUpdates 0", @"HELPER check --kind automatic --channel stable --events", @"KVO canCheckForUpdates 1",
        @"D updaterDidNotFindUpdate:", @"D didAbortWithError SUSparkleErrorDomain 1001 user 0"
    ]);
}

static void TestHelperExitWithoutResultAndUnknownEvents(void) {
    Begin(@"R9 unknown events ignored; helper exit without a result");
    Rig rig = MakeRig(@"exit");
    [rig.host.scripts addObject:@[ Event(@"future_event", @{ @"x" : @1 }), @{ @"no_event" : @YES }, @{ @"exit_now" : @1 } ]];
    Start(rig);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.1);
    rig.driver.acknowledgement();
    Spin(0.05);
    ExpectLog(@[
        @"D mayPerformUpdateCheck 0", @"UD showUserInitiatedUpdateCheck", @"HELPER check --kind manual --channel stable --no-stage --events", @"UD dismissUserInitiatedUpdateCheck",
        @"UD showUpdaterError SUSparkleErrorDomain 2001", @"UD dismissUpdateInstallation", @"D didAbortWithError SUSparkleErrorDomain 2001"
    ]);
}

static void TestExceptionFallsBackToMinimal(void) {
    Begin(@"R5 exception in a callback switches to minimal mode");
    Rig rig = MakeRig(@"exception");
    rig.driver.raiseIn = @"showUpdateFound";
    [rig.host.scripts addObject:@[ UpdateFound(), Result(@"available", nil) ]];
    Start(rig);
    Call(rig.updater, @"checkForUpdates");
    Spin(0.1);
    Check([rig.host.fallbackReason hasPrefix:@"exception in"], @"fell back to minimal mode");
    Check(((BOOL(*)(id, SEL))objc_msgSend)(rig.updater, NSSelectorFromString(@"canCheckForUpdates")), @"canCheckForUpdates YES after fallback");
    [gLog removeAllObjects];
    Call(rig.updater, @"checkForUpdates");
    Call(rig.updater, @"checkForUpdatesInBackground");
    Spin(0.05);
    ExpectLog(@[]);
}

static void TestNotesAndItems(void) {
    Begin(@"R10 notes allowlist and appcast synthesis");
    Check(KAUpdateNotesAllowed(@"<h2>Chromium 159</h2><ul><li>Fix <a href=\"https://example.com/a?b=1&amp;c=2\">link</a> &amp; <code>x</code></li></ul>"), @"allowed notes pass");
    for (NSString *bad in @[ @"<script>alert(1)</script>", @"<p onclick=\"x\">a</p>", @"<a href=\"http://example.com\">a</a>", @"<p>]]></p>", @"<img src=x>", @"<p>unclosed",
                             @"<!-- c --><p>a</p>", @"<a href=\"javascript:alert(1)\">a</a>", @"<p>a & b</p>", @"<p>a > b</p>" ])
        Check(!KAUpdateNotesAllowed(bad), [@"refused: " stringByAppendingString:bad]);
    NSMutableString *big = [NSMutableString stringWithString:@"<p>"];
    while (big.length < 33 * 1024) [big appendString:@"aaaaaaaaaa"];
    [big appendString:@"</p>"];
    Check(!KAUpdateNotesAllowed(big), @"oversized notes refused");
    NSMutableDictionary *event = [UpdateFound() mutableCopy];
    NSMutableDictionary *release = [event[@"release"] mutableCopy];
    release[@"notes_html"] = @"<script>x</script>";
    release[@"critical"] = @YES;
    event[@"release"] = release;
    NSDictionary *parsed = KAUpdateReleaseFromEvent(event);
    Check(parsed[@"notes_html"] == nil, @"refused notes dropped");
    id item = KAUpdateMakeAppcastItem(parsed, nil, @"91540", NULL);
    Check([item valueForKey:@"itemDescription"] == nil, @"no description for refused notes");
    Check(((BOOL(*)(id, SEL))objc_msgSend)(item, @selector(isCriticalUpdate)), @"critical flag");
    Check([[[item valueForKey:@"fileURL"] absoluteString] hasPrefix:@"https://github.com/AdamEXu/arc-alive/"], @"enclosure URL");
    Check([[item valueForKey:@"title"] isEqual:@"Arc Alive 2026.48.1"], @"title is Arc Alive <release id>");
    NSString *xml = KAUpdateAppcastXML(@{ @"id" : @"2026.48.1&<x>", @"build" : @100003, @"download_bytes" : @5 }, [NSDate dateWithTimeIntervalSince1970:0]);
    Check([xml rangeOfString:@"2026.48.1&amp;&lt;x&gt;"].location != NSNotFound, @"XML escaping");
    Check([xml rangeOfString:@"criticalUpdate"].location == NSNotFound, @"no critical element for normal releases");
    NSString *reason = nil;
    Check(KAUpdateSparkleClassesUsable(&reason), [@"constructor self-test: " stringByAppendingString:reason ?: @""]);
}

static void TestURLRewrites(void) {
    Begin(@"URL rewrites");
    NSDictionary *table = @{
        @"https://releases.arc.net/release/Arc-latest.dmg" : @"https://github.com/AdamEXu/arc-alive/releases/latest",
        @"https://arc.net/release-notes" : @"https://arc.axu.dev/release-notes/{release_id}",
        @"https://resources.arc.net/hc/en-us/articles/21489650267031-Updates-in-Arc" : @"https://arc.axu.dev/release-notes/{release_id}",
    };
    Check([KAUpdateRewriteURL([NSURL URLWithString:@"https://releases.arc.net/release/Arc-latest.dmg"], table, @"2026.48.1").absoluteString isEqual:@"https://github.com/AdamEXu/arc-alive/releases/latest"], @"download manually");
    Check([KAUpdateRewriteURL([NSURL URLWithString:@"https://arc.net/release-notes/"], table, @"2026.48.1").absoluteString isEqual:@"https://arc.axu.dev/release-notes/2026.48.1"], @"what's new");
    Check([KAUpdateRewriteURL([NSURL URLWithString:@"https://resources.arc.net/hc/en-us/articles/21489650267031-Updates-in-Arc"], table, nil).absoluteString isEqual:@"https://arc.axu.dev/release-notes/"], @"learn more without a release");
    Check(KAUpdateRewriteURL([NSURL URLWithString:@"https://arc.net/release-notes/other"], table, @"x") == nil, @"only exact matches");
    Check(KAUpdateRewriteURL([NSURL URLWithString:@"https://arc.net/"], table, @"x") == nil, @"other arc.net pages untouched");
    Check([KAUpdateRewriteURL([NSURL URLWithString:@"HTTPS://ARC.NET/release-notes"], table, @"x").absoluteString isEqual:@"https://arc.axu.dev/release-notes/x"], @"scheme and host case ignored");
    Check(KAUpdateRewriteURL([NSURL URLWithString:@"http://arc.net/release-notes"], table, @"x") == nil, @"plain http untouched");
    NSString *large = [@"data:text/plain," stringByPaddingToLength:1 << 20 withString:@"a" startingAtIndex:0];
    Check(KAUpdateRewriteURL([NSURL URLWithString:large], table, @"x") == nil, @"large data URL untouched");
}

int main(int argc, char **argv) {
    @autoreleasepool {
        gLog = [NSMutableArray array];
        gFailures = [NSMutableArray array];
        gKALines = [NSMutableArray array];
        gKeepAlive = [NSMutableArray array];
        gTestRoot = argc > 1 ? @(argv[1]) : [NSTemporaryDirectory() stringByAppendingPathComponent:@"updateui-test"];
        [[NSFileManager defaultManager] createDirectoryAtPath:gTestRoot withIntermediateDirectories:YES attributes:nil error:nil];
#ifdef KA_TEST_REAL_SPARKLE
        const char *sparkle = getenv("KA_TEST_SPARKLE");
        if (!sparkle || !dlopen(sparkle, RTLD_NOW)) {
            fprintf(stderr, "could not load Sparkle from %s\n", sparkle ?: "(unset)");
            return 2;
        }
#endif
        NSString *reason = nil;
        if (!KAUpdateSparkleClassesUsable(&reason)) {
            fprintf(stderr, "self-test failed: %s\n", reason.UTF8String);
            return 1;
        }
        KAUpdateInstallStandIn(^id<KAUpdateHost> {
            return gNextHost;
        }, ^(NSString *why) {
            Record(@"HOST minimal %@", why);
        });
        TestClassSwap();
        TestManualNoUpdate();
        TestManualUpdateToRelaunch();
        TestDismissAndCheckAgain();
        TestCancelDuringCheck();
        TestCancelDuringDownload();
        TestAutomaticBannerRestart();
        TestManualCheckWhileWorking();
        TestAutomaticNoUpdate();
        TestInstallOnQuitAndRelaunchShowNothing();
        TestStagedAtLaunch();
        TestCanCheckWhileStaged();
        TestChecksWaitForProbation();
        TestInstallFailureRecordedSilently();
        TestManualErrors();
        TestManualDownloadErrors();
        TestManualVerificationFailure();
        TestAutomaticErrors();
        TestRefusedChecks();
        TestNotOwner();
        TestStagedManualCheck();
        TestAutomaticDownloadsOff();
        TestFollowingBusyHelper();
        TestHelperExitWithoutResultAndUnknownEvents();
        TestExceptionFallsBackToMinimal();
        TestNotesAndItems();
        TestURLRewrites();
        for (NSString *failure in gFailures) fprintf(stderr, "FAIL %s\n", failure.UTF8String);
        if (gFailures.count) return 1;
        printf("update UI stand-in tests passed%s\n",
#ifdef KA_TEST_REAL_SPARKLE
               " (real Sparkle)"
#else
               ""
#endif
        );
        return 0;
    }
}
