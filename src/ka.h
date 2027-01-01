#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <objc/runtime.h>

NSDictionary *KAConfig(void);
id KAConfigValue(NSString *keyPath);
id KADefaultConfigValue(NSString *keyPath);
NSString *KAArcSupportDir(void);
NSString *KAConfigDir(void);

void KALog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);

BOOL KASwizzle(Class cls, SEL sel, id block, IMP *orig);
BOOL KASwizzleClass(Class cls, SEL sel, id block, IMP *orig);

NSURL *KAServiceRedirect(NSString *service);
NSURL *KAEffectiveRedirect(NSString *service);
NSString *KAServiceForURL(NSURL *url);
NSURL *KARewrite(NSURL *url, NSURL *target);
NSString *KAHostResolverRules(void);

extern NSString *const KAMockKeychainSwitch;
NSString *KALocalUserID(void);
NSString *KALocalUserName(void);
NSString *KALocalUserEmail(void);
NSString *KALocalUserAvatarString(void);
NSDate *KALocalUserCreatedAt(void);
BOOL KAMockKeychainEnabled(void);
void KACheckKeychain(void);
void KAInstallUpdateGate(void);
void KAUpdateGatePrepareForReexec(void);
void KAUpdateGateFinalizeLaunch(void);
void KAUpdateGateSetNativeUI(BOOL native);
void KAUpdateStartMinimalChecks(void);
NSString *KAUpdateGateStoreRoot(void);
BOOL KAUpdateGateIsOwner(void);
NSArray *KAUpdateCheckCommand(NSString *kind);
pid_t KAUpdateSpawnEventHelper(NSArray *command, int *outputFD);
BOOL KAUpdateSpawnRelaunchWaiter(void);
BOOL KAUpdateHelperLockBusy(void);
NSDictionary *KAUpdateReadUserState(void);
BOOL KAUpdateMutateUserState(BOOL (^mutator)(NSMutableDictionary *state));
void KAUpdateDecideUIMode(void);
BOOL KAUpdateNativeUISelected(void);
void KAInstallUpdateUI(void);
NSString *KAUpdateInstalledReleaseID(void);
NSNumber *KAUpdateInstalledReleaseBuild(void);
void KAInstallVersionLine(void);
void KAInstallSparkleStubs(void);
void KAInstallArgs(void);
void KAInstallNet(void);
void KAInstallEngineLoader(void);
void KAInstallCloudKit(void);
void KAInstallAuth(void);
void KAInstallAccountControls(void);
void KAInstallFirestore(void);
void KAInstallFlags(void);
void KAInstallDefaults(void);
void KAInstallUpdates(void);
void KAInstallBundleHygiene(void);
void KAInstallImportCleanup(void);
