#import "ka.h"

static NSString *const kBlockedBase = @"https://blocked.keepalive.invalid";
static NSMutableSet *gLogged;

static void KALogOnce(NSString *key, NSString *line) {
    @synchronized(gLogged) {
        if ([gLogged containsObject:key]) return;
        [gLogged addObject:key];
    }
    KALog(@"%@", line);
}

NSString *KAHostResolverRules(void) {
    id enabled = KAConfigValue(@"hostResolverRules");
    if ([enabled isKindOfClass:[NSNumber class]] && ![enabled boolValue]) return nil;
    NSMutableOrderedSet *patterns = [NSMutableOrderedSet orderedSetWithObject:@"*.keepalive.invalid"];
    NSDictionary *services = KAConfigValue(@"services");
    for (NSString *name in [services.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSDictionary *svc = services[name];
        if (![svc isKindOfClass:[NSDictionary class]] || KAEffectiveRedirect(name)) continue;
        NSArray *hosts = [svc[@"engineHosts"] isKindOfClass:[NSArray class]] ? svc[@"engineHosts"] : svc[@"hosts"];
        if (![hosts isKindOfClass:[NSArray class]]) continue;
        for (NSString *h in hosts) {
            if (![h isKindOfClass:[NSString class]] || !h.length) continue;
            [patterns addObject:h.lowercaseString];
            if ([h hasPrefix:@"*."]) [patterns addObject:[h substringFromIndex:2].lowercaseString];
        }
    }
    NSMutableArray *rules = [NSMutableArray array];
    for (NSString *p in patterns) [rules addObject:[NSString stringWithFormat:@"MAP %@ ~NOTFOUND", p]];
    return [rules componentsJoinedByString:@", "];
}

static void KATraceDelegateClass(Class cls) {
    static NSMutableSet *done;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ done = [NSMutableSet set]; });
    @synchronized(done) {
        if (!cls || [done containsObject:cls]) return;
        [done addObject:cls];
    }
    NSString *name = NSStringFromClass(cls);
    SEL failSel = NSSelectorFromString(@"didFail:withError:");
    SEL headSel = NSSelectorFromString(@"didReceiveHeaders:withFinalURL:withCode:withHeaders:");
    IMP *failOrig = calloc(1, sizeof(IMP)), *headOrig = calloc(1, sizeof(IMP));
    KASwizzle(cls, failSel, ^(id self, NSString *rid, int code) {
        KALog(@"engine loader: %@ didFail %@ error %d", name, rid, code);
        ((void (*)(id, SEL, NSString *, int))*failOrig)(self, failSel, rid, code);
    }, failOrig);
    KASwizzle(cls, headSel, ^(id self, NSString *rid, NSString *finalURL, int code, NSDictionary *headers) {
        KALog(@"engine loader: %@ didReceiveHeaders %@ %@ %d", name, rid, [NSURL URLWithString:finalURL].host, code);
        ((void (*)(id, SEL, NSString *, NSString *, int, NSDictionary *))*headOrig)(self, headSel, rid, finalURL, code, headers);
    }, headOrig);
}

static void KAFilterLoad(id config, id delegate) {
    if (getenv("ARC_KEEPALIVE_TRACE_HOSTS")) KATraceDelegateClass(object_getClass(delegate));
    if (![config respondsToSelector:@selector(url)] || ![config respondsToSelector:@selector(setUrl:)]) return;
    NSURL *url = ((NSURL * (*)(id, SEL)) objc_msgSend)(config, @selector(url));
    NSString *svc = [url isKindOfClass:[NSURL class]] ? KAServiceForURL(url) : nil;
    if (!svc) {
        if (getenv("ARC_KEEPALIVE_TRACE_HOSTS") && url.host) KALogOnce([@"engine host " stringByAppendingString:url.host], [@"engine url host: " stringByAppendingString:url.host]);
        return;
    }
    NSURL *redirect = KAEffectiveRedirect(svc);
    NSURL *target = KARewrite(url, redirect ?: [NSURL URLWithString:kBlockedBase]);
    KALogOnce([NSString stringWithFormat:@"engine %@ %@", svc, url.host],
              [NSString stringWithFormat:@"%@ (engine loader): %@ -> %@", svc, url.host, redirect ? target.absoluteString : @"blocked"]);
    // Not restored after the call: the engine may read the configuration later.
    ((void (*)(id, SEL, NSURL *))objc_msgSend)(config, @selector(setUrl:), target);
}

static void KAHookLoader(const char *className, IMP *orig) {
    Class cls = objc_getClass(className);
    if (!cls) {
        KALog(@"engine loader: %s not found", className);
        return;
    }
    SEL sel = NSSelectorFromString(@"loadUrl:withDelegate:");
    KASwizzle(cls, sel, ^id(id self, id config, id delegate) {
        KAFilterLoad(config, delegate);
        return ((id(*)(id, SEL, id, id)) * orig)(self, sel, config, delegate);
    }, orig);
}

void KAInstallEngineLoader(void) {
    gLogged = [NSMutableSet set];
    static IMP origApp, origContext;
    KAHookLoader("ArcBrowserApplication", &origApp);
    KAHookLoader("ArcBrowserContext", &origContext);
}
