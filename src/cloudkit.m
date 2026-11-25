#import "ka.h"

static const NSInteger kCKAccountStatusNoAccount = 3;
static const NSInteger kCKErrorNotAuthenticated = 9;

static id gContainer;
static id gDatabase;

static NSError *KACloudKitError(void) {
    return [NSError errorWithDomain:@"CKErrorDomain"
                               code:kCKErrorNotAuthenticated
                           userInfo:@{NSLocalizedDescriptionKey : @"iCloud is disabled by Arc keep-alive"}];
}

static Class KAMakeSubclass(const char *superName, const char *name) {
    Class sup = objc_getClass(superName);
    if (!sup) return Nil;
    Class cls = objc_allocateClassPair(sup, name, 0);
    if (!cls) return objc_getClass(name);
    objc_registerClassPair(cls);
    return cls;
}

static void KAAdd(Class cls, SEL sel, id block, const char *types) {
    class_replaceMethod(cls, sel, imp_implementationWithBlock(block), types);
}

// The ad-hoc signed app has no iCloud container entitlement, so any real
// CKContainer construction throws. Callers get a container whose account is
// reported as absent, which is the state the app already handles gracefully.
void KAInstallCloudKit(void) {
    if ([KAConfigValue(@"cloudKit.enabled") boolValue]) return;
    Class containerCls = KAMakeSubclass("CKContainer", "KAOfflineCKContainer");
    Class databaseCls = KAMakeSubclass("CKDatabase", "KAOfflineCKDatabase");
    if (!containerCls || !databaseCls) return;

    KAAdd(databaseCls, @selector(addOperation:), ^(id self, NSOperation *op) {
        KALog(@"CloudKit: dropped %@", NSStringFromClass([op class]));
    }, "v@:@");
    KAAdd(databaseCls, NSSelectorFromString(@"databaseScope"), ^NSInteger(id self) {
        return 2;
    }, "q@:");

    gDatabase = class_createInstance(databaseCls, 0);
    gContainer = class_createInstance(containerCls, 0);

    KAAdd(containerCls, NSSelectorFromString(@"containerIdentifier"), ^NSString *(id self) {
        return @"iCloud.net.arc.sidebar";
    }, "@@:");
    KAAdd(containerCls, NSSelectorFromString(@"accountStatusWithCompletionHandler:"), ^(id self, void (^done)(NSInteger, NSError *)) {
        if (done) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ done(kCKAccountStatusNoAccount, nil); });
    }, "v@:@?");
    KAAdd(containerCls, NSSelectorFromString(@"fetchUserRecordIDWithCompletionHandler:"), ^(id self, void (^done)(id, NSError *)) {
        if (done) dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ done(nil, KACloudKitError()); });
    }, "v@:@?");
    for (NSString *sel in @[ @"privateCloudDatabase", @"publicCloudDatabase", @"sharedCloudDatabase" ]) {
        KAAdd(containerCls, NSSelectorFromString(sel), ^id(id self) {
            return gDatabase;
        }, "@@:");
    }
    KAAdd(containerCls, @selector(addOperation:), ^(id self, NSOperation *op) {
        KALog(@"CloudKit: dropped %@", NSStringFromClass([op class]));
    }, "v@:@");

    Class ck = objc_getClass("CKContainer");
    KASwizzleClass(ck, NSSelectorFromString(@"defaultContainer"), ^id(id self) {
        return gContainer;
    }, NULL);
    KASwizzleClass(ck, NSSelectorFromString(@"containerWithIdentifier:"), ^id(id self, NSString *ident) {
        return gContainer;
    }, NULL);
}
