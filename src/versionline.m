#import "ka.h"

// Arc's About and update windows are fixed-size with top-anchored layouts: the
// window grows by the height the label gains, or its bottom would clip.

static NSString *const kAboutWindowClass = @"_TtC11AboutWindow11AboutWindow";
static NSString *const kUpdaterUserDriverClass = @"_TtC21SoftwareUpdaterClient16CustomUserDriver";
static NSString *const kUpdaterWindowViewClass = @"_TtC21SoftwareUpdaterClient17UpdaterWindowView";
static NSString *const kEngineLinePrefix = @"Chromium Engine Version ";
static NSString *const kUpToDateText = @"Your browser is up to date";
static NSString *const kYouHavePrefix = @"You have v";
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

static BOOL KAPlainVersion(id text) {
    if (![text isKindOfClass:[NSString class]] || ![text length] || [text length] > 40) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-+"];
    return [text rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound;
}

static NSString *KAVersionLineText(NSString *releaseID) {
    return KAPlainVersion(releaseID) ? [@"Arc Alive " stringByAppendingString:releaseID] : nil;
}

static NSString *KAVersionWithBuild(id version, id build) {
    if ([build isKindOfClass:[NSNumber class]]) build = [build longLongValue] > 0 ? [build stringValue] : nil;
    if (!KAPlainVersion(version) || !KAPlainVersion(build)) return nil;
    return [NSString stringWithFormat:@"%@ (%@)", version, build];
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

// Arc writes the bundle's own "<short> (<build>)" into the update window: alone
// under the app name when up to date, and after "You have v" when an update is
// offered.
static NSRange KAHostVersionRange(NSString *text, NSString *hostVersion) {
    if ([text hasPrefix:hostVersion]) return NSMakeRange(0, hostVersion.length);
    NSRange sentence = [text rangeOfString:[kYouHavePrefix stringByAppendingString:hostVersion]];
    if (sentence.location == NSNotFound) return sentence;
    return NSMakeRange(sentence.location + kYouHavePrefix.length, hostVersion.length);
}

static CGFloat KAReplaceHostVersion(id field, NSString *hostVersion, NSString *installedVersion) {
    if (!KAIsTextField(field)) return -1;
    NSAttributedString *current = KASend(field, @"attributedStringValue");
    if (![current isKindOfClass:[NSAttributedString class]] || !current.length) return -1;
    NSRange range = KAHostVersionRange(current.string, hostVersion);
    if (range.location == NSNotFound) return -1;
    NSMutableAttributedString *text = [current mutableCopy];
    [text replaceCharactersInRange:range withString:installedVersion];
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

static BOOL KAChangeLabel(id window, id field, BOOL visible, CGFloat (^change)(void)) {
    NSAttributedString *original = KASend(field, @"attributedStringValue");
    NSRect frame = [[window valueForKey:@"frame"] rectValue];
    @try {
        CGFloat delta = change();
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

static BOOL KAAddVersionLine(id window, id field, NSString *line, BOOL visible) {
    return KAChangeLabel(window, field, visible, ^CGFloat {
        return KAAppendLine(field, line);
    });
}

static void KACollectTextFields(id view, NSUInteger depth, NSMutableArray *fields) {
    if (!view) return;
    if (KAIsTextField(view)) [fields addObject:view];
    if (!depth) return;
    for (id subview in KASend(view, @"subviews")) KACollectTextFields(subview, depth - 1, fields);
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

static BOOL KADecorateUpdateWindows(NSArray *windows, NSString *line, NSString *hostVersion, NSString *installedVersion) {
    Class updaterView = NSClassFromString(kUpdaterWindowViewClass);
    if (!updaterView) return NO;
    BOOL changed = NO;
    for (id window in windows) {
        @try {
            if (![[window valueForKey:@"visible"] boolValue]) continue;
            id container = KAFindView(KASend(window, @"contentView"), kViewSearchDepth, ^BOOL(id view) {
                return [view isKindOfClass:updaterView];
            });
            if (!container) continue;
            if (hostVersion && installedVersion) {
                NSMutableArray *fields = [NSMutableArray array];
                KACollectTextFields(container, kViewSearchDepth, fields);
                for (id field in fields) {
                    if (KAChangeLabel(window, field, YES, ^CGFloat {
                            return KAReplaceHostVersion(field, hostVersion, installedVersion);
                        }))
                        changed = YES;
                }
            }
            id field = line ? KAFindView(container, kViewSearchDepth, ^BOOL(id view) {
                return KAUpToDateLabel(view);
            }) : nil;
            if (field && KAAddVersionLine(window, field, line, YES)) changed = YES;
        } @catch (NSException *exception) {
            KALog(@"version line: update window not changed (%@: %@)", exception.name, exception.reason);
        }
    }
    return changed;
}

#ifndef KA_VERSION_LINE_TESTING
static NSString *gVersionLine;
static NSString *gHostVersion;
static NSString *gInstalledVersion;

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

static NSString *KAMethodShape(Class cls, SEL selector) {
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method) return nil;
    return [[@(method_getTypeEncoding(method) ?: "") componentsSeparatedByCharactersInSet:NSCharacterSet.decimalDigitCharacterSet] componentsJoinedByString:@""];
}

static void KADecorateUpdateWindowsSoon(void) {
    KADecorateUpdateWindows(KAApplicationWindows(), gVersionLine, gHostVersion, gInstalledVersion);
    dispatch_async(dispatch_get_main_queue(), ^{
        KADecorateUpdateWindows(KAApplicationWindows(), gVersionLine, gHostVersion, gInstalledVersion);
    });
}

static void KAInstallUpdateWindowLines(void) {
    Class driver = NSClassFromString(kUpdaterUserDriverClass);
    SEL notFound = NSSelectorFromString(@"showUpdateNotFoundWithError:acknowledgement:");
    if ([KAMethodShape(driver, notFound) isEqualToString:@"v@:@@?"]) {
        static IMP origNotFound;
        KASwizzle(driver, notFound, ^(id self, id error, id acknowledgement) {
            ((void (*)(id, SEL, id, id))origNotFound)(self, notFound, error, acknowledgement);
            KADecorateUpdateWindowsSoon();
        }, &origNotFound);
    } else {
        KALog(@"version line: update window line not installed");
    }
    if (!gHostVersion || !gInstalledVersion) {
        KALog(@"version line: no installed Arc Alive build, the update window keeps Arc's version");
        return;
    }
    SEL found = NSSelectorFromString(@"showUpdateFoundWithAppcastItem:state:reply:");
    if (![KAMethodShape(driver, found) isEqualToString:@"v@:@@@?"]) {
        KALog(@"version line: update offer version not installed");
        return;
    }
    static IMP origFound;
    KASwizzle(driver, found, ^(id self, id item, id state, id reply) {
        ((void (*)(id, SEL, id, id, id))origFound)(self, found, item, state, reply);
        KADecorateUpdateWindowsSoon();
    }, &origFound);
}

void KAInstallVersionLine(void) {
    NSString *releaseID = KAUpdateInstalledReleaseID();
    gVersionLine = KAVersionLineText(releaseID);
    if (!gVersionLine) {
        KALog(@"version line: no active release id, Arc's windows stay as built");
        return;
    }
    NSDictionary *info = [NSBundle mainBundle].infoDictionary;
    gHostVersion = KAVersionWithBuild(info[@"CFBundleShortVersionString"], info[@"CFBundleVersion"]);
    gInstalledVersion = KAVersionWithBuild(releaseID, KAUpdateInstalledReleaseBuild());
    KAInstallAboutLine();
    KAInstallUpdateWindowLines();
}
#endif
