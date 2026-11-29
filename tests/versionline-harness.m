#import <AppKit/AppKit.h>
#import "../src/ka.h"

void KALog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    fprintf(stderr, "[harness] %s\n", line.UTF8String);
}

#define KA_VERSION_LINE_TESTING 1
#include "../src/versionline.m"

static int gFailures;

static void Check(BOOL condition, NSString *what) {
    if (!condition) {
        gFailures++;
        fprintf(stderr, "FAIL: %s\n", what.UTF8String);
    }
}

@interface ThrowingField : NSTextField
@property BOOL armed;
@end

@implementation ThrowingField
- (void)setAttributedStringValue:(NSAttributedString *)value {
    if (self.armed) {
        self.armed = NO;
        [NSException raise:NSInternalInconsistencyException format:@"test"];
    }
    [super setAttributedStringValue:value];
}
@end

static NSTextField *Label(NSString *text, NSView *parent, NSView *above, CGFloat gap) {
    NSTextField *label = [NSTextField labelWithString:text];
    label.font = [NSFont systemFontOfSize:11];
    label.alignment = NSTextAlignmentCenter;
    label.textColor = NSColor.secondaryLabelColor;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [parent addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:above ? above.bottomAnchor : parent.topAnchor constant:gap],
        [label.centerXAnchor constraintEqualToAnchor:parent.centerXAnchor],
    ]];
    return label;
}

