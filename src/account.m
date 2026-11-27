#import "ka.h"

static SEL KASignOutSEL(void) {
    return NSSelectorFromString(@"signOut:");
}

static NSString *KAMenuTitleKey(NSString *title) {
    NSMutableString *key = [[title lowercaseString] mutableCopy];
    CFStringTrimWhitespace((__bridge CFMutableStringRef)key);
    while ([key hasSuffix:@"."] || [key hasSuffix:@"…"]) {
        [key deleteCharactersInRange:NSMakeRange(key.length - 1, 1)];
        CFStringTrimWhitespace((__bridge CFMutableStringRef)key);
    }
    return key;
}

// Chromium builds web <select> popups and page/extension context menus with
// these actions; their titles come from web content and must never be hidden.
static BOOL KAIsWebContentMenuAction(SEL action) {
    return action == NSSelectorFromString(@"menuItemSelected:") || action == NSSelectorFromString(@"itemSelected:");
}

static BOOL KARestrictedMenuItem(id item) {
    if (!item) return NO;
    SEL action = ((SEL (*)(id, SEL))objc_msgSend)(item, NSSelectorFromString(@"action"));
    if (action == KASignOutSEL()) return YES;
    if (KAIsWebContentMenuAction(action)) return NO;
    NSString *title = ((id (*)(id, SEL))objc_msgSend)(item, NSSelectorFromString(@"title"));
    if (![title isKindOfClass:[NSString class]] || title.length < 8 || title.length > 20) return NO;
    NSString *key = KAMenuTitleKey(title);
    return [key isEqualToString:@"sign out"] ||
           [key isEqualToString:@"change email"] ||
           [key isEqualToString:@"change name"] ||
           [key isEqualToString:@"reset password"] ||
           [key isEqualToString:@"delete account"];
}

static char kRestrictedItemLogged;

static BOOL KAConfigureMenuItem(id item) {
    if (!KARestrictedMenuItem(item)) return NO;
    ((void (*)(id, SEL, BOOL))objc_msgSend)(item, NSSelectorFromString(@"setHidden:"), YES);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(item, NSSelectorFromString(@"setEnabled:"), NO);
    if (!objc_getAssociatedObject(item, &kRestrictedItemLogged)) {
        objc_setAssociatedObject(item, &kRestrictedItemLogged, @YES, OBJC_ASSOCIATION_RETAIN);
        NSString *title = ((id (*)(id, SEL))objc_msgSend)(item, NSSelectorFromString(@"title"));
        KALog(@"account: hid server-dependent account menu item \"%@\"", title);
    }
    return YES;
}

static void KAInstallMenuHiding(void) {
    Class itemCls = objc_getClass("NSMenuItem");
    if (!itemCls) return;

    static IMP origSetTitle, origSetAction, origSetHidden, origSetEnabled, origInit;
    KASwizzle(itemCls, NSSelectorFromString(@"setTitle:"), ^(id self, NSString *title) {
        ((void (*)(id, SEL, id))origSetTitle)(self, NSSelectorFromString(@"setTitle:"), title);
        KAConfigureMenuItem(self);
    }, &origSetTitle);
    KASwizzle(itemCls, NSSelectorFromString(@"setAction:"), ^(id self, SEL action) {
        ((void (*)(id, SEL, SEL))origSetAction)(self, NSSelectorFromString(@"setAction:"), action);
        KAConfigureMenuItem(self);
    }, &origSetAction);
    KASwizzle(itemCls, NSSelectorFromString(@"setHidden:"), ^(id self, BOOL hidden) {
        ((void (*)(id, SEL, BOOL))origSetHidden)(self, NSSelectorFromString(@"setHidden:"), KARestrictedMenuItem(self) ? YES : hidden);
    }, &origSetHidden);
    KASwizzle(itemCls, NSSelectorFromString(@"setEnabled:"), ^(id self, BOOL enabled) {
        ((void (*)(id, SEL, BOOL))origSetEnabled)(self, NSSelectorFromString(@"setEnabled:"), KARestrictedMenuItem(self) ? NO : enabled);
    }, &origSetEnabled);
    KASwizzle(itemCls, NSSelectorFromString(@"initWithTitle:action:keyEquivalent:"), ^id(id self, NSString *title, SEL action, NSString *key) {
        id item = ((id (*)(id, SEL, id, SEL, id))origInit)(self, NSSelectorFromString(@"initWithTitle:action:keyEquivalent:"), title, action, key);
        KAConfigureMenuItem(item);
        return item;
    }, &origInit);

    Class menuCls = objc_getClass("NSMenu");
    static IMP origAdd, origInsert;
    KASwizzle(menuCls, NSSelectorFromString(@"addItem:"), ^(id self, id item) {
        KAConfigureMenuItem(item);
        ((void (*)(id, SEL, id))origAdd)(self, NSSelectorFromString(@"addItem:"), item);
    }, &origAdd);
    KASwizzle(menuCls, NSSelectorFromString(@"insertItem:atIndex:"), ^(id self, id item, NSInteger index) {
        KAConfigureMenuItem(item);
        ((void (*)(id, SEL, id, NSInteger))origInsert)(self, NSSelectorFromString(@"insertItem:atIndex:"), item, index);
    }, &origInsert);
}

