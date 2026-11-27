#import "ka.h"

static NSDictionary *gOverrides;
static char kLDSuite;

static NSData *KAPatchFlags(NSData *data) {
    NSMutableDictionary *root = [NSJSONSerialization JSONObjectWithData:data options:NSJSONReadingMutableContainers error:nil];
    NSMutableDictionary *flags = [root isKindOfClass:[NSDictionary class]] ? root[@"flags"] : nil;
    if (![flags isKindOfClass:[NSMutableDictionary class]]) return data;
    [gOverrides enumerateKeysAndObjectsUsingBlock:^(NSString *key, id value, BOOL *stop) {
        NSMutableDictionary *item = [flags[key] isKindOfClass:[NSDictionary class]] ? flags[key][@"item"] : nil;
        if (![item isKindOfClass:[NSMutableDictionary class]]) {
            item = [@{@"key" : key, @"version" : @1, @"flagVersion" : @1} mutableCopy];
            flags[key] = [@{@"item" : item} mutableCopy];
        }
        item[@"value"] = value;
        [item removeObjectForKey:@"variation"];
    }];
    return [NSJSONSerialization dataWithJSONObject:root options:0 error:nil] ?: data;
}

// LaunchDarkly keeps its last evaluated flag set per context in a dedicated
// defaults suite and serves it whenever the service is unreachable, which is
// always the case here. Rewriting that cache on read pins the overrides even if
// a value such as a forced sign-out had been synced before the service was cut.
void KAInstallFlags(void) {
    NSMutableDictionary *o = [NSMutableDictionary dictionary];
    NSDictionary *pins = KAUpdateNativeUISelected() ? KADefaultConfigValue(@"updates.nativeUI.featureFlags") : nil;
    if ([pins isKindOfClass:[NSDictionary class]]) [o addEntriesFromDictionary:pins];
    NSDictionary *configured = KAConfigValue(@"featureFlags.overrides");
    if ([configured isKindOfClass:[NSDictionary class]]) [o addEntriesFromDictionary:configured];
    if (o.count == 0) return;
    gOverrides = o;

    static IMP origInit, origData;
    Class ud = [NSUserDefaults class];
    KASwizzle(ud, @selector(initWithSuiteName:), ^id(id self, NSString *suite) {
        id inst = ((id(*)(id, SEL, id))origInit)(self, @selector(initWithSuiteName:), suite);
        if (inst && [suite hasPrefix:@"com.launchdarkly.client"]) objc_setAssociatedObject(inst, &kLDSuite, @YES, OBJC_ASSOCIATION_RETAIN);
        return inst;
    }, &origInit);
    KASwizzle(ud, @selector(dataForKey:), ^NSData *(id self, NSString *key) {
        NSData *d = ((id(*)(id, SEL, id))origData)(self, @selector(dataForKey:), key);
        if (![key hasPrefix:@"flags-"] || !objc_getAssociatedObject(self, &kLDSuite)) return d;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            KALog(@"launchDarkly: pinning %lu cached flag(s)%@", (unsigned long)gOverrides.count, d ? @"" : @" (no prior cache)");
        });
        if (!d) d = [@"{\"flags\":{}}" dataUsingEncoding:NSUTF8StringEncoding];
        return KAPatchFlags(d);
    }, &origData);
}