static NSPanel *AboutLikeWindow(NSTextField **engine, NSView **last, Class fieldClass) {
    NSPanel *window = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 360, 230) styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    NSView *content = window.contentView;
    NSTextField *name = Label(@"Arc", content, nil, 80);
    NSTextField *version = [fieldClass labelWithString:@"Version 1.174.3 (91540)\nChromium Engine Version 159.0.8154.34"];
    version.font = [NSFont systemFontOfSize:11];
    version.alignment = NSTextAlignmentCenter;
    version.textColor = NSColor.secondaryLabelColor;
    version.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:version];
    [NSLayoutConstraint activateConstraints:@[
        [version.topAnchor constraintEqualToAnchor:name.bottomAnchor constant:4],
        [version.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
    ]];
    NSTextField *copyright = Label(@"Copyright", content, version, 8);
    NSView *credits = [NSView new];
    credits.translatesAutoresizingMaskIntoConstraints = NO;
    [content addSubview:credits];
    [NSLayoutConstraint activateConstraints:@[
        [credits.topAnchor constraintEqualToAnchor:copyright.bottomAnchor constant:8],
        [credits.heightAnchor constraintEqualToConstant:60],
        [credits.widthAnchor constraintEqualToAnchor:content.widthAnchor constant:-32],
        [credits.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
    ]];
    *engine = version;
    *last = credits;
    return window;
}

static CGFloat BottomSlack(NSWindow *window, NSView *last) {
    [window.contentView layoutSubtreeIfNeeded];
    NSRect frame = [window.contentView convertRect:last.bounds fromView:last];
    return window.contentView.isFlipped ? NSHeight(window.contentView.bounds) - NSMaxY(frame) : NSMinY(frame);
}

static void TestReleaseText(void) {
    Check([KAVersionLineText(@"2026.48.1") isEqualToString:@"Arc Alive 2026.48.1"], @"release id becomes the line");
    Check(KAVersionLineText(nil) == nil, @"missing release id shows nothing");
    Check(KAVersionLineText(@"") == nil, @"empty release id shows nothing");
    Check(KAVersionLineText(@"2026.48.1\nExtra") == nil, @"release id with a newline shows nothing");
    Check(KAVersionLineText((id)@48) == nil, @"non-string release id shows nothing");
    Check(KAVersionLineText([@"" stringByPaddingToLength:41 withString:@"1" startingAtIndex:0]) == nil, @"overlong release id shows nothing");
    Check([KAVersionWithBuild(@"2026.48.4", @100005) isEqualToString:@"2026.48.4 (100005)"], @"release and numeric build");
    Check([KAVersionWithBuild(@"1.174.3", @"91540") isEqualToString:@"1.174.3 (91540)"], @"bundle version and string build");
    Check(KAVersionWithBuild(@"2026.48.4", nil) == nil, @"missing build gives no version");
    Check(KAVersionWithBuild(@"2026.48.4", @0) == nil, @"zero build gives no version");
    Check(KAVersionWithBuild(nil, @100005) == nil, @"missing release gives no version");
    Check(KAVersionWithBuild(@"2026.48.4 (1)", @100005) == nil, @"release with spaces gives no version");
}

static void TestAboutWindow(void) {
    NSTextField *engine;
    NSView *last;
    NSPanel *window = AboutLikeWindow(&engine, &last, [NSTextField class]);
    CGFloat slack = BottomSlack(window, last);
    NSRect before = window.frame;
    NSDictionary *style = [engine.attributedStringValue attributesAtIndex:engine.attributedStringValue.length - 1 effectiveRange:NULL];

    Check(KADecorateAboutWindow(window, @"Arc Alive 2026.48.1"), @"About window decorated");
    NSArray *lines = [engine.stringValue componentsSeparatedByString:@"\n"];
    Check(lines.count == 3 && [lines.lastObject isEqualToString:@"Arc Alive 2026.48.1"], @"line added under the engine version");
    NSAttributedString *text = engine.attributedStringValue;
    NSDictionary *added = [text attributesAtIndex:text.length - 1 effectiveRange:NULL];
    Check([added[NSFontAttributeName] isEqual:style[NSFontAttributeName]], @"same font as the engine line");
    Check([added[NSForegroundColorAttributeName] isEqual:style[NSForegroundColorAttributeName]], @"same color as the engine line");
    Check([(NSParagraphStyle *)added[NSParagraphStyleAttributeName] alignment] == NSTextAlignmentCenter, @"same alignment as the engine line");
    CGFloat grown = NSHeight(window.frame) - NSHeight(before);
    Check(grown >= 10 && grown <= 20, [NSString stringWithFormat:@"window grew by one line (%.1f)", grown]);
    Check(NSWidth(window.frame) == NSWidth(before), @"window width unchanged");
    Check(fabs(BottomSlack(window, last) - slack) < 1.5, [NSString stringWithFormat:@"nothing clipped at the bottom (%.1f vs %.1f)", BottomSlack(window, last), slack]);

    NSRect once = window.frame;
    Check(!KADecorateAboutWindow(window, @"Arc Alive 2026.48.1"), @"second pass is a no-op");
    Check(NSEqualRects(window.frame, once) && [engine.stringValue componentsSeparatedByString:@"\n"].count == 3, @"second pass changes nothing");

    NSPanel *plain = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 360, 230) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    plain.releasedWhenClosed = NO;
    NSTextField *other = Label(@"Version 1.174.3 (91540)", plain.contentView, nil, 20);
    NSRect plainFrame = plain.frame;
    Check(!KADecorateAboutWindow(plain, @"Arc Alive 2026.48.1"), @"window without the engine line is left alone");
    Check(NSEqualRects(plain.frame, plainFrame) && [other.stringValue isEqualToString:@"Version 1.174.3 (91540)"], @"window without the engine line unchanged");
}

static void TestAboutWindowFailure(void) {
    NSTextField *engine;
    NSView *last;
    NSPanel *window = AboutLikeWindow(&engine, &last, [ThrowingField class]);
    NSString *original = engine.stringValue;
    NSRect before = window.frame;
    ((ThrowingField *)engine).armed = YES;
    Check(!KADecorateAboutWindow(window, @"Arc Alive 2026.48.1"), @"failure reported");
    Check([engine.stringValue isEqualToString:original], @"failure leaves the label as built");
    Check(NSEqualRects(window.frame, before), @"failure leaves the window size as built");
}

