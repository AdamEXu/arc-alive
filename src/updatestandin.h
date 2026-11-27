#import "ka.h"

typedef NS_ENUM(NSInteger, KAUpdateUserStage) {
    KAUpdateUserStageNotDownloaded = 0,
    KAUpdateUserStageDownloaded = 1,
    KAUpdateUserStageInstalling = 2,
};

typedef NS_ENUM(NSInteger, KAUpdateChoice) {
    KAUpdateChoiceSkip = 0,
    KAUpdateChoiceInstall = 1,
    KAUpdateChoiceDismiss = 2,
};

@protocol KAUpdateHelperRun <NSObject>
- (void)cancel;
@end

// Side effects of the stand-in, so the session logic can be driven by a
// scripted helper in tests. Every callback a host makes must arrive on the
// main queue, after the call that registered it has returned.
@protocol KAUpdateHost <NSObject>
- (NSString *)storeRoot;
- (BOOL)isStoreOwner;
- (BOOL)helperBusy;
- (NSArray *)checkCommandForKind:(NSString *)kind;
- (id<KAUpdateHelperRun>)runHelper:(NSArray *)command onEvent:(void (^)(NSDictionary *event))onEvent onExit:(void (^)(int status))onExit;
- (BOOL)spawnRelaunchWaiter;
- (void)requestQuit;
- (void)after:(NSTimeInterval)delay perform:(dispatch_block_t)block;
- (NSDictionary *)userState;
- (void)mutateUserState:(BOOL (^)(NSMutableDictionary *state))mutator;
- (void)fallBackToMinimal:(NSString *)reason;
- (id)defaults;
- (NSDictionary *)hostInfo;
@optional
- (void)updaterStarted;
@end

@interface KAUpdateSession : NSObject
- (instancetype)initWithUpdater:(id)updater delegate:(id)delegate userDriver:(id)userDriver host:(id<KAUpdateHost>)host;
@property(nonatomic, readonly) BOOL disabled;
@property(nonatomic, readonly) BOOL canCheckForUpdates;
@property(nonatomic, readonly) BOOL sessionInProgress;
@property(nonatomic, readonly) NSDate *lastUpdateCheckDate;
@property(nonatomic, copy) NSDictionary *httpHeaders;
- (BOOL)startUpdater;
- (void)checkForUpdates;
- (void)checkForUpdatesInBackground;
- (void)checkForUpdateInformation;
- (void)resetUpdateCycle;
- (BOOL)automaticallyChecksForUpdates;
- (void)setAutomaticallyChecksForUpdates:(BOOL)value;
- (BOOL)automaticallyDownloadsUpdates;
- (void)setAutomaticallyDownloadsUpdates:(BOOL)value;
- (BOOL)allowsAutomaticUpdates;
- (NSTimeInterval)updateCheckInterval;
- (void)setUpdateCheckInterval:(NSTimeInterval)value;
- (NSURL *)feedURL;
@end

extern NSString *const KAUpdateUpdaterClassName;

Class KAUpdateStandInClass(void);
BOOL KAUpdateSparkleClassesUsable(NSString **reason);
BOOL KAUpdateArcObjectsUsable(id delegate, id userDriver, NSString **reason);
BOOL KAUpdateInstallStandIn(id<KAUpdateHost> (^hostFactory)(void), void (^fallback)(NSString *reason));
KAUpdateSession *KAUpdateSessionForUpdater(id updater);
NSArray<NSString *> *KAUpdateTrappedSelectors(void);

NSDictionary *KAUpdateReleaseFromEvent(NSDictionary *event);
NSDictionary *KAUpdateReleaseFromGeneration(NSString *generationDirectory);
NSString *KAUpdateAppcastXML(NSDictionary *release, NSDate *date);
id KAUpdateMakeAppcastItem(NSDictionary *release, id applicationComparator, NSString *hostVersion, NSString **how);
id KAUpdateMakeUserUpdateState(NSInteger stage, BOOL userInitiated);
BOOL KAUpdateNotesAllowed(NSString *html);
NSURL *KAUpdateRewriteURL(NSURL *url, NSDictionary *table, NSString *releaseID);
