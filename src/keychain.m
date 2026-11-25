#import "ka.h"
#import <Security/Security.h>

#pragma clang diagnostic ignored "-Wdeprecated-declarations"

static NSString *const kService = @"Arc Safe Storage";
static NSString *const kAccount = @"Arc";
NSString *const KAMockKeychainSwitch = @"--use-mock-keychain";

BOOL KAMockKeychainEnabled(void) {
    return [KAConfigValue(@"keychain.mode") isEqual:@"mock"];
}

static OSStatus KAReadKey(BOOL interactive) {
    SecKeychainSetUserInteractionAllowed(interactive);
    NSDictionary *q = @{(id)kSecClass: (id)kSecClassGenericPassword,
                        (id)kSecAttrService: kService,
                        (id)kSecAttrAccount: kAccount,
                        (id)kSecMatchLimit: (id)kSecMatchLimitOne,
                        (id)kSecReturnData: @YES};
    CFTypeRef data = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &data);
    SecKeychainSetUserInteractionAllowed(true);
    if (data) {
        NSMutableData *m = [(__bridge NSData *)data mutableCopy];
        memset(m.mutableBytes, 0, m.length);
        CFRelease(data);
    }
    return st;
}

static BOOL KAProfileHasProtectedPrefs(void) {
    NSString *userData = [KAArcSupportDir() stringByAppendingPathComponent:@"User Data"];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in [fm contentsOfDirectoryAtPath:userData error:nil]) {
        NSString *p = [[userData stringByAppendingPathComponent:dir] stringByAppendingPathComponent:@"Secure Preferences"];
        if ([fm fileExistsAtPath:p]) return YES;
    }
    return NO;
}

static void KARefuse(NSString *message) {
    KALog(@"refusing to start: %@", message);
    CFUserNotificationDisplayAlert(0, kCFUserNotificationStopAlertLevel, NULL, NULL, NULL,
                                   CFSTR("Arc Keep-Alive cannot start"), (__bridge CFStringRef)message,
                                   CFSTR("Quit"), NULL, NULL, NULL);
    exit(1);
}

// Chromium derives its OSCrypt key from this item and also uses it to sign
// tracked preferences. Running on any other key (the mock keychain, or a fresh
// item Chromium would create if it is missing) makes every protected
// preference look tampered with, and Chromium resets them: extensions are
// uninstalled and search engine and startup settings are lost.
void KACheckKeychain(void) {
    if (KAMockKeychainEnabled()) {
        KALog(@"keychain.mode is \"mock\": Chromium uses its fixed test key");
        return;
    }
    OSStatus st = KAReadKey(NO);
    if (st == errSecSuccess) {
        KALog(@"\"%@\" readable", kService);
        return;
    }
    if (st == errSecItemNotFound) {
        if (!KAProfileHasProtectedPrefs()) {
            KALog(@"no \"%@\" item and no existing profile; Chromium will create the key", kService);
            return;
        }
        KARefuse(@"The \"Arc Safe Storage\" key is missing from the login keychain, but an existing Arc profile "
                 @"needs it. Starting without it would reset Arc's protected settings and remove your extensions.\n\n"
                 @"Restore the login keychain, or see the keep-alive README for keychain.mode.");
    }
    KALog(@"\"%@\" not readable without a prompt (%d); asking", kService, (int)st);
    st = KAReadKey(YES);
    if (st == errSecSuccess) return;
    KARefuse([NSString stringWithFormat:
        @"Arc Keep-Alive could not read \"Arc Safe Storage\" from the login keychain (error %d). Without that key "
        @"Arc would reset its protected settings, remove your extensions and lose saved cookies and passwords.\n\n"
        @"Re-run the Arc Alive installer, or open Arc again and choose \"Always Allow\" when macOS asks.", (int)st]);
}
