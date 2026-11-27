#import "ka.h"
#import <CFNetwork/CFNetwork.h>
#include <netdb.h>

static NSString *const kHandledKey = @"KAKeepAliveHandled";
static NSDictionary<NSString *, NSArray<NSString *> *> *gServiceHosts;
static NSURLSession *gForwardSession;
static NSMapTable *gTasks;
static NSMutableSet *gLoggedHosts;

static BOOL KAHostMatches(NSString *host, NSString *pattern) {
    host = host.lowercaseString;
    pattern = pattern.lowercaseString;
    if ([pattern hasPrefix:@"*."]) {
        NSString *suffix = [pattern substringFromIndex:1];
        return [host hasSuffix:suffix] || [host isEqualToString:[pattern substringFromIndex:2]];
    }
    return [host isEqualToString:pattern];
}

NSString *KAServiceForURL(NSURL *url) {
    NSString *host = url.host;
    if (!host) return nil;
    __block NSString *found = nil;
    __block NSUInteger best = 0;
    [gServiceHosts enumerateKeysAndObjectsUsingBlock:^(NSString *svc, NSArray *patterns, BOOL *stop) {
        for (NSString *p in patterns) {
            NSUInteger score = [p hasPrefix:@"*."] ? p.length : p.length + 1000;
            if (score > best && KAHostMatches(host, p)) {
                found = svc;
                best = score;
            }
        }
    }];
    return found;
}

NSURL *KAEffectiveRedirect(NSString *service) {
    if ([service isEqualToString:@"sparkle"]) return nil;
    if ([service isEqualToString:@"firebaseAuth"] && [KAConfigValue(@"auth.mode") isEqual:@"local"]) return nil;
    return KAServiceRedirect(service);
}

NSURL *KARewrite(NSURL *url, NSURL *target) {
    NSURLComponents *c = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    c.scheme = target.scheme;
    c.host = target.host;
    c.port = target.port;
    NSString *prefix = target.path ?: @"";
    while ([prefix hasSuffix:@"/"]) prefix = [prefix substringToIndex:prefix.length - 1];
    c.percentEncodedPath = [prefix stringByAppendingString:c.percentEncodedPath ?: @""];
    return c.URL;
}

@interface KAURLProtocol : NSURLProtocol
@property(strong) NSURLSessionDataTask *forwardTask;
@end

@interface KAForwarder : NSObject <NSURLSessionDataDelegate>
@end

@implementation KAForwarder
- (KAURLProtocol *)protocolFor:(NSURLSessionTask *)task {
    @synchronized(gTasks) {
        return [gTasks objectForKey:@(task.taskIdentifier)];
    }
}
- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)t didReceiveResponse:(NSURLResponse *)r completionHandler:(void (^)(NSURLSessionResponseDisposition))done {
    KAURLProtocol *p = [self protocolFor:t];
    [p.client URLProtocol:p didReceiveResponse:r cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    done(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)s dataTask:(NSURLSessionDataTask *)t didReceiveData:(NSData *)d {
    KAURLProtocol *p = [self protocolFor:t];
    [p.client URLProtocol:p didLoadData:d];
}
- (void)URLSession:(NSURLSession *)s task:(NSURLSessionTask *)t didCompleteWithError:(NSError *)e {
    KAURLProtocol *p = [self protocolFor:t];
    @synchronized(gTasks) {
        [gTasks removeObjectForKey:@(t.taskIdentifier)];
    }
    if (e) [p.client URLProtocol:p didFailWithError:e];
    else [p.client URLProtocolDidFinishLoading:p];
}
@end

@implementation KAURLProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if ([NSURLProtocol propertyForKey:kHandledKey inRequest:request]) return NO;
    if (getenv("ARC_KEEPALIVE_TRACE_HOSTS")) {
        @synchronized(gLoggedHosts) {
            if (request.URL.host && ![gLoggedHosts containsObject:request.URL.host]) {
                [gLoggedHosts addObject:request.URL.host];
                KALog(@"url host: %@", request.URL.host);
            }
        }
    }
    return KAServiceForURL(request.URL) != nil;
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}
- (void)startLoading {
    NSURL *url = self.request.URL;
    NSString *svc = KAServiceForURL(url);
    NSURL *target = KAEffectiveRedirect(svc);
    @synchronized(gLoggedHosts) {
        NSString *key = [NSString stringWithFormat:@"%@ %@", svc, url.host];
        if (![gLoggedHosts containsObject:key]) {
            [gLoggedHosts addObject:key];
            KALog(@"%@: %@ -> %@", svc, url.host, target ? target.absoluteString : @"blocked");
        }
    }
    if (!target) {
        NSError *err = [NSError errorWithDomain:NSURLErrorDomain
                                           code:NSURLErrorNotConnectedToInternet
                                       userInfo:@{NSURLErrorFailingURLErrorKey : url, NSLocalizedDescriptionKey : @"Disabled by Arc keep-alive"}];
        [self.client URLProtocol:self didFailWithError:err];
        return;
    }
    NSMutableURLRequest *req = [self.request mutableCopy];
    req.URL = KARewrite(url, target);
    [NSURLProtocol setProperty:@YES forKey:kHandledKey inRequest:req];
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gForwardSession = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration ephemeralSessionConfiguration]
                                                        delegate:[KAForwarder new]
                                                   delegateQueue:nil];
    });
    self.forwardTask = [gForwardSession dataTaskWithRequest:req];
    @synchronized(gTasks) {
        [gTasks setObject:self forKey:@(self.forwardTask.taskIdentifier)];
    }
    [self.forwardTask resume];
}
- (void)stopLoading {
    [self.forwardTask cancel];
}
@end

