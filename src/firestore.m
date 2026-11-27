#import "ka.h"

static void KAApplyFirestoreHost(id settings, NSURL *target) {
    NSString *host = target.port ? [NSString stringWithFormat:@"%@:%@", target.host, target.port] : target.host;
    [settings setValue:host forKey:@"host"];
    ((void (*)(id, SEL, BOOL))objc_msgSend)(settings, NSSelectorFromString(@"setSslEnabled:"), ![target.scheme isEqualToString:@"http"]);
}

static BOOL KAIsLocalMemberSnapshot(id snapshot) {
    NSString *uid = KALocalUserID();
    if (!uid) return NO;
    id reference = ((id (*)(id, SEL))objc_msgSend)(snapshot, NSSelectorFromString(@"reference"));
    NSString *path = ((id (*)(id, SEL))objc_msgSend)(reference, NSSelectorFromString(@"path"));
    NSString *wanted = [NSString stringWithFormat:@"users/%@", uid];
    return [path isEqualToString:wanted] || [path isEqualToString:[@"/" stringByAppendingString:wanted]];
}

static void KALogLocalMemberOnce(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        KALog(@"firestore: answering users/%@ from the local session", KALocalUserID());
    });
}

static id KALocalMemberTimestamp(void) {
    Class timestamp = objc_getClass("FIRTimestamp");
    NSDate *created = KALocalUserCreatedAt();
    if (!timestamp || !created) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(timestamp, NSSelectorFromString(@"timestampWithDate:"), created);
}

static NSDictionary *KALocalMemberData(void) {
    NSString *uid = KALocalUserID();
    if (!uid) return nil;
    NSMutableDictionary *data = [@{
        @"name" : KALocalUserName() ?: @"Arc User",
        @"email" : KALocalUserEmail() ?: @"arc-user@keepalive.invalid",
        @"avatar_1024" : KALocalUserAvatarString() ?: @"",
        @"avatar_128" : KALocalUserAvatarString() ?: @"",
    } mutableCopy];
    id created = KALocalMemberTimestamp();
    if (created) data[@"created_at"] = created;
    return data;
}

static id KAValueForMemberField(id key) {
    NSDictionary *data = KALocalMemberData();
    if (!data) return nil;
    if ([key isKindOfClass:[NSString class]]) return data[key];
    return nil;
}

// Arc subscribes to users/{uid}; with Firestore offline the document snapshot
// has no data, which Arc decodes as a null member and then treats as a
// conversion failure. A document already in Firestore's local cache wins; only a
// missing one is answered from the local session. RemoteUser.id is a
// @DocumentID, so the answer must not carry an "id" field: Firestore's decoder
// rejects a document whose fields collide with its @DocumentID property.
static BOOL KAAnswersLocalMember(id snapshot, IMP origExists) {
    if (!KAIsLocalMemberSnapshot(snapshot)) return NO;
    if (((BOOL (*)(id, SEL))origExists)(snapshot, NSSelectorFromString(@"exists"))) return NO;
    KALogLocalMemberOnce();
    return YES;
}

static void KAInstallMemberSnapshotAnswers(void) {
    Class snapshot = objc_getClass("FIRDocumentSnapshot");
    if (!snapshot) return;

    static IMP origExists, origData, origDataWithBehavior, origValueForField, origValueForFieldBehavior, origSubscript;

    if (!KASwizzle(snapshot, NSSelectorFromString(@"exists"), ^BOOL(id self) {
            if (KAAnswersLocalMember(self, origExists)) return YES;
            return ((BOOL (*)(id, SEL))origExists)(self, NSSelectorFromString(@"exists"));
        }, &origExists))
        return;

    KASwizzle(snapshot, NSSelectorFromString(@"data"), ^id(id self) {
        if (KAAnswersLocalMember(self, origExists)) return KALocalMemberData();
        return ((id (*)(id, SEL))origData)(self, NSSelectorFromString(@"data"));
    }, &origData);

    KASwizzle(snapshot, NSSelectorFromString(@"dataWithServerTimestampBehavior:"), ^id(id self, NSInteger behavior) {
        if (KAAnswersLocalMember(self, origExists)) return KALocalMemberData();
        return ((id (*)(id, SEL, NSInteger))origDataWithBehavior)(self, NSSelectorFromString(@"dataWithServerTimestampBehavior:"), behavior);
    }, &origDataWithBehavior);

    KASwizzle(snapshot, NSSelectorFromString(@"valueForField:"), ^id(id self, id key) {
        if (KAAnswersLocalMember(self, origExists)) return KAValueForMemberField(key);
        return ((id (*)(id, SEL, id))origValueForField)(self, NSSelectorFromString(@"valueForField:"), key);
    }, &origValueForField);

    KASwizzle(snapshot, NSSelectorFromString(@"valueForField:serverTimestampBehavior:"), ^id(id self, id key, NSInteger behavior) {
        if (KAAnswersLocalMember(self, origExists)) return KAValueForMemberField(key);
        return ((id (*)(id, SEL, id, NSInteger))origValueForFieldBehavior)(self, NSSelectorFromString(@"valueForField:serverTimestampBehavior:"), key, behavior);
    }, &origValueForFieldBehavior);

    KASwizzle(snapshot, NSSelectorFromString(@"objectForKeyedSubscript:"), ^id(id self, id key) {
        if (KAAnswersLocalMember(self, origExists)) return KAValueForMemberField(key);
        return ((id (*)(id, SEL, id))origSubscript)(self, NSSelectorFromString(@"objectForKeyedSubscript:"), key);
    }, &origSubscript);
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

    BOOL localAuth = [KAConfigValue(@"auth.mode") isEqual:@"local"];
    if (localAuth) {
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        if ([defaults objectForKey:@"shouldHandleRemoteUserConversionError"]) {
            [defaults removeObjectForKey:@"shouldHandleRemoteUserConversionError"];
            KALog(@"firestore: cleared stale remote-user failure marker");
        }
    }

    if (!redirect) {
        if (localAuth) KAInstallMemberSnapshotAnswers();
    } else {
        return;
    }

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
