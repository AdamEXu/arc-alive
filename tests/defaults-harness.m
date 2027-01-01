#import "../src/ka.h"

void KALog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    fprintf(stderr, "[harness] %s\n", line.UTF8String);
}

BOOL KASwizzle(Class cls, SEL sel, id block, IMP *orig) {
    *orig = method_setImplementation(class_getInstanceMethod(cls, sel), imp_implementationWithBlock(block));
    return YES;
}

#include "../src/defaults.m"

// Saves KEY from a background queue and prints the thread that the change
// notification arrived on.
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 3) {
            fprintf(stderr, "usage: defaults-harness installed|original KEY\n");
            return 2;
        }
        if (!strcmp(argv[1], "installed")) KAInstallDefaults();
        NSString *key = @(argv[2]);
        NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
        __block NSString *thread = @"none";
        dispatch_semaphore_t posted = dispatch_semaphore_create(0);
        [[NSNotificationCenter defaultCenter] addObserverForName:NSUserDefaultsDidChangeNotification object:defaults queue:nil usingBlock:^(NSNotification *note) {
            if (![[defaults stringForKey:key] isEqualToString:@"saved"]) return;
            thread = [NSThread isMainThread] ? @"main" : @"background";
            dispatch_semaphore_signal(posted);
        }];
        dispatch_async(dispatch_queue_create("storeQueue", DISPATCH_QUEUE_SERIAL), ^{
            [defaults setObject:@"saved" forKey:key];
        });
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
        while (dispatch_semaphore_wait(posted, DISPATCH_TIME_NOW) && deadline.timeIntervalSinceNow > 0) {
            [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
        }
        printf("%s\n", thread.UTF8String);
        [defaults removeObjectForKey:key];
        return 0;
    }
}
