#import "ka.h"

@interface KAArchived : NSObject <NSCoding>
@property(copy) NSDictionary *values;
@end

@implementation KAArchived
- (void)encodeWithCoder:(NSCoder *)c {
    [self.values enumerateKeysAndObjectsUsingBlock:^(NSString *k, id v, BOOL *stop) {
        if (CFGetTypeID((__bridge CFTypeRef)v) == CFBooleanGetTypeID()) [c encodeBool:[v boolValue] forKey:k];
        else [c encodeObject:v forKey:k];
    }];
}
- (instancetype)initWithCoder:(NSCoder *)c {
    return nil;
}
@end
@interface KAArchivedUser : KAArchived
@end
@implementation KAArchivedUser
@end
@interface KAArchivedToken : KAArchived
@end
@implementation KAArchivedToken
@end
@interface KAArchivedMetadata : KAArchived
@end
@implementation KAArchivedMetadata
@end

typedef struct {
    NSString *uid, *name, *email;
    NSURL *avatar;
    NSDate *created;
} KAStoredUser;

static BOOL gHaveUser;
static KAStoredUser gUser;

static NSDate *KADate(id v) {
    if ([v isKindOfClass:[NSNumber class]]) return [NSDate dateWithTimeIntervalSinceReferenceDate:[v doubleValue]];
    if ([v isKindOfClass:[NSString class]]) return [[NSISO8601DateFormatter new] dateFromString:v];
    return nil;
}

static NSString *KAString(id v) {
    return [v isKindOfClass:[NSString class]] && [v length] ? v : nil;
}