static id KAGet(id obj, NSString *sel) {
    return ((id (*)(id, SEL))objc_msgSend)(obj, NSSelectorFromString(sel));
}

static BOOL KAGetBool(id obj, NSString *sel) {
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, NSSelectorFromString(sel));
}

static BOOL KAMenuOffersOnlyRestrictedItems(id menu) {
    NSArray *items = KAGet(menu, @"itemArray");
    BOOL restricted = NO;
    // Item 0 of a pull-down menu is its title and is never shown.
    for (NSUInteger i = 1; i < items.count; i++) {
        id item = items[i];
        if (KARestrictedMenuItem(item)) {
            restricted = YES;
        } else if (!KAGetBool(item, @"isHidden") && !KAGetBool(item, @"isSeparatorItem")) {
            return NO;
        }
    }
    return restricted;
}

static char kEmptyAccountMenuButton;

// The Settings account row's "..." button is a SwiftUI Menu, which AppKit
// shows as a pull-down SwiftUIPopupButton whose items SwiftUI adds only in
// popUpButtonCell:willShowMenu:. Asking for them early is the only way to
// know the menu would open empty before the user clicks it.
static void KAHideEmptyAccountMenuButton(id button) {
    if (objc_getAssociatedObject(button, &kEmptyAccountMenuButton)) return;
    if (![NSStringFromClass([button class]) containsString:@"SwiftUIPopupButton"] || !KAGetBool(button, @"pullsDown")) return;
    id controller = KAGet(KAGet(button, @"window"), @"windowController");
    if (![NSStringFromClass([controller class]) hasSuffix:@"SettingsWindowController"]) return;
    id menu = KAGet(button, @"menu");
    if (!menu) return;
    if ([KAGet(menu, @"itemArray") count] <= 1) {
        id delegate = KAGet(menu, @"delegate");
        SEL willShow = NSSelectorFromString(@"popUpButtonCell:willShowMenu:");
        SEL didClose = NSSelectorFromString(@"menuDidClose:");
        if (![delegate respondsToSelector:willShow]) return;
        ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, willShow, KAGet(button, @"cell"), menu);
        if ([delegate respondsToSelector:didClose]) ((void (*)(id, SEL, id))objc_msgSend)(delegate, didClose, menu);
    }
    if (!KAMenuOffersOnlyRestrictedItems(menu)) return;
    objc_setAssociatedObject(button, &kEmptyAccountMenuButton, @YES, OBJC_ASSOCIATION_RETAIN);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(button, NSSelectorFromString(@"setHidden:"), YES);
    KALog(@"account: hid a Settings menu button whose items all need account services");
}

