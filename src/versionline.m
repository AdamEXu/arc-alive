#import "ka.h"

// Arc's About and update windows are fixed-size with top-anchored layouts: the
// window grows by the height the label gains, or its bottom would clip.

static NSString *const kAboutWindowClass = @"_TtC11AboutWindow11AboutWindow";
static NSString *const kUpdaterUserDriverClass = @"_TtC21SoftwareUpdaterClient16CustomUserDriver";
static NSString *const kUpdaterWindowViewClass = @"_TtC21SoftwareUpdaterClient17UpdaterWindowView";
static NSString *const kEngineLinePrefix = @"Chromium Engine Version ";
static NSString *const kUpToDateText = @"Your browser is up to date";
static const NSUInteger kViewSearchDepth = 8;

static id KASend(id target, NSString *selector) {
    SEL sel = NSSelectorFromString(selector);
    return [target respondsToSelector:sel] ? ((id(*)(id, SEL))objc_msgSend)(target, sel) : nil;
}

static void KASendVoid(id target, NSString *selector) {
    SEL sel = NSSelectorFromString(selector);
    if ([target respondsToSelector:sel]) ((void (*)(id, SEL))objc_msgSend)(target, sel);
}

static BOOL KAIsTextField(id view) {
    Class field = objc_getClass("NSTextField");
    return field && [view isKindOfClass:field];
}

static id KAFindView(id view, NSUInteger depth, BOOL (^match)(id view)) {
    if (!view) return nil;
    if (match(view)) return view;
    if (!depth) return nil;
    for (id subview in KASend(view, @"subviews")) {
        id found = KAFindView(subview, depth - 1, match);
        if (found) return found;
    }
    return nil;
}

static CGFloat KAIntrinsicHeight(id field) {
    id size = [field valueForKey:@"intrinsicContentSize"];
    return [size isKindOfClass:[NSValue class]] ? [size sizeValue].height : 0;
}

static BOOL KAAboutEngineLabel(id view) {
    if (!KAIsTextField(view)) return NO;
    NSString *text = KASend(view, @"stringValue");
    if (![text isKindOfClass:[NSString class]]) return NO;
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if ([line hasPrefix:kEngineLinePrefix]) return YES;
    }
    return NO;
}

static BOOL KAUpToDateLabel(id view) {
    if (!KAIsTextField(view)) return NO;
    NSString *text = KASend(view, @"stringValue");
    return [text isKindOfClass:[NSString class]] && [text isEqualToString:kUpToDateText];
}

static NSString *KAVersionLineText(NSString *releaseID) {
    if (![releaseID isKindOfClass:[NSString class]] || !releaseID.length || releaseID.length > 40) return nil;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-+"];
    if ([releaseID rangeOfCharacterFromSet:allowed.invertedSet].location != NSNotFound) return nil;
    return [@"Arc Alive " stringByAppendingString:releaseID];
}

// Returns the height the label gained, or a negative value when it was left
// as it was.
static CGFloat KAAppendLine(id field, NSString *line) {
    NSAttributedString *current = KASend(field, @"attributedStringValue");
    if (![current isKindOfClass:[NSAttributedString class]] || !current.length) return -1;
    if ([[current.string componentsSeparatedByString:@"\n"] containsObject:line]) return -1;
    NSDictionary *attributes = [current attributesAtIndex:current.length - 1 effectiveRange:NULL];
    NSMutableAttributedString *text = [current mutableCopy];
    [text appendAttributedString:[[NSAttributedString alloc] initWithString:[@"\n" stringByAppendingString:line] attributes:attributes]];
    CGFloat before = KAIntrinsicHeight(field);
    ((void (*)(id, SEL, id))objc_msgSend)(field, NSSelectorFromString(@"setAttributedStringValue:"), text);
    KASendVoid(field, @"invalidateIntrinsicContentSize");
    CGFloat after = KAIntrinsicHeight(field);
    return after > before ? ceil(after - before) : 0;
}

static void KAGrowWindow(id window, CGFloat delta, BOOL display) {
    if (delta <= 0) return;
    NSRect frame = [[window valueForKey:@"frame"] rectValue];
    frame.size.height += delta;
    frame.origin.y -= delta;
    ((void (*)(id, SEL, NSRect, BOOL))objc_msgSend)(window, NSSelectorFromString(@"setFrame:display:"), frame, display);
}

