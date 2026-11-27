#import "ka.h"
#include <sys/xattr.h>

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

// NSWorkspace's setIcon also sets kHasCustomIcon in the bundle folder's own
// FinderInfo, and that xattr on the bundle root is what codesign --strict
// rejects as detritus; Icon\r alone is tolerated. Only that bit is cleared, so
// a Finder label the user set survives.
static void KAClearBundleCustomIconFlag(void) {
    const char *path = KAMainBundlePath().fileSystemRepresentation;
    uint8_t info[32] = {0};
    ssize_t n = getxattr(path, XATTR_FINDERINFO_NAME, info, sizeof info, 0, XATTR_NOFOLLOW);
    if (n != sizeof info || !(info[8] & 0x04)) return;
    info[8] &= ~0x04;
    BOOL empty = YES;
    for (size_t i = 0; i < sizeof info; i++) empty = empty && info[i] == 0;
    int rc = empty ? removexattr(path, XATTR_FINDERINFO_NAME, XATTR_NOFOLLOW) : setxattr(path, XATTR_FINDERINFO_NAME, info, sizeof info, 0, XATTR_NOFOLLOW);
    if (rc == 0) KALog(@"bundle: cleared the custom-icon flag on the app bundle");
    else KALog(@"bundle: could not clear the custom-icon flag (errno %d)", errno);
}

void KAInstallBundleHygiene(void) {
    KARemoveExistingBundleIconFile();
    KAClearBundleCustomIconFlag();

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
