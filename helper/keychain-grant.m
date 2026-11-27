// Lets an app read an existing generic password item in the login keychain
// without a runtime prompt: adds the app (its designated requirement) to the
// item's decrypt ACL and its partition IDs to the item's partition list.
// Existing entries (the original app's) are kept. Needs the login keychain
// password, unless the item already grants everything.
//   keychain-grant <service> <account> <app path>
//   keychain-grant --signing-key <certificate SHA-1>
// The second form puts Apple tools (codesign) on the partition list of the
// identity's private key. Exit status: 0 granted, 3 no such item, 4 wrong
// password three times, 1 other error.
// Password: read from the terminal, or from stdin when stdin is not a tty.
// KEEPALIVE_PASSWORD_PROMPT replaces the prompt text.
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#include <readpassphrase.h>
#include <unistd.h>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

extern OSStatus SecKeychainItemSetAccessWithPassword(SecKeychainItemRef, SecAccessRef, UInt32, const void *);
extern OSStatus SecTrustedApplicationCopyRequirement(SecTrustedApplicationRef, SecRequirementRef *);

static NSString *const kPartitionAuth = @"ACLAuthorizationPartitionID";
static BOOL changed;

static NSString *RequirementString(SecTrustedApplicationRef app) {
    SecRequirementRef req = NULL;
    CFStringRef str = NULL;
    if (SecTrustedApplicationCopyRequirement(app, &req) || !req) return nil;
    SecRequirementCopyString(req, kSecCSDefaultFlags, &str);
    CFRelease(req);
    return CFBridgingRelease(str);
}

// securityd's partition ID: teamid: for Apple-issued developer certificates,
// otherwise the cdhash, which changes whenever a signed file changes.
static NSString *PartitionID(NSURL *app, NSString *arch) {
    SecStaticCodeRef code = NULL;
    NSDictionary *attrs = @{(id)kSecCodeAttributeArchitecture: arch};
    if (SecStaticCodeCreateWithPathAndAttributes((__bridge CFURLRef)app, kSecCSDefaultFlags,
                                                 (__bridge CFDictionaryRef)attrs, &code)) return nil;
    CFDictionaryRef cfinfo = NULL;
    OSStatus st = SecCodeCopySigningInformation(code, kSecCSSigningInformation, &cfinfo);
    CFRelease(code);
    if (st) return nil;
    NSDictionary *info = CFBridgingRelease(cfinfo);
    NSString *team = info[(id)kSecCodeInfoTeamIdentifier];
    if (team.length) return [@"teamid:" stringByAppendingString:team];
    NSData *unique = info[(id)kSecCodeInfoUnique];
    NSMutableString *hex = [NSMutableString string];
    const uint8_t *b = unique.bytes;
    for (NSUInteger i = 0; i < unique.length; i++) [hex appendFormat:@"%02x", b[i]];
    return hex.length ? [@"cdhash:" stringByAppendingString:hex] : nil;
}

static NSData *FromHex(NSString *s) {
    NSMutableData *d = [NSMutableData data];
    for (NSUInteger i = 0; i + 1 < s.length; i += 2) {
        unsigned v = 0;
        [[NSScanner scannerWithString:[s substringWithRange:NSMakeRange(i, 2)]] scanHexInt:&v];
        uint8_t b = v;
        [d appendBytes:&b length:1];
    }
    return d;
}

static NSString *ToHex(NSData *d) {
    NSMutableString *s = [NSMutableString string];
    const uint8_t *b = d.bytes;
    for (NSUInteger i = 0; i < d.length; i++) [s appendFormat:@"%02x", b[i]];
    return s;
}