static BOOL KALoadStoredUser(void) {
    NSString *path = KAString(KAConfigValue(@"auth.stateFile")) ?: [KAArcSupportDir() stringByAppendingPathComponent:@"StorableAuthState.json"];
    NSData *data = [NSData dataWithContentsOfFile:path.stringByExpandingTildeInPath];
    if (!data) return NO;
    NSDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![root isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *user = [root valueForKeyPath:@"session.user"];
    if (![user isKindOfClass:[NSDictionary class]] || !KAString(user[@"id"])) return NO;
    gUser.uid = KAString(user[@"id"]);
    gUser.name = KAString(user[@"name"]);
    gUser.email = KAString(user[@"email"]);
    NSString *avatar = KAString(user[@"avatarUrl"]) ?: KAString(user[@"avatarURL"]);
    gUser.avatar = avatar ? [NSURL URLWithString:avatar] : nil;
    gUser.created = KADate(user[@"createdAt"]) ?: [NSDate date];
    return YES;
}

static NSString *KABase64URL(id json) {
    NSData *d = [NSJSONSerialization dataWithJSONObject:json options:0 error:nil];
    NSString *s = [d base64EncodedStringWithOptions:0];
    s = [s stringByReplacingOccurrencesOfString:@"+" withString:@"-"];
    s = [s stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    return [s stringByReplacingOccurrencesOfString:@"=" withString:@""];
}

static NSString *KALocalIDToken(void) {
    long now = (long)[NSDate date].timeIntervalSince1970;
    NSMutableDictionary *claims = [@{
        @"iss" : @"arc-keepalive-local",
        @"aud" : @"arc-keepalive-local",
        @"sub" : gUser.uid,
        @"user_id" : gUser.uid,
        @"iat" : @(now),
        @"auth_time" : @(now),
        @"exp" : @4102444800,
    } mutableCopy];
    if (gUser.email) claims[@"email"] = gUser.email;
    if (gUser.name) claims[@"name"] = gUser.name;
    return [NSString stringWithFormat:@"%@.%@.", KABase64URL(@{@"alg" : @"none", @"typ" : @"JWT"}), KABase64URL(claims)];
}

static id KABuildUser(id auth) {
    id options = [[auth valueForKey:@"app"] valueForKey:@"options"];
    NSString *apiKey = [options valueForKey:@"APIKey"] ?: @"";
    NSString *appID = [options valueForKey:@"googleAppID"] ?: @"";

    KAArchivedToken *token = [KAArchivedToken new];
    token.values = @{
        @"APIKey" : apiKey,
        @"refreshToken" : @"arc-keepalive-local",
        @"accessToken" : KALocalIDToken(),
        @"accessTokenExpirationDate" : [NSDate dateWithTimeIntervalSince1970:4102444800],
    };
    KAArchivedMetadata *meta = [KAArchivedMetadata new];
    meta.values = @{@"creationDate" : gUser.created, @"lastSignInDate" : [NSDate date]};

    NSMutableDictionary *u = [@{
        @"userID" : gUser.uid,
        @"APIKey" : apiKey,
        @"firebaseAppID" : appID,
        @"tokenService" : token,
        @"metadata" : meta,
        @"anonymous" : @NO,
        @"emailVerified" : @YES,
        @"hasEmailPassword" : @YES,
    } mutableCopy];
    if (gUser.email) u[@"email"] = gUser.email;
    if (gUser.name) u[@"displayName"] = gUser.name;
    if (gUser.avatar) u[@"photoURL"] = gUser.avatar;
    KAArchivedUser *user = [KAArchivedUser new];
    user.values = u;

    NSKeyedArchiver *ar = [[NSKeyedArchiver alloc] initRequiringSecureCoding:NO];
    [ar setClassName:@"FIRUser" forClass:[KAArchivedUser class]];
    [ar setClassName:@"FIRSecureTokenService" forClass:[KAArchivedToken class]];
    [ar setClassName:@"FIRUserMetadata" forClass:[KAArchivedMetadata class]];
    [ar encodeObject:user forKey:NSKeyedArchiveRootObjectKey];
    [ar finishEncoding];

    NSKeyedUnarchiver *un = [[NSKeyedUnarchiver alloc] initForReadingFromData:ar.encodedData error:nil];
    un.requiresSecureCoding = NO;
    id fir = nil;
    @try {
        fir = [un decodeObjectForKey:NSKeyedArchiveRootObjectKey];
    } @catch (NSException *e) {
        KALog(@"auth: decode exception %@", e);
    }
    [un finishDecoding];
    if (!fir) {
        KALog(@"auth: could not build Firebase user (%@)", un.error);
        return nil;
    }
    ((void (*)(id, SEL, id))objc_msgSend)(fir, NSSelectorFromString(@"setAuth:"), auth);
    return fir;
}

// Firebase normally restores the signed-in user from a Keychain group that only
// the vendor-signed app can read. Without it the app sees no Firebase user and
// discards its own session record, and sign-ups are closed server-side, so the
// user is recreated locally from the app's own session record instead.
void KAInstallAuth(void) {
    if (![KAConfigValue(@"auth.mode") isEqual:@"local"]) return;
    gHaveUser = KALoadStoredUser();
    if (!gHaveUser) {
        KALog(@"auth: no stored session; leaving Firebase untouched");
        return;
    }
    KALog(@"auth: local session for %@", gUser.uid);

    Class auth = objc_getClass("FIRAuth");
    KASwizzle(auth, NSSelectorFromString(@"getUser:error:"), ^BOOL(id self, id __autoreleasing *outUser, NSError **err) {
        id user = KABuildUser(self);
        if (outUser) *outUser = user;
        return user != nil;
    }, NULL);
    KASwizzle(auth, NSSelectorFromString(@"getStoredUserForAccessGroup:error:"), ^id(id self, NSString *group, NSError **err) {
        return KABuildUser(self);
    }, NULL);
    KASwizzle(auth, NSSelectorFromString(@"saveUser:error:"), ^BOOL(id self, id user, NSError **err) {
        return YES;
    }, NULL);
    KASwizzle(auth, NSSelectorFromString(@"scheduleAutoTokenRefreshWithDelay:retry:"), ^(id self, NSTimeInterval d, BOOL retry) {
    }, NULL);
    KASwizzle(auth, NSSelectorFromString(@"signOutByForceWithUserID:error:"), ^BOOL(id self, NSString *uid, NSError **err) {
        KALog(@"auth: ignored forced sign-out");
        return YES;
    }, NULL);

    Class store = objc_getClass("FIRAuthStoredUserManager");
    KASwizzle(store, NSSelectorFromString(@"setStoredUser:forAccessGroup:shareAuthStateAcrossDevices:projectIdentifier:error:"),
              ^BOOL(id self, id u, id g, BOOL share, id p, NSError **err) {
                  return YES;
              }, NULL);
    KASwizzle(store, NSSelectorFromString(@"removeStoredUserForAccessGroup:shareAuthStateAcrossDevices:projectIdentifier:error:"),
              ^BOOL(id self, id g, BOOL share, id p, NSError **err) {
                  return YES;
              }, NULL);

    KASwizzle(objc_getClass("FIRSecureTokenService"), NSSelectorFromString(@"fetchAccessTokenForcingRefresh:callback:"),
              ^(id self, BOOL force, void (^cb)(NSString *, NSError *, BOOL)) {
                  if (cb) cb([self valueForKey:@"rawAccessToken"], nil, NO);
              }, NULL);

    Class user = objc_getClass("FIRUser");
    KASwizzle(user, NSSelectorFromString(@"reloadWithCompletion:"), ^(id self, void (^done)(NSError *)) {
        if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
    }, NULL);
    KASwizzle(user, NSSelectorFromString(@"signOutIfTokenIsInvalidWithError:"), ^(id self, NSError *e) {
    }, NULL);
}
