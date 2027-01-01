#import "ka.h"

// LaunchDarkly saves its connection status to the standard defaults from a
// background queue. NSUserDefaults posts its change notification on the writing
// thread, and Arc answers that notification by setting an NSHostingView's
// rootView. Off the main thread that either traps inside SwiftUI or deadlocks
// with a main thread that is saving a default of its own. Nothing waits for
// this write, so it can move to the main queue.
static NSString *const kLDConnectionKey = @"com.launchDarkly.ConnectionInformationStore.connectionInformationKey";

void KAInstallDefaults(void) {
    static IMP orig;
    SEL sel = @selector(setObject:forKey:);
    KASwizzle([NSUserDefaults class], sel, ^(NSUserDefaults *self, id value, NSString *key) {
        if ([NSThread isMainThread] || ![key isEqualToString:kLDConnectionKey]) {
            ((void (*)(id, SEL, id, id))orig)(self, sel, value, key);
            return;
        }
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            KALog(@"launchDarkly: saving connection status on the main thread");
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            ((void (*)(id, SEL, id, id))orig)(self, sel, value, key);
        });
    }, &orig);
}
