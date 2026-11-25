#import "ka.h"

static void KAInstallSparkle(void) {
    Class up = objc_getClass("SPUUpdater");
    if (!up) return;
    NSURL *feed = KAServiceRedirect(@"sparkle");
    if (feed) {
        KASwizzle(up, @selector(feedURL), ^NSURL *(id self) {
            return feed;
        }, NULL);
        return;
    }
    KASwizzle(up, NSSelectorFromString(@"startUpdater:"), ^BOOL(id self, NSError **err) {
        KALog(@"sparkle: updater not started");
        return YES;
    }, NULL);
    for (NSString *name in @[ @"checkForUpdates", @"checkForUpdatesInBackground", @"checkForUpdateInformation", @"resetUpdateCycle", @"resetUpdateCycleAfterShortDelay" ]) {
        KASwizzle(up, NSSelectorFromString(name), ^(id self) {
        }, NULL);
    }
    for (NSString *name in @[ @"canCheckForUpdates", @"automaticallyChecksForUpdates", @"automaticallyDownloadsUpdates" ]) {
        KASwizzle(up, NSSelectorFromString(name), ^BOOL(id self) {
            return NO;
        }, NULL);
    }
}

static void KAInstallSentry(void) {
    Class sdk = objc_getClass("SentrySDK");
    if (!sdk) return;
    NSURL *dsn = KAServiceRedirect(@"sentry");
    static IMP origOpts, origBlock;
    SEL optsSel = NSSelectorFromString(@"startWithOptions:");
    SEL blockSel = NSSelectorFromString(@"startWithConfigureOptions:");
    KASwizzleClass(sdk, optsSel, ^(id self, id options) {
        if (!dsn) return;
        [options setValue:dsn.absoluteString forKey:@"dsn"];
        ((void (*)(id, SEL, id))origOpts)(self, optsSel, options);
    }, &origOpts);
    KASwizzleClass(sdk, blockSel, ^(id self, void (^configure)(id)) {
        if (!dsn) {
            KALog(@"sentry: not started");
            return;
        }
        ((void (*)(id, SEL, id))origBlock)(self, blockSel, ^(id options) {
            if (configure) configure(options);
            [options setValue:dsn.absoluteString forKey:@"dsn"];
        });
    }, &origBlock);
}

void KAInstallUpdates(void) {
    KAInstallSparkle();
    KAInstallSentry();
}