static void KAInstallEmptyMenuButtonHiding(void) {
    Class cls = objc_getClass("NSPopUpButton");
    if (!cls) return;

    static IMP origMove, origSetHidden;
    KASwizzle(cls, NSSelectorFromString(@"viewDidMoveToWindow"), ^(id self) {
        ((void (*)(id, SEL))origMove)(self, NSSelectorFromString(@"viewDidMoveToWindow"));
        if (!KAGet(self, @"window")) return;
        __weak id weakButton = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            id button = weakButton;
            if (button && KAGet(button, @"window")) KAHideEmptyAccountMenuButton(button);
        });
    }, &origMove);
    KASwizzle(cls, NSSelectorFromString(@"setHidden:"), ^(id self, BOOL hidden) {
        if (objc_getAssociatedObject(self, &kEmptyAccountMenuButton)) hidden = YES;
        ((void (*)(id, SEL, BOOL))origSetHidden)(self, NSSelectorFromString(@"setHidden:"), hidden);
    }, &origSetHidden);
}

static void KAInstallAppSignOutBlock(void) {
    Class delegate = objc_getClass("_TtC3Arc11AppDelegate");
    if (!delegate) return;

    KASwizzle(delegate, KASignOutSEL(), ^(id self, id sender) {
        KALog(@"account: application sign-out ignored");
    }, NULL);

    static IMP origValidate;
    KASwizzle(delegate, NSSelectorFromString(@"validateMenuItem:"), ^BOOL(id self, id item) {
        if (KAConfigureMenuItem(item)) return NO;
        if (origValidate) return ((BOOL (*)(id, SEL, id))origValidate)(self, NSSelectorFromString(@"validateMenuItem:"), item);
        return YES;
    }, &origValidate);
}

static NSError *KAAccountOperationError(NSString *operation) {
    NSString *message = [NSString stringWithFormat:@"%@ needs Arc account services and is unavailable in an Arc Alive local session", operation];
    return [NSError errorWithDomain:@"ArcKeepAliveAccount" code:1 userInfo:@{NSLocalizedDescriptionKey : message}];
}

static void KARejectAccountOperation(NSString *operation, void (^done)(NSError *)) {
    KALog(@"account: %@ refused locally", operation);
    if (!done) return;
    NSError *err = KAAccountOperationError(operation);
    dispatch_async(dispatch_get_main_queue(), ^{
        done(err);
    });
}

static void KAInstallServerOperationBlocks(void) {
    Class user = objc_getClass("FIRUser");
    if (!user) return;

    KASwizzle(user, NSSelectorFromString(@"executeUserUpdateWithChanges:callback:"), ^(id self, id changes, void (^done)(NSError *)) {
        KARejectAccountOperation(@"profile update", done);
    }, NULL);
    KASwizzle(user, NSSelectorFromString(@"updateEmail:password:callback:"), ^(id self, NSString *email, NSString *password, void (^done)(NSError *)) {
        KARejectAccountOperation(@"email change", done);
    }, NULL);
    KASwizzle(user, NSSelectorFromString(@"updateEmail:completion:"), ^(id self, NSString *email, void (^done)(NSError *)) {
        KARejectAccountOperation(@"email change", done);
    }, NULL);
    KASwizzle(user, NSSelectorFromString(@"sendEmailVerificationBeforeUpdatingEmail:completion:"), ^(id self, NSString *email, void (^done)(NSError *)) {
        KARejectAccountOperation(@"email change", done);
    }, NULL);
    KASwizzle(user, NSSelectorFromString(@"sendEmailVerificationBeforeUpdatingEmail:actionCodeSettings:completion:"), ^(id self, NSString *email, id settings, void (^done)(NSError *)) {
        KARejectAccountOperation(@"email change", done);
    }, NULL);
    KASwizzle(user, NSSelectorFromString(@"updatePassword:completion:"), ^(id self, NSString *password, void (^done)(NSError *)) {
        KARejectAccountOperation(@"password change", done);
    }, NULL);
    KASwizzle(user, NSSelectorFromString(@"deleteWithCompletion:"), ^(id self, void (^done)(NSError *)) {
        KARejectAccountOperation(@"account deletion", done);
    }, NULL);
}

void KAInstallAccountControls(void) {
    if (![KAConfigValue(@"auth.mode") isEqual:@"local"]) return;
    KAInstallMenuHiding();
    KAInstallEmptyMenuButtonHiding();
    KAInstallAppSignOutBlock();
    KAInstallServerOperationBlocks();
}