static Class UpdaterViewClass(void) {
    Class viewClass = NSClassFromString(kUpdaterWindowViewClass);
    if (!viewClass) {
        viewClass = objc_allocateClassPair([NSView class], kUpdaterWindowViewClass.UTF8String, 0);
        objc_registerClassPair(viewClass);
    }
    return viewClass;
}

static NSTextField *CenteredLabel(NSString *text, NSView *parent, CGFloat y) {
    NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
    paragraph.alignment = NSTextAlignmentCenter;
    paragraph.lineSpacing = 2;
    NSTextField *label = [NSTextField labelWithString:@""];
    label.attributedStringValue = [[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName : [NSFont systemFontOfSize:13],
        NSParagraphStyleAttributeName : paragraph,
        NSForegroundColorAttributeName : NSColor.secondaryLabelColor,
    }];
    [label sizeToFit];
    label.frameOrigin = NSMakePoint(10, y);
    [parent addSubview:label];
    return label;
}

static NSWindow *UpdaterLikeWindow(NSArray<NSString *> *texts, NSArray<NSTextField *> **labels) {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 256, 320) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    NSView *container = [UpdaterViewClass() new];
    container.frame = window.contentView.bounds;
    [window.contentView addSubview:container];
    NSMutableArray *made = [NSMutableArray array];
    CGFloat y = 260;
    for (NSString *text in texts) {
        [made addObject:CenteredLabel(text, container, y)];
        y -= 70;
    }
    *labels = made;
    return window;
}

static void TestUpdateWindow(void) {
    NSArray<NSTextField *> *shownLabels, *hiddenLabels;
    NSWindow *shown = UpdaterLikeWindow(@[ @"Your browser is up to date" ], &shownLabels);
    NSWindow *hidden = UpdaterLikeWindow(@[ @"Your browser is up to date" ], &hiddenLabels);
    NSTextField *shownLabel = shownLabels[0], *hiddenLabel = hiddenLabels[0];
    [shown orderFrontRegardless];
    NSRect before = shown.frame;
    Check(KADecorateUpdateWindows(@[ hidden, shown ], @"Arc Alive 2026.48.1", nil, nil), @"update window decorated");
    Check([shownLabel.stringValue isEqualToString:@"Your browser is up to date\nArc Alive 2026.48.1"], @"line added under the up-to-date text");
    NSParagraphStyle *paragraph = [shownLabel.attributedStringValue attribute:NSParagraphStyleAttributeName atIndex:shownLabel.attributedStringValue.length - 1 effectiveRange:NULL];
    Check(paragraph.alignment == NSTextAlignmentCenter && paragraph.lineSpacing == 2, @"up-to-date paragraph style kept");
    Check(NSHeight(shown.frame) > NSHeight(before) && NSMaxY(shown.frame) == NSMaxY(before), @"update window grew downward");
    Check([hiddenLabel.stringValue isEqualToString:@"Your browser is up to date"], @"hidden window left alone");
    Check(!KADecorateUpdateWindows(@[ shown ], @"Arc Alive 2026.48.1", nil, nil), @"update window second pass is a no-op");
    [shown orderOut:nil];
}

static void TestUpToDateVersion(void) {
    NSArray<NSTextField *> *labels;
    NSWindow *window = UpdaterLikeWindow(@[ @"Arc", @"1.174.3 (91540)", @"Your browser is up to date" ], &labels);
    [window orderFrontRegardless];
    NSDictionary *style = [labels[1].attributedStringValue attributesAtIndex:0 effectiveRange:NULL];
    Check(KADecorateUpdateWindows(@[ window ], @"Arc Alive 2026.48.4", @"1.174.3 (91540)", @"2026.48.4 (100005)"), @"up-to-date window decorated");
    Check([labels[0].stringValue isEqualToString:@"Arc"], @"app name unchanged");
    Check([labels[1].stringValue isEqualToString:@"2026.48.4 (100005)"], [NSString stringWithFormat:@"current version is Arc Alive's (%@)", labels[1].stringValue]);
    Check([[labels[1].attributedStringValue attributesAtIndex:0 effectiveRange:NULL] isEqual:style], @"version label style kept");
    Check([labels[2].stringValue isEqualToString:@"Your browser is up to date\nArc Alive 2026.48.4"], @"Arc Alive line still added");
    Check(!KADecorateUpdateWindows(@[ window ], @"Arc Alive 2026.48.4", @"1.174.3 (91540)", @"2026.48.4 (100005)"), @"up-to-date second pass is a no-op");
    [window orderOut:nil];
}