static BOOL KAAddVersionLine(id window, id field, NSString *line, BOOL visible) {
    NSAttributedString *original = KASend(field, @"attributedStringValue");
    NSRect frame = [[window valueForKey:@"frame"] rectValue];
    @try {
        CGFloat delta = KAAppendLine(field, line);
        if (delta < 0) return NO;
        KAGrowWindow(window, delta, visible);
        return YES;
    } @catch (NSException *exception) {
        KALog(@"version line: left the window as Arc built it (%@: %@)", exception.name, exception.reason);
        @try {
            if (original) ((void (*)(id, SEL, id))objc_msgSend)(field, NSSelectorFromString(@"setAttributedStringValue:"), original);
            ((void (*)(id, SEL, NSRect, BOOL))objc_msgSend)(window, NSSelectorFromString(@"setFrame:display:"), frame, visible);
        } @catch (NSException *ignored) {
        }
        return NO;
    }
}

static BOOL KADecorateAboutWindow(id window, NSString *line) {
    @try {
        id field = KAFindView(KASend(window, @"contentView"), kViewSearchDepth, ^BOOL(id view) {
            return KAAboutEngineLabel(view);
        });
        if (!field || !KAAddVersionLine(window, field, line, NO)) return NO;
        KASendVoid(window, @"center");
        return YES;
    } @catch (NSException *exception) {
        KALog(@"version line: About window not changed (%@: %@)", exception.name, exception.reason);
        return NO;
    }
}

static BOOL KADecorateUpdateWindows(NSArray *windows, NSString *line) {
    Class updaterView = NSClassFromString(kUpdaterWindowViewClass);
    if (!updaterView) return NO;
    BOOL changed = NO;
    for (id window in windows) {
        @try {
            if (![[window valueForKey:@"visible"] boolValue]) continue;
            id container = KAFindView(KASend(window, @"contentView"), kViewSearchDepth, ^BOOL(id view) {
                return [view isKindOfClass:updaterView];
            });
            id field = KAFindView(container, kViewSearchDepth, ^BOOL(id view) {
                return KAUpToDateLabel(view);
            });
            if (field && KAAddVersionLine(window, field, line, YES)) changed = YES;
        } @catch (NSException *exception) {
            KALog(@"version line: update window not changed (%@: %@)", exception.name, exception.reason);
        }
    }
    return changed;
}

#ifndef KA_VERSION_LINE_TESTING
static NSString *gVersionLine;

static NSArray *KAApplicationWindows(void) {
    id app = KASend(objc_getClass("NSApplication"), @"sharedApplication");
    NSArray *windows = KASend(app, @"windows");
    return [windows isKindOfClass:[NSArray class]] ? windows : @[];
}

static void KAInstallAboutLine(void) {
    Class about = NSClassFromString(kAboutWindowClass);
    SEL show = NSSelectorFromString(@"makeKeyAndOrderFront:");
    if (!about || !class_getInstanceMethod(about, show)) {
        KALog(@"version line: no About window class in this Arc");
        return;
    }
    static IMP origShow;
    KASwizzle(about, show, ^(id self, id sender) {
        KADecorateAboutWindow(self, gVersionLine);
        ((void (*)(id, SEL, id))origShow)(self, show, sender);
    }, &origShow);
}

static void KAInstallUpToDateLine(void) {
    Class driver = NSClassFromString(kUpdaterUserDriverClass);
    SEL notFound = NSSelectorFromString(@"showUpdateNotFoundWithError:acknowledgement:");
    Method method = driver ? class_getInstanceMethod(driver, notFound) : NULL;
    NSString *types = method ? [[@(method_getTypeEncoding(method) ?: "") componentsSeparatedByCharactersInSet:NSCharacterSet.decimalDigitCharacterSet] componentsJoinedByString:@""] : nil;
    if (![types isEqualToString:@"v@:@@?"]) {
        KALog(@"version line: update window line not installed");
        return;
    }
    static IMP origNotFound;
    KASwizzle(driver, notFound, ^(id self, id error, id acknowledgement) {
        ((void (*)(id, SEL, id, id))origNotFound)(self, notFound, error, acknowledgement);
        if (KADecorateUpdateWindows(KAApplicationWindows(), gVersionLine)) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            KADecorateUpdateWindows(KAApplicationWindows(), gVersionLine);
        });
    }, &origNotFound);
}

void KAInstallVersionLine(void) {
    gVersionLine = KAVersionLineText(KAUpdateInstalledReleaseID());
    if (!gVersionLine) {
        KALog(@"version line: no active release id, Arc's windows stay as built");
        return;
    }
    KAInstallAboutLine();
    KAInstallUpToDateLine();
}
#endif
