#import "ka.h"

static NSString *gStoreRoot;
static id gLastTarget;
static int gFailures;

void KAUpdateGateSetNativeUI(BOOL native) {}
void KAUpdateStartMinimalChecks(void) {}
NSString *KAUpdateGateStoreRoot(void) { return gStoreRoot; }
BOOL KAUpdateGateIsOwner(void) { return YES; }
BOOL KAUpdateHelperLockBusy(void) { return NO; }
NSArray *KAUpdateCheckCommand(NSString *kind) { return @[]; }
pid_t KAUpdateSpawnEventHelper(NSArray *command, int *outputFD) { return -1; }
BOOL KAUpdateSpawnRelaunchWaiter(void) { return NO; }
NSDictionary *KAUpdateReadUserState(void) { return @{}; }
BOOL KAUpdateMutateUserState(BOOL (^mutator)(NSMutableDictionary *state)) { return NO; }
void KAInstallUpdateGate(void) {}
void KAInstallArgs(void) {}
void KAInstallNet(void) {}
void KAInstallEngineLoader(void) {}
void KAInstallCloudKit(void) {}
void KAInstallAuth(void) {}
void KAInstallAccountControls(void) {}
void KAInstallFirestore(void) {}
void KAInstallFlags(void) {}
void KAInstallDefaults(void) {}
void KAInstallUpdates(void) {}
void KAInstallBundleHygiene(void) {}
void KAInstallImportCleanup(void) {}
void KAInstallVersionLine(void) {}

@interface LoadParams : NSObject
@property(strong) NSURL *url;
@end
@implementation LoadParams
@end

@interface ArcWebContentsNavigationController : NSObject
@end

@implementation ArcWebContentsNavigationController
#ifdef KA_TEST_WRONG_SHAPE
- (void)load:(id)target initiatorOrigin:(id)origin {
    gLastTarget = target;
}
- (id)load:(id)target initiatorOrigin:(id)origin transition:(int)transition fromAddressBar:(BOOL)address typedWithHttpScheme:(BOOL)typed {
    gLastTarget = target;
    return self;
}
#else
- (id)load:(id)target initiatorOrigin:(id)origin {
    gLastTarget = target;
    return self;
}
- (id)load:(id)target initiatorOrigin:(id)origin transition:(NSInteger)transition fromAddressBar:(BOOL)address typedWithHttpScheme:(BOOL)typed {
    gLastTarget = target;
    return transition == 7 && address && !typed ? self : nil;
}
#endif
@end

static void Check(BOOL condition, NSString *what) {
    if (condition) return;
    fprintf(stderr, "FAIL: %s\n", what.UTF8String);
    gFailures++;
}

__attribute__((unused)) static id Load(id target) {
    ArcWebContentsNavigationController *controller = [ArcWebContentsNavigationController new];
    gLastTarget = nil;
    ((void (*)(id, SEL, id, id))objc_msgSend)(controller, NSSelectorFromString(@"load:initiatorOrigin:"), target, nil);
    return gLastTarget;
}

static id LoadFull(id target, BOOL *returnedSelf) {
    ArcWebContentsNavigationController *controller = [ArcWebContentsNavigationController new];
    gLastTarget = nil;
    id result = ((id(*)(id, SEL, id, id, NSInteger, BOOL, BOOL))objc_msgSend)(controller, NSSelectorFromString(@"load:initiatorOrigin:transition:fromAddressBar:typedWithHttpScheme:"), target, nil, 7, YES, NO);
    if (returnedSelf) *returnedSelf = result == controller;
    return gLastTarget;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        gStoreRoot = @(argv[1]);
        IMP openBefore = class_getMethodImplementation(objc_getClass("NSWorkspace"), @selector(openURL:));
        IMP loadBefore = class_getMethodImplementation([ArcWebContentsNavigationController class], NSSelectorFromString(@"load:initiatorOrigin:"));
        KAInstallUpdateUI();
        Check(class_getMethodImplementation(objc_getClass("NSWorkspace"), @selector(openURL:)) != openBefore, @"NSWorkspace openURL: hooked");
        NSURL *notes = [NSURL URLWithString:@"https://arc.net/release-notes"];
        __attribute__((unused)) NSURL *ours = [NSURL URLWithString:@"https://arc.axu.dev/release-notes/2026.47.2"];
#ifdef KA_TEST_WRONG_SHAPE
        Check(class_getMethodImplementation([ArcWebContentsNavigationController class], NSSelectorFromString(@"load:initiatorOrigin:")) == loadBefore,
              @"load:initiatorOrigin: with another shape left alone");
        Check(LoadFull(notes, NULL) == notes, @"full load with another shape left alone");
#else
        (void)loadBefore;
        Check([Load(notes) isEqual:ours], @"What's New URL rewritten");
        Check([Load(@"https://arc.net/release-notes/") isEqual:ours.absoluteString], @"string target rewritten");
        LoadParams *params = [LoadParams new];
        params.url = [NSURL URLWithString:@"https://resources.arc.net/hc/en-us/articles/21489650267031-Updates-in-Arc"];
        Check(Load(params) == params && [params.url isEqual:ours], @"parameter object rewritten in place");
        NSURL *other = [NSURL URLWithString:@"https://arc.net/release-notes?platform=mac"];
        Check(Load(other) == other, @"other arc.net URL untouched");
        NSURL *page = [NSURL URLWithString:@"https://example.com/"];
        Check(Load(page) == page, @"ordinary page untouched");
        Check(Load(nil) == nil, @"nil target passed through");
        Check(Load(@"not a url") != nil, @"unparseable string passed through");
        BOOL returnedSelf = NO;
        Check([LoadFull(notes, &returnedSelf) isEqual:ours] && returnedSelf, @"full load rewritten with its arguments intact");
#endif
    }
    if (gFailures) return 1;
    printf("update UI link tests passed%s\n",
#ifdef KA_TEST_WRONG_SHAPE
           " (other method shapes)"
#else
           ""
#endif
    );
    return 0;
}