static NSURLSessionConfiguration *KAWithProtocol(NSURLSessionConfiguration *cfg) {
    NSMutableArray *classes = [cfg.protocolClasses mutableCopy] ?: [NSMutableArray array];
    if (![classes containsObject:[KAURLProtocol class]]) [classes insertObject:[KAURLProtocol class] atIndex:0];
    cfg.protocolClasses = classes;
    return cfg;
}

void KAInstallNet(void) {
    NSMutableDictionary *hosts = [NSMutableDictionary dictionary];
    NSDictionary *services = KAConfigValue(@"services");
    [services enumerateKeysAndObjectsUsingBlock:^(NSString *name, NSDictionary *svc, BOOL *stop) {
        if ([svc isKindOfClass:[NSDictionary class]] && [svc[@"hosts"] isKindOfClass:[NSArray class]]) hosts[name] = svc[@"hosts"];
    }];
    gServiceHosts = hosts;
    gTasks = [NSMapTable strongToWeakObjectsMapTable];
    gLoggedHosts = [NSMutableSet set];
    [NSURLProtocol registerClass:[KAURLProtocol class]];
    static IMP origDefault, origEphemeral;
    Class cfg = [NSURLSessionConfiguration class];
    KASwizzleClass(cfg, @selector(defaultSessionConfiguration), ^NSURLSessionConfiguration *(id self) {
        return KAWithProtocol(((id(*)(id, SEL))origDefault)(self, @selector(defaultSessionConfiguration)));
    }, &origDefault);
    KASwizzleClass(cfg, @selector(ephemeralSessionConfiguration), ^NSURLSessionConfiguration *(id self) {
        return KAWithProtocol(((id(*)(id, SEL))origEphemeral)(self, @selector(ephemeralSessionConfiguration)));
    }, &origEphemeral);
}

static BOOL KAHostBlocked(const char *name) {
    if (!name || !gServiceHosts) return NO;
    NSString *host = @(name).lowercaseString;
    if (!host) return NO;
    if ([host hasSuffix:@".keepalive.invalid"]) return YES;
    NSString *svc = KAServiceForURL([NSURL URLWithString:[NSString stringWithFormat:@"https://%@/", host]]);
    if (!svc || KAEffectiveRedirect(svc)) return NO;
    @synchronized(gLoggedHosts) {
        NSString *key = [@"dns " stringByAppendingString:host];
        if (![gLoggedHosts containsObject:key]) {
            [gLoggedHosts addObject:key];
            KALog(@"%@: name lookup for %@ refused", svc, host);
        }
    }
    return YES;
}

// Datadog's NTP client (CFHost + CFSocket) and gRPC resolve names outside the
// URL loading system, so lookups for blocked hosts are refused at resolution.
static int KAGetaddrinfo(const char *node, const char *service, const struct addrinfo *hints, struct addrinfo **res) {
    if (KAHostBlocked(node)) return EAI_NONAME;
    return getaddrinfo(node, service, hints, res);
}

static CFHostRef KACFHostCreateWithName(CFAllocatorRef alloc, CFStringRef name) {
    char buf[256];
    if (name && CFStringGetCString(name, buf, sizeof(buf), kCFStringEncodingUTF8) && KAHostBlocked(buf))
        return CFHostCreateWithName(alloc, CFSTR("blocked.keepalive.invalid"));
    return CFHostCreateWithName(alloc, name);
}

static Boolean KACFHostStartInfoResolution(CFHostRef host, CFHostInfoType info, CFStreamError *error) {
    CFArrayRef names = info == kCFHostAddresses ? CFHostGetNames(host, NULL) : NULL;
    char buf[256];
    if (names && CFArrayGetCount(names) > 0 &&
        CFStringGetCString(CFArrayGetValueAtIndex(names, 0), buf, sizeof(buf), kCFStringEncodingUTF8) && KAHostBlocked(buf)) {
        if (error) *error = (CFStreamError){kCFStreamErrorDomainNetDB, EAI_NONAME};
        return false;
    }
    return CFHostStartInfoResolution(host, info, error);
}

__attribute__((used, section("__DATA,__interpose"))) static const struct {
    const void *replacement, *original;
} kInterpose[] = {
    {(const void *)KAGetaddrinfo, (const void *)getaddrinfo},
    {(const void *)KACFHostCreateWithName, (const void *)CFHostCreateWithName},
    {(const void *)KACFHostStartInfoResolution, (const void *)CFHostStartInfoResolution},
};
