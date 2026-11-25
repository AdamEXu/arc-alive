#import "ka.h"

static void KAApplyFirestoreHost(id settings, NSURL *target) {
    NSString *host = target.port ? [NSString stringWithFormat:@"%@:%@", target.host, target.port] : target.host;
    [settings setValue:host forKey:@"host"];
    ((void (*)(id, SEL, BOOL))objc_msgSend)(settings, NSSelectorFromString(@"setSslEnabled:"), ![target.scheme isEqualToString:@"http"]);
}

void KAInstallFirestore(void) {
    Class fs = objc_getClass("FIRFirestore");
    if (!fs) return;
    NSURL *redirect = KAServiceRedirect(@"firestore");
    // disableNetwork alone still lets the gRPC channel connect once; a host
    // under the reserved .invalid TLD can never resolve.
    NSURL *target = redirect ?: [NSURL URLWithString:@"https://firestore.keepalive.invalid"];
    static IMP origSet;

    KASwizzle(fs, NSSelectorFromString(@"setSettings:"), ^(id self, id settings) {
        settings = [settings copy];
        KAApplyFirestoreHost(settings, target);
        ((void (*)(id, SEL, id))origSet)(self, NSSelectorFromString(@"setSettings:"), settings);
    }, &origSet);

    if (redirect) return;

    static IMP origFor;
    static char kDisabled;
    SEL forSel = NSSelectorFromString(@"firestoreForApp:database:");
    KASwizzleClass(fs, forSel, ^id(id self, id app, NSString *db) {
        id inst = ((id(*)(id, SEL, id, id))origFor)(self, forSel, app, db);
        if (inst && !objc_getAssociatedObject(inst, &kDisabled)) {
            objc_setAssociatedObject(inst, &kDisabled, @YES, OBJC_ASSOCIATION_RETAIN);
            KALog(@"firestore: network disabled for %@", db);
            ((void (*)(id, SEL, id))objc_msgSend)(inst, NSSelectorFromString(@"disableNetworkWithCompletion:"), nil);
        }
        return inst;
    }, &origFor);
    KASwizzle(fs, NSSelectorFromString(@"enableNetworkWithCompletion:"), ^(id self, void (^done)(NSError *)) {
        if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
    }, NULL);
}
