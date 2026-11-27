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

static NSString *KAAuthStatePath(void) {
    NSString *path = KAString(KAConfigValue(@"auth.stateFile")) ?: [KAArcSupportDir() stringByAppendingPathComponent:@"StorableAuthState.json"];
    return path.stringByExpandingTildeInPath;
}

static NSDictionary *KAReadJSON(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return nil;
    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [root isKindOfClass:[NSDictionary class]] ? root : nil;
}

static BOOL KAWriteJSON(NSDictionary *out, NSString *path) {
    NSError *err = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:out options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:&err];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (!data || ![fm createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:&err] ||
        ![data writeToFile:path options:NSDataWritingAtomic error:&err]) {
        KALog(@"auth: could not write %@ (%@)", path, err.localizedDescription);
        return NO;
    }
    return YES;
}

static NSString *KARandomUID(void) {
    NSString *hex = [[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""];
    return [hex substringToIndex:28];
}

static NSString *KAPlaceholderAvatar(void) {
    return @"https://arc-alive.keepalive.invalid/avatar.png";
}

static void KAFillLocalUserDefaults(void) {
    if (!gUser.name) gUser.name = @"Arc User";
    if (!gUser.email) gUser.email = @"arc-user@keepalive.invalid";
    if (!gUser.avatar) gUser.avatar = [NSURL URLWithString:KAPlaceholderAvatar()];
    if (!gUser.created) gUser.created = [NSDate date];
}

static NSString *KALocalUserPath(void) {
    return [[KAConfigDir() stringByAppendingPathComponent:@"local-user.json"] stringByExpandingTildeInPath];
}

static BOOL KAReadLocalUser(BOOL announce) {
    NSString *path = KALocalUserPath();
    NSDictionary *root = KAReadJSON(path);
    NSDictionary *user = [root isKindOfClass:[NSDictionary class]] ? root[@"user"] : nil;
    NSString *uid = [user isKindOfClass:[NSDictionary class]] ? KAString(user[@"id"]) : nil;
    if (!uid) return NO;
    gUser.uid = uid;
    gUser.name = KAString(user[@"name"]);
    gUser.email = KAString(user[@"email"]);
    NSString *avatar = KAString(user[@"avatarUrl"]) ?: KAString(user[@"avatarURL"]);
    gUser.avatar = avatar ? [NSURL URLWithString:avatar] : nil;
    gUser.created = KADate(user[@"createdAt"]);
    KAFillLocalUserDefaults();
    if (announce) KALog(@"auth: using stable local user %@ from %@", uid, path);
    return YES;
}

static BOOL KALocalUserMatches(NSString *path) {
    NSDictionary *root = KAReadJSON(path);
    NSDictionary *user = [root isKindOfClass:[NSDictionary class]] ? root[@"user"] : nil;
    if (![user isKindOfClass:[NSDictionary class]]) return NO;
    if (![KAString(user[@"id"]) isEqualToString:gUser.uid]) return NO;
    if (![KAString(user[@"name"]) isEqualToString:gUser.name]) return NO;
    if (![KAString(user[@"email"]) isEqualToString:gUser.email]) return NO;
    if (![KAString(user[@"avatarUrl"]) isEqualToString:gUser.avatar.absoluteString]) return NO;
    NSDate *created = KADate(user[@"createdAt"]);
    return created && fabs([created timeIntervalSinceDate:gUser.created]) < 0.0005;
}

static BOOL KAPersistLocalUser(void) {
    KAFillLocalUserDefaults();
    NSString *path = KALocalUserPath();
    BOOL existed = [[NSFileManager defaultManager] fileExistsAtPath:path];
    if (existed && KALocalUserMatches(path)) return YES;

    NSDictionary *out = @{
        @"version" : @1,
        @"user" : @{
            @"id" : gUser.uid,
            @"createdAt" : @(gUser.created.timeIntervalSinceReferenceDate),
            @"name" : gUser.name,
            @"email" : gUser.email,
            @"avatarUrl" : gUser.avatar.absoluteString,
        },
    };
    if (!KAWriteJSON(out, path)) return NO;
    if (existed) KALog(@"auth: updated stable local user %@ in %@", gUser.uid, path);
    else KALog(@"auth: created stable local user %@ in %@", gUser.uid, path);
    return YES;
}

static void KALoadOrCreateLocalUser(void) {
    if (KAReadLocalUser(YES)) {
        KAPersistLocalUser();
        return;
    }

    gUser.uid = KARandomUID();
    gUser.name = @"Arc User";
    gUser.email = @"arc-user@keepalive.invalid";
    gUser.avatar = [NSURL URLWithString:KAPlaceholderAvatar()];
    gUser.created = [NSDate date];
    KAPersistLocalUser();
}

static BOOL KAHasStoredSession(NSString *path) {
    NSDictionary *root = KAReadJSON(path);
    NSDictionary *user = [root isKindOfClass:[NSDictionary class]] ? [root valueForKeyPath:@"session.user"] : nil;
    return [user isKindOfClass:[NSDictionary class]] && KAString(user[@"id"]) != nil;
}

static BOOL KABoolValue(id value) {
    return [value respondsToSelector:@selector(boolValue)] && [value boolValue];
}

static BOOL KACompleteExistingSession(NSString *path) {
    NSDictionary *root = KAReadJSON(path);
    NSDictionary *session = [root isKindOfClass:[NSDictionary class]] ? root[@"session"] : nil;
    if (![session isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *user = [session[@"user"] isKindOfClass:[NSDictionary class]] ? session[@"user"] : nil;
    NSString *uid = [user isKindOfClass:[NSDictionary class]] ? KAString(user[@"id"]) : nil;
    if (!uid) return NO;

    BOOL haveLocal = KAReadLocalUser(NO);
    BOOL sameLocal = haveLocal && [gUser.uid isEqualToString:uid];
    NSString *localName = sameLocal ? gUser.name : nil;
    NSString *localEmail = sameLocal ? gUser.email : nil;
    NSString *localAvatar = sameLocal ? gUser.avatar.absoluteString : nil;
    NSDate *localCreated = sameLocal ? gUser.created : nil;

    NSMutableDictionary *mutableUser = [user mutableCopy];
    BOOL userRepaired = NO;
    if (!KAString(mutableUser[@"name"])) {
        mutableUser[@"name"] = localName ?: @"Arc User";
        userRepaired = YES;
    }
    if (!KAString(mutableUser[@"email"])) {
        mutableUser[@"email"] = localEmail ?: @"arc-user@keepalive.invalid";
        userRepaired = YES;
    }
    NSString *avatar = KAString(mutableUser[@"avatarUrl"]) ?: KAString(mutableUser[@"avatarURL"]);
    if (!KAString(mutableUser[@"avatarUrl"])) {
        mutableUser[@"avatarUrl"] = avatar ?: localAvatar ?: KAPlaceholderAvatar();
        userRepaired = YES;
    }
    if (![mutableUser[@"createdAt"] isKindOfClass:[NSNumber class]]) {
        NSDate *created = KADate(mutableUser[@"createdAt"]) ?: localCreated ?: [NSDate date];
        mutableUser[@"createdAt"] = @(created.timeIntervalSinceReferenceDate);
        userRepaired = YES;
    }

    BOOL flagsChanged = !(KABoolValue(session[@"wasExistingUser"]) && KABoolValue(session[@"finishedOnboarding"]));
    if (!userRepaired && !flagsChanged) return YES;

    NSMutableDictionary *out = [root mutableCopy];
    NSMutableDictionary *mutableSession = [session mutableCopy];
    mutableSession[@"user"] = mutableUser;
    mutableSession[@"wasExistingUser"] = @YES;
    mutableSession[@"finishedOnboarding"] = @YES;
    out[@"version"] = @1;
    out[@"session"] = mutableSession;
    if (!KAWriteJSON(out, path)) return NO;
    if (userRepaired) KALog(@"auth: repaired incomplete session for %@ in %@", uid, path);
    if (flagsChanged) KALog(@"auth: marked existing session as pre-existing and onboarding-complete in %@", path);
    return YES;
}

// A file that is not a JSON object may still hold a uid by hand; it is about
// to be replaced, so a copy stays beside it.
static void KAKeepUnreadableAuthState(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data.length || KAReadJSON(path)) return;
    NSString *aside = [path stringByAppendingString:@".arc-alive-unreadable"];
    [[NSFileManager defaultManager] removeItemAtPath:aside error:nil];
    NSError *err = nil;
    if ([[NSFileManager defaultManager] copyItemAtPath:path toPath:aside error:&err]) KALog(@"auth: kept unreadable %@ as %@", path, aside);
    else KALog(@"auth: could not keep unreadable %@ (%@)", path, err.localizedDescription);
}

static BOOL KALoadStoredUser(void);

static BOOL KAEnsureLocalSession(void) {
    NSString *path = KAAuthStatePath();
    if (KAHasStoredSession(path)) {
        BOOL repaired = KACompleteExistingSession(path);
        // Arc discards a session it cannot decode, so the uid must reach
        // local-user.json even when the repair could not be written.
        if (!KALoadStoredUser()) return NO;
        KAPersistLocalUser();
        return repaired;
    }
    KALog(@"auth: no usable session in %@; local bypass is needed", path);
    KAKeepUnreadableAuthState(path);
    KALoadOrCreateLocalUser();

    NSDictionary *sessionUser = @{
        @"id" : gUser.uid,
        @"createdAt" : @(gUser.created.timeIntervalSinceReferenceDate),
        @"name" : gUser.name,
        @"email" : gUser.email,
        @"avatarUrl" : gUser.avatar.absoluteString,
    };
    NSDictionary *out = @{
        @"version" : @1,
        @"session" : @{
            @"wasExistingUser" : @YES,
            @"finishedOnboarding" : @YES,
            @"user" : sessionUser,
        },
    };
    if (!KAWriteJSON(out, path)) return NO;
    KALog(@"auth: wrote synthetic completed-onboarding session for %@ to %@", gUser.uid, path);
    return YES;
}

static BOOL KALoadStoredUser(void) {
    NSString *path = KAAuthStatePath();
    NSData *data = [NSData dataWithContentsOfFile:path];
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
    KAFillLocalUserDefaults();
    return YES;
}

NSString *KALocalUserID(void) {
    return gHaveUser ? gUser.uid : nil;
}

NSString *KALocalUserName(void) {
    return gHaveUser ? gUser.name : nil;
}

NSString *KALocalUserEmail(void) {
    return gHaveUser ? gUser.email : nil;
}

NSString *KALocalUserAvatarString(void) {
    return gHaveUser ? gUser.avatar.absoluteString : nil;
}

NSDate *KALocalUserCreatedAt(void) {
    return gHaveUser ? gUser.created : nil;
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
    gHaveUser = KAEnsureLocalSession() && KALoadStoredUser();
    if (!gHaveUser) {
        KALog(@"auth: no usable stored or synthesized session; leaving Firebase untouched");
        return;
    }
    KALog(@"auth: local session for %@", gUser.uid);

    Class auth = objc_getClass("FIRAuth");
    KASwizzle(auth, NSSelectorFromString(@"getUser:error:"), ^BOOL(id self, id __autoreleasing *outUser, NSError **err) {
        KALog(@"auth: getUser answered with local uid %@", gUser.uid);
        id user = KABuildUser(self);
        if (outUser) *outUser = user;
        return user != nil;
    }, NULL);
    KASwizzle(auth, NSSelectorFromString(@"getStoredUserForAccessGroup:error:"), ^id(id self, NSString *group, NSError **err) {
        KALog(@"auth: keychain user request answered with local uid %@", gUser.uid);
        return KABuildUser(self);
    }, NULL);
    KASwizzle(auth, NSSelectorFromString(@"saveUser:error:"), ^BOOL(id self, id user, NSError **err) {
        KALog(@"auth: user save suppressed for local uid %@", gUser.uid);
        return YES;
    }, NULL);
    KASwizzle(auth, NSSelectorFromString(@"signOut:"), ^BOOL(id self, NSError **err) {
        KALog(@"auth: sign-out refused for local uid %@", gUser.uid);
        if (err) *err = [NSError errorWithDomain:@"ArcKeepAliveAuth" code:1 userInfo:@{NSLocalizedDescriptionKey : @"Arc Alive local sessions cannot sign out"}];
        return NO;
    }, NULL);
    KASwizzle(auth, NSSelectorFromString(@"scheduleAutoTokenRefreshWithDelay:retry:"), ^(id self, NSTimeInterval d, BOOL retry) {
    }, NULL);
    KASwizzle(auth, NSSelectorFromString(@"signOutByForceWithUserID:error:"), ^BOOL(id self, NSString *uid, NSError **err) {
        KALog(@"auth: ignored forced sign-out for %@", uid);
        return YES;
    }, NULL);

    Class store = objc_getClass("FIRAuthStoredUserManager");
    KASwizzle(store, NSSelectorFromString(@"setStoredUser:forAccessGroup:shareAuthStateAcrossDevices:projectIdentifier:error:"),
              ^BOOL(id self, id u, id g, BOOL share, id p, NSError **err) {
                  KALog(@"auth: stored-user write suppressed");
                  return YES;
              }, NULL);
    KASwizzle(store, NSSelectorFromString(@"removeStoredUserForAccessGroup:shareAuthStateAcrossDevices:projectIdentifier:error:"),
              ^BOOL(id self, id g, BOOL share, id p, NSError **err) {
                  KALog(@"auth: stored-user removal suppressed");
                  return YES;
              }, NULL);

    KASwizzle(objc_getClass("FIRSecureTokenService"), NSSelectorFromString(@"fetchAccessTokenForcingRefresh:callback:"),
              ^(id self, BOOL force, void (^cb)(NSString *, NSError *, BOOL)) {
                  KALog(@"auth: token refresh answered locally (force %d)", (int)force);
                  if (cb) cb([self valueForKey:@"rawAccessToken"], nil, NO);
              }, NULL);

    Class user = objc_getClass("FIRUser");
    KASwizzle(user, NSSelectorFromString(@"reloadWithCompletion:"), ^(id self, void (^done)(NSError *)) {
        KALog(@"auth: user reload answered locally");
        if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(nil); });
    }, NULL);
    KASwizzle(user, NSSelectorFromString(@"signOutIfTokenIsInvalidWithError:"), ^(id self, NSError *e) {
    }, NULL);
}