static BOOL AddPartitions(SecACLRef acl, NSArray<NSString *> *ids) {
    CFArrayRef apps = NULL;
    CFStringRef desc = NULL;
    SecKeychainPromptSelector prompt = 0;
    if (SecACLCopyContents(acl, &apps, &desc, &prompt)) return NO;
    NSMutableArray *parts = [NSMutableArray array];
    if (desc && CFStringGetLength(desc)) {
        // An unreadable list must not be replaced by one holding only the new
        // IDs: that would revoke every existing app's access.
        id plist = [NSPropertyListSerialization propertyListWithData:FromHex((__bridge NSString *)desc)
                                                             options:0 format:NULL error:nil];
        id existing = [plist isKindOfClass:[NSDictionary class]] ? plist[@"Partitions"] : nil;
        if (![existing isKindOfClass:[NSArray class]]) {
            fprintf(stderr, "unrecognized partition list; leaving it unchanged\n");
            if (apps) CFRelease(apps);
            CFRelease(desc);
            return NO;
        }
        [parts addObjectsFromArray:existing];
    }
    for (NSString *p in ids) if (![parts containsObject:p]) { [parts addObject:p]; changed = YES; }
    NSData *xml = [NSPropertyListSerialization dataWithPropertyList:@{@"Partitions": parts}
                                                             format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
    OSStatus st = SecACLSetContents(acl, apps, (__bridge CFStringRef)ToHex(xml), prompt);
    if (apps) CFRelease(apps);
    if (desc) CFRelease(desc);
    printf("partition list: %s\n", [[parts componentsJoinedByString:@", "] UTF8String]);
    return st == errSecSuccess;
}

static BOOL AddTrustedApp(SecACLRef acl, SecTrustedApplicationRef app) {
    CFArrayRef apps = NULL;
    CFStringRef desc = NULL;
    SecKeychainPromptSelector prompt = 0;
    if (SecACLCopyContents(acl, &apps, &desc, &prompt)) return NO;
    if (!apps) return YES;
    NSString *want = RequirementString(app);
    NSMutableArray *list = [NSMutableArray array];
    BOOL present = NO;
    for (id a in (__bridge NSArray *)apps) {
        NSString *have = RequirementString((__bridge SecTrustedApplicationRef)a);
        if (want && [have isEqualToString:want]) present = YES;
        [list addObject:a];
    }
    if (present) {
        CFRelease(apps);
        if (desc) CFRelease(desc);
        return YES;
    }
    [list addObject:(__bridge id)app];
    changed = YES;
    OSStatus st = SecACLSetContents(acl, (__bridge CFArrayRef)list, desc, prompt);
    CFRelease(apps);
    if (desc) CFRelease(desc);
    return st == errSecSuccess;
}

static int Save(SecKeychainItemRef item, SecAccessRef access, const char *purpose) {
    char buf[1024];
    char prompt[512];
    const char *custom = getenv("KEEPALIVE_PASSWORD_PROMPT");
    if (custom && *custom)
        snprintf(prompt, sizeof(prompt), "%s", custom);
    else
        snprintf(prompt, sizeof(prompt), "Login keychain password (%s): ", purpose);
    int flags = isatty(STDIN_FILENO) ? RPP_REQUIRE_TTY : RPP_STDIN;
    OSStatus st = errSecAuthFailed;
    for (int attempt = 0; attempt < 3 && st == errSecAuthFailed; attempt++) {
        if (attempt) snprintf(prompt, sizeof(prompt), "Wrong password, try again: ");
        if (!readpassphrase(prompt, buf, sizeof(buf), flags)) {
            fprintf(stderr, "no password entered\n");
            return 1;
        }
        st = SecKeychainItemSetAccessWithPassword(item, access, (UInt32)strlen(buf), buf);
        memset(buf, 0, sizeof(buf));
    }
    if (st) {
        fprintf(stderr, "updating the item's access failed: %d%s\n", (int)st,
                st == errSecAuthFailed ? " (wrong password?)" : "");
        return st == errSecAuthFailed ? 4 : 1;
    }
    return 0;
}

static int GrantSigningKey(NSString *sha1) {
    NSDictionary *q = @{(id)kSecClass: (id)kSecClassIdentity,
                        (id)kSecMatchLimit: (id)kSecMatchLimitAll,
                        (id)kSecReturnRef: @YES};
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &result)) return 3;
    NSArray *identities = CFBridgingRelease(result);
    for (id identity in identities) {
        SecCertificateRef cert = NULL;
        if (SecIdentityCopyCertificate((__bridge SecIdentityRef)identity, &cert)) continue;
        NSData *der = CFBridgingRelease(SecCertificateCopyData(cert));
        CFRelease(cert);
        uint8_t digest[CC_SHA1_DIGEST_LENGTH];
        CC_SHA1(der.bytes, (CC_LONG)der.length, digest);
        if ([ToHex([NSData dataWithBytes:digest length:sizeof(digest)]) caseInsensitiveCompare:sha1] != NSOrderedSame)
            continue;
        SecKeyRef key = NULL;
        if (SecIdentityCopyPrivateKey((__bridge SecIdentityRef)identity, &key)) return 1;
        SecAccessRef access = NULL;
        if (SecKeychainItemCopyAccess((SecKeychainItemRef)key, &access)) return 1;
        NSArray *acls = CFBridgingRelease(SecAccessCopyMatchingACLList(access, (__bridge CFTypeRef)kPartitionAuth));
        for (id acl in acls)
            if (!AddPartitions((__bridge SecACLRef)acl, @[@"apple-tool:", @"apple:"])) return 1;
        int rc = changed ? Save((SecKeychainItemRef)key, access, "to let codesign use the new signing key") : 0;
        CFRelease(access);
        CFRelease(key);
        return rc;
    }
    fprintf(stderr, "no identity with certificate SHA-1 %s\n", sha1.UTF8String);
    return 3;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 3 && !strcmp(argv[1], "--signing-key")) return GrantSigningKey(@(argv[2]));
        if (argc != 4) {
            fprintf(stderr, "usage: keychain-grant <service> <account> <app path>\n"
                            "       keychain-grant --signing-key <certificate SHA-1>\n");
            return 1;
        }
        NSString *path = [[NSURL fileURLWithPath:@(argv[3])].URLByStandardizingPath path];
        NSURL *appURL = [NSURL fileURLWithPath:path];

        NSMutableDictionary *q = [@{(id)kSecClass: (id)kSecClassGenericPassword,
                                    (id)kSecAttrService: @(argv[1]),
                                    (id)kSecAttrAccount: @(argv[2]),
                                    (id)kSecMatchLimit: (id)kSecMatchLimitOne,
                                    (id)kSecReturnRef: @YES} mutableCopy];
        SecKeychainRef testKeychain = NULL;
        const char *keychainPath = getenv("KEEPALIVE_KEYCHAIN");
        if (keychainPath && *keychainPath) {
            if (SecKeychainOpen(keychainPath, &testKeychain)) {
                fprintf(stderr, "cannot open keychain %s\n", keychainPath);
                return 1;
            }
            q[(id)kSecMatchSearchList] = @[(__bridge id)testKeychain];
        }
        CFTypeRef ref = NULL;
        OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &ref);
        if (st == errSecItemNotFound) {
            fprintf(stderr, "no \"%s\" item in the login keychain\n", argv[1]);
            return 3;
        }
        if (st) {
            fprintf(stderr, "keychain lookup failed: %d\n", (int)st);
            return 1;
        }
        SecKeychainItemRef item = (SecKeychainItemRef)ref;

        NSMutableArray *ids = [NSMutableArray array];
        for (NSString *arch in @[@"arm64", @"x86_64"]) {
            NSString *p = PartitionID(appURL, arch);
            if (p && ![ids containsObject:p]) [ids addObject:p];
        }
        if (!ids.count) {
            fprintf(stderr, "cannot read the code signature of %s\n", path.UTF8String);
            return 1;
        }
        SecTrustedApplicationRef trusted = NULL;
        if (SecTrustedApplicationCreateFromPath(path.fileSystemRepresentation, &trusted)) {
            fprintf(stderr, "cannot create a trusted application for %s\n", path.UTF8String);
            return 1;
        }

        SecAccessRef access = NULL;
        if ((st = SecKeychainItemCopyAccess(item, &access))) {
            fprintf(stderr, "cannot read the item's access list: %d\n", (int)st);
            return 1;
        }
        NSArray *acls = CFBridgingRelease(SecAccessCopyMatchingACLList(access, kSecACLAuthorizationDecrypt));
        for (id acl in acls) {
            if (!AddTrustedApp((__bridge SecACLRef)acl, trusted)) {
                fprintf(stderr, "cannot update the decrypt ACL\n");
                return 1;
            }
        }
        NSArray *partitionACLs = CFBridgingRelease(SecAccessCopyMatchingACLList(access, (__bridge CFTypeRef)kPartitionAuth));
        for (id acl in partitionACLs) {
            if (!AddPartitions((__bridge SecACLRef)acl, ids)) {
                fprintf(stderr, "cannot update the partition list\n");
                return 1;
            }
        }
        printf("requirement: %s\n", RequirementString(trusted).UTF8String);
        if (!changed) {
            printf("\"%s\" already grants %s access\n", argv[1], path.UTF8String);
            return 0;
        }
        char purpose[128];
        snprintf(purpose, sizeof(purpose), "to let the keep-alive copy read \"%s\"", argv[1]);
        int rc = Save(item, access, purpose);
        if (rc) return rc;
        printf("granted %s access to \"%s\"\n", path.UTF8String, argv[1]);
    }
    return 0;
}