static void TestUpdateOfferVersion(void) {
    NSString *offer = @"You have v1.174.3 (91540).\nWould you like to download\nv2026.48.5 (100006) now?";
    NSArray<NSTextField *> *labels;
    NSWindow *window = UpdaterLikeWindow(@[ @"Arc", @"2026.48.5 (100006)", offer ], &labels);
    [window orderFrontRegardless];
    NSRect before = window.frame;
    Check(KADecorateUpdateWindows(@[ window ], @"Arc Alive 2026.48.4", @"1.174.3 (91540)", @"2026.48.4 (100005)"), @"update offer decorated");
    Check([labels[2].stringValue isEqualToString:@"You have v2026.48.4 (100005).\nWould you like to download\nv2026.48.5 (100006) now?"],
          [NSString stringWithFormat:@"offer names the installed Arc Alive version (%@)", labels[2].stringValue]);
    Check([labels[1].stringValue isEqualToString:@"2026.48.5 (100006)"], @"offered version label unchanged");
    NSParagraphStyle *paragraph = [labels[2].attributedStringValue attribute:NSParagraphStyleAttributeName atIndex:0 effectiveRange:NULL];
    Check(paragraph.alignment == NSTextAlignmentCenter && paragraph.lineSpacing == 2, @"offer paragraph style kept");
    Check(NSWidth(window.frame) == NSWidth(before) && NSMaxY(window.frame) == NSMaxY(before), @"offer window keeps its top and width");
    Check(!KADecorateUpdateWindows(@[ window ], @"Arc Alive 2026.48.4", @"1.174.3 (91540)", @"2026.48.4 (100005)"), @"offer second pass is a no-op");
    [window orderOut:nil];

    NSArray<NSTextField *> *plain;
    NSWindow *unknown = UpdaterLikeWindow(@[ @"Arc", @"2026.48.5 (100006)", offer ], &plain);
    [unknown orderFrontRegardless];
    Check(!KADecorateUpdateWindows(@[ unknown ], @"Arc Alive 2026.48.4", @"1.174.3 (91540)", nil), @"unknown installed build changes nothing");
    Check([plain[2].stringValue isEqualToString:offer], @"unknown installed build keeps Arc's text");
    Check(!KADecorateUpdateWindows(@[ unknown ], @"Arc Alive 2026.48.4", @"1.174.4 (91541)", @"2026.48.4 (100005)"), @"other host version changes nothing");
    Check([plain[2].stringValue isEqualToString:offer], @"other host version keeps Arc's text");
    [unknown orderOut:nil];
}

static void TestOutsideUpdaterView(void) {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 256, 120) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.releasedWhenClosed = NO;
    NSTextField *label = CenteredLabel(@"1.174.3 (91540)", window.contentView, 40);
    [window orderFrontRegardless];
    Check(!KADecorateUpdateWindows(@[ window ], @"Arc Alive 2026.48.4", @"1.174.3 (91540)", @"2026.48.4 (100005)"), @"window without the updater view is left alone");
    Check([label.stringValue isEqualToString:@"1.174.3 (91540)"], @"version outside the update window unchanged");
    [window orderOut:nil];
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        TestReleaseText();
        TestAboutWindow();
        TestAboutWindowFailure();
        TestUpdateWindow();
        TestUpToDateVersion();
        TestUpdateOfferVersion();
        TestOutsideUpdaterView();
        if (gFailures) {
            fprintf(stderr, "%d versionline check(s) failed\n", gFailures);
            return 1;
        }
        printf("versionline harness passed\n");
    }
    return 0;
}
