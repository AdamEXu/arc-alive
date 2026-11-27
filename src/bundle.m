#import "ka.h"

static NSString *KAMainBundlePath(void) {
    return [NSBundle mainBundle].bundlePath.stringByStandardizingPath;
}

static BOOL KAIsMainBundlePath(NSString *path) {
    return [path.stringByStandardizingPath isEqualToString:KAMainBundlePath()];
}

static void KARemoveExistingBundleIconFile(void) {
    NSString *path = [KAMainBundlePath() stringByAppendingPathComponent:@"Icon\r"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:nil];
    if (!attrs) return;
    if (![attrs.fileType isEqualToString:NSFileTypeRegular] || attrs.fileSize != 0) {
        KALog(@"bundle: leaving unexpected Icon\\r file in place");
        return;
    }
    if ([fm removeItemAtPath:path error:&err]) {
        KALog(@"bundle: removed existing Icon\\r signature detritus");
    } else {
        KALog(@"bundle: could not remove Icon\\r (%@)", err.localizedDescription);
    }
}

void KAInstallBundleHygiene(void) {
    KARemoveExistingBundleIconFile();

    Class workspace = objc_getClass("NSWorkspace");
    if (!workspace) return;
    SEL sel = NSSelectorFromString(@"setIcon:forFile:options:");
    static IMP origSetIcon;
    KASwizzle(workspace, sel, ^BOOL(id self, id image, NSString *path, NSUInteger options) {
        if (KAIsMainBundlePath(path)) {
            static dispatch_once_t once;
            dispatch_once(&once, ^{
                KALog(@"bundle: suppressed Icon\\r write to the app bundle");
            });
            return YES;
        }
        return ((BOOL (*)(id, SEL, id, id, NSUInteger))origSetIcon)(self, sel, image, path, options);
    }, &origSetIcon);
}
