#import "ka.h"

static NSDictionary *gConfig;

#include "config_default.h"

static NSDictionary *KADefaultConfig(void) {
    NSData *d = [NSData dataWithBytesNoCopy:config_default_json length:config_default_json_len freeWhenDone:NO];
    return [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] ?: @{};
}

static id KAMerge(id base, id over) {
    if (![base isKindOfClass:[NSDictionary class]] || ![over isKindOfClass:[NSDictionary class]]) return over;
    NSMutableDictionary *m = [base mutableCopy];
    [(NSDictionary *)over enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
        m[k] = m[k] ? KAMerge(m[k], v) : v;
    }];
    return m;
}

NSString *KAArcSupportDir(void) {
    NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [base stringByAppendingPathComponent:@"Arc"];
}

static NSString *KAConfigPath(void) {
    const char *env = getenv("ARC_KEEPALIVE_CONFIG");
    if (env && *env) return @(env);
    NSString *base = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    NSString *current = [base stringByAppendingPathComponent:@"Arc Alive/config.json"];
    NSString *legacyDir = [base stringByAppendingPathComponent:@"Arc Keep-Alive"];
    NSString *legacy = [legacyDir stringByAppendingPathComponent:@"config.json"];
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL legacyIsDir = NO;
    if ([fm fileExistsAtPath:current]) return current;
    if ([fm fileExistsAtPath:legacyDir isDirectory:&legacyIsDir] && legacyIsDir) return legacy;
    return current;
}

NSString *KAConfigDir(void) {
    return KAConfigPath().stringByDeletingLastPathComponent;
}

NSDictionary *KAConfig(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSDictionary *cfg = KADefaultConfig();
        NSString *path = KAConfigPath();
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data) {
            NSError *err = nil;
            id user = [NSJSONSerialization JSONObjectWithData:data options:0 error:&err];
            if ([user isKindOfClass:[NSDictionary class]]) {
                cfg = KAMerge(cfg, user);
            } else {
                KALog(@"config %@ unreadable (%@); using built-in defaults", path, err.localizedDescription);
            }
        }
        gConfig = cfg;
    });
    return gConfig;
}

// Keys the runtime owns (the native-UI allowlist, flag pins, link rewrites)
// are read from the built-in defaults: installers copy the whole default
// config into config.json, which would otherwise freeze them.
id KADefaultConfigValue(NSString *keyPath) {
    static NSDictionary *defaults;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        defaults = KADefaultConfig();
    });
    id v = [defaults valueForKeyPath:keyPath];
    return v == [NSNull null] ? nil : v;
}

id KAConfigValue(NSString *keyPath) {
    id v = [KAConfig() valueForKeyPath:keyPath];
    return v == [NSNull null] ? nil : v;
}

NSURL *KAServiceRedirect(NSString *service) {
    id r = KAConfigValue([NSString stringWithFormat:@"services.%@.redirect", service]);
    return [r isKindOfClass:[NSString class]] && [r length] ? [NSURL URLWithString:r] : nil;
}

void KALog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[keepalive] %@", s);
}

BOOL KASwizzle(Class cls, SEL sel, id block, IMP *orig) {
    if (!cls) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) {
        KALog(@"missing -[%s %s]", class_getName(cls), sel_getName(sel));
        return NO;
    }
    IMP imp = imp_implementationWithBlock(block);
    if (class_addMethod(cls, sel, imp, method_getTypeEncoding(m))) {
        if (orig) *orig = method_getImplementation(m);
    } else {
        IMP prev = method_setImplementation(m, imp);
        if (orig) *orig = prev;
    }
    return YES;
}

BOOL KASwizzleClass(Class cls, SEL sel, id block, IMP *orig) {
    return cls ? KASwizzle(object_getClass(cls), sel, block, orig) : NO;
}

__attribute__((constructor)) static void KAInit(void) {
    @autoreleasepool {
        if (![[NSBundle mainBundle].bundleIdentifier isEqualToString:@"company.thebrowser.Browser"]) return;
        KAUpdateDecideUIMode();
        KAInstallUpdateGate();
        KAInstallArgs();
        KAConfig();
        KAInstallNet();
        KAInstallEngineLoader();
        KAInstallCloudKit();
        KAInstallAuth();
        KAInstallAccountControls();
        KAInstallFirestore();
        KAInstallFlags();
        KAInstallUpdates();
        KAInstallBundleHygiene();
        KALog(@"installed (config: %@)", KAConfigPath());
    }
}
