#import "ka.h"

static NSDictionary *gConfig;

#include "config_default.h"
#include "config_history.h"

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

static NSArray *KAShippedDefaultConfigs(void) {
    NSData *d = [NSData dataWithBytesNoCopy:config_history_json length:config_history_json_len freeWhenDone:NO];
    id history = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    NSMutableArray *configs = [NSMutableArray arrayWithObject:KADefaultConfig()];
    if ([history isKindOfClass:[NSArray class]]) {
        for (id entry in history) {
            if ([entry isKindOfClass:[NSDictionary class]]) [configs addObject:entry];
        }
    }
    return configs;
}

static NSUInteger KAMatchingLeaves(id user, id base) {
    if ([user isKindOfClass:[NSDictionary class]] && [base isKindOfClass:[NSDictionary class]]) {
        NSUInteger count = 0;
        for (id key in (NSDictionary *)user) count += KAMatchingLeaves(user[key], base[key]);
        return count;
    }
    return base && [user isEqual:base] ? 1 : 0;
}

static id KAWithoutDefaults(id user, id base) {
    if ([user isKindOfClass:[NSDictionary class]] && [base isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *kept = [NSMutableDictionary dictionary];
        for (id key in (NSDictionary *)user) {
            id value = KAWithoutDefaults(user[key], base[key]);
            if (value) kept[key] = value;
        }
        return kept.count ? kept : nil;
    }
    return base && [user isEqual:base] ? nil : user;
}

// Installers before format 2 wrote a full copy of config.default.json, which
// froze every default at install time. Such a copy is a version 1 file that
// has every top-level key of one shipped default; sparse files are version 2.
static NSDictionary *KASnapshotBase(NSDictionary *user) {
    id version = user[@"version"];
    if ([version isKindOfClass:[NSNumber class]] && [version integerValue] >= 2) return nil;
    NSDictionary *best = nil;
    NSUInteger bestMatches = 0;
    for (NSDictionary *shipped in KAShippedDefaultConfigs()) {
        BOOL complete = YES;
        for (id key in shipped) complete = complete && user[key] != nil;
        if (!complete) continue;
        NSUInteger matches = KAMatchingLeaves(user, shipped);
        if (matches > bestMatches) {
            best = shipped;
            bestMatches = matches;
        }
    }
    return best;
}

static NSDictionary *KAMigrateSnapshot(NSString *path, NSData *original, NSDictionary *user, NSDictionary *base) {
    NSMutableDictionary *sparse = [(KAWithoutDefaults(user, base) ?: @{}) mutableCopy];
    sparse[@"version"] = @2;
    NSUInteger kept = sparse.count - 1;
    NSDictionary *attributes = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    if (![attributes.fileType isEqualToString:NSFileTypeRegular]) {
        KALog(@"config %@ is a copy of the defaults; using it without the copied defaults (not rewritten: not a regular file)", path);
        return sparse;
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:sparse
                                                   options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes
                                                     error:nil];
    NSString *backup = [path stringByAppendingString:@".before-sparse"];
    if (![[NSFileManager defaultManager] fileExistsAtPath:backup]) [original writeToFile:backup options:NSDataWritingWithoutOverwriting error:nil];
    NSMutableData *contents = [json mutableCopy];
    [contents appendBytes:"\n" length:1];
    NSError *error = nil;
    if (json && [contents writeToFile:path options:NSDataWritingAtomic error:&error]) {
        [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions : attributes[NSFilePosixPermissions] ?: @0644} ofItemAtPath:path error:nil];
        KALog(@"config %@ was a copy of the defaults; rewritten with only the %lu changed top-level setting(s), original kept as %@", path,
              (unsigned long)kept, backup.lastPathComponent);
    } else {
        KALog(@"config %@ is a copy of the defaults; could not rewrite it (%@), using it without the copied defaults", path, error.localizedDescription);
    }
    return sparse;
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
                NSDictionary *base = KASnapshotBase(user);
                if (base) user = KAMigrateSnapshot(path, data, user, base);
                cfg = KAMerge(cfg, user);
            } else {
                KALog(@"config %@ unreadable (%@); using built-in defaults", path, err.localizedDescription);
            }
        }
        gConfig = cfg;
    });
    return gConfig;
}

// Keys the runtime owns (the native-UI allowlist, flag pins) are read from
// the built-in defaults only, so a runtime update can change or empty them
// whatever config.json says.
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
        KAInstallDefaults();
        KAInstallUpdates();
        KAInstallBundleHygiene();
        KAInstallImportCleanup();
        KAInstallVersionLine();
        KALog(@"installed (config: %@)", KAConfigPath());
    }
}
