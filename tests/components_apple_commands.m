// Link the same Zig command example used by the browser and other native hosts.
#import <AppKit/AppKit.h>
#include "burin_components.h"

// An embedding responder may consume keys before they reach NSWindow.
@interface EmbeddingResponder : NSResponder
@property(nonatomic) NSUInteger forwarded;
@end
@implementation EmbeddingResponder
- (void)keyDown:(NSEvent *)event {
    (void)event;
    self.forwarded++;
}
@end

// Capture calls made by the host to the OS announcement API. Selection
// announcements remain distinct from the fixture's Saved notifications.
static unsigned noticeAnnouncements;
static NSInteger lastPriority;
void NSAccessibilityPostNotificationWithUserInfo(id element, NSAccessibilityNotificationName name,
    NSDictionary<NSAccessibilityNotificationUserInfoKey, id> *info) {
    (void)element;
    if ([name isEqual:NSAccessibilityAnnouncementRequestedNotification] &&
        [info[NSAccessibilityAnnouncementKey] isEqual:@"Saved"]) {
        ++noticeAnnouncements;
        lastPriority = [info[NSAccessibilityPriorityKey] integerValue];
    }
}

NSView *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));
@protocol Activation
- (void)activateControl:(uint32_t)identity;
@end

static NSButton *Button(NSView *view, NSString *title) {
    if ([view isKindOfClass:NSButton.class] && [((NSButton *)view).title hasPrefix:title])
        return (NSButton *)view;
    for (NSView *child in view.subviews) {
        NSButton *button = Button(child, title);
        if (button) return button;
    }
    return nil;
}

static BOOL HasText(NSView *view, NSString *text) {
    if (!view || view.hidden) return NO;
    if ([view isKindOfClass:NSTextField.class] && [((NSTextField *)view).stringValue isEqual:text]) return YES;
    for (NSView *child in view.subviews) if (HasText(child, text)) return YES;
    return NO;
}

static NSView *Control(NSView *view, NSInteger identity) {
    if (view.tag == identity) return view;
    for (NSView *child in view.subviews) {
        NSView *found = Control(child, identity);
        if (found) return found;
    }
    return nil;
}

// The opener is an ordinary authored control, recreated by rebuilds. Exactly
// one must exist on each page, with no host-inserted launcher beside it.
static NSButton *Launcher(NSView *host, NSInteger identity) {
    NSView *control = Control(host, identity);
    NSButton *button = [control isKindOfClass:NSButton.class] ? (NSButton *)control : nil;
    return [button.title isEqual:@"Commands"] && Button(host, @"Commands") == button ? button : nil;
}

static BOOL Archive(void) {
    uint32_t count = 0;
    const BurinElement *items = burin_ui_elements(&count);
    for (uint32_t i = 0; i < count; ++i)
        if (items[i].role == BURIN_PAGE) return !strcmp(items[i].value, "/archive.html");
    return NO;
}

static NSEvent *Key(NSWindow *window, unsigned short code, NSString *characters) {
    return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0
        timestamp:0 windowNumber:window.windowNumber context:nil characters:characters
        charactersIgnoringModifiers:characters isARepeat:NO keyCode:code];
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 600, 500)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        NSView *host = BurinCreateComponentView(nil);
        window.contentView = host;
        [host layoutSubtreeIfNeeded];
        if (!Launcher(host, 4) || Archive() || Button([host valueForKey:@"commands"], @"Commands")) return 1;
        [Launcher(host, 4) performClick:nil];
        [host layoutSubtreeIfNeeded];
        NSView *surface = [host valueForKey:@"commands"];
#ifdef BURIN_KEY_COMMANDS
        // Use commands-keys.zig: Show details has Send notice, Unavailable,
        // Second notice. Send notice binds Ctrl+Shift+1.
        [Button(surface, @"Show details") performClick:nil];
        NSButton *firstAction = Button(surface, @"Send notice");
        NSButton *second = Button(surface, @"Second notice");
        if (!firstAction || !second || window.firstResponder != firstAction) return 60;
        [window sendEvent:Key(window, 125, [NSString stringWithFormat:@"%C", (unichar)NSDownArrowFunctionKey])];
        if (burin_ui_command_get(3, 0) != 2 || window.firstResponder != second) return 61;
        // The CI window cannot become key in a headless login. Verify the
        // native action on the actual responder that a Space press targets.
        [(NSButton *)window.firstResponder performClick:nil];
        if (burin_ui_command_get(1, 0) || strcmp(burin_ui_command_text(4, 0), "Second")) return 62;
        NSEvent *digit = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
            modifierFlags:NSEventModifierFlagControl | NSEventModifierFlagShift
            timestamp:0 windowNumber:window.windowNumber context:nil characters:@"!"
            charactersIgnoringModifiers:@"!" isARepeat:NO keyCode:18];
        if (![host performKeyEquivalent:digit] || strcmp(burin_ui_command_text(4, 0), "Saved") ||
            noticeAnnouncements != 1) return 63;
        return 0;
#endif
#ifdef BURIN_DISABLED_COMMANDS
        // Build this fixture with Show details pointing only at Unavailable.
        [Button(surface, @"Show details") performClick:nil];
        NSButton *unavailable = Button(surface, @"Unavailable");
        NSButton *close = Button(surface, @"Close");
        if (burin_ui_command_get(1, 0) != 2 || !unavailable || unavailable.enabled ||
            unavailable.accessibilitySelected || unavailable.bezelColor ||
            !close || window.firstResponder != close) return 30;
        [window sendEvent:Key(window, 125, [NSString stringWithFormat:@"%C", (unichar)NSDownArrowFunctionKey])];
        [window sendEvent:Key(window, 126, [NSString stringWithFormat:@"%C", (unichar)NSUpArrowFunctionKey])];
        if (unavailable.accessibilitySelected || unavailable.bezelColor ||
            window.firstResponder != close || burin_ui_command_get(5, 0)) return 31;
        [window sendEvent:Key(window, 53, @"\033")];
        if (burin_ui_command_get(1, 0) || window.firstResponder != Launcher(host, 4)) return 32;
        return 0;
#endif
        NSButton *disabled = Button(surface, @"Unavailable");
        if (!disabled || disabled.enabled || burin_ui_command_get(2, 0) != 4) return 2;
        // Exercise AppKit's normal dispatch with a command button as responder.
        // Calling performKeyEquivalent: directly would bypass this path.
        NSButton *archive = Button(surface, @"Open archive");
        if (![window makeFirstResponder:archive] || window.firstResponder != archive ||
            burin_ui_command_get(3, 0) != 0) return 20;
        NSEvent *down = Key(window, 125, [NSString stringWithFormat:@"%C", (unichar)NSDownArrowFunctionKey]);
        NSEvent *up = Key(window, 126, [NSString stringWithFormat:@"%C", (unichar)NSUpArrowFunctionKey]);
        NSEvent *escape = Key(window, 53, @"\033");
        NSEvent *enter = Key(window, 36, @"\r");
        [window sendEvent:down];
        if (burin_ui_command_get(3, 0) != 1) return 21;
        [window sendEvent:up];
        if (burin_ui_command_get(3, 0) != 0) return 22;
        NSEvent *unbound = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
            modifierFlags:NSEventModifierFlagCommand timestamp:0 windowNumber:window.windowNumber context:nil
            characters:@"q" charactersIgnoringModifiers:@"q" isARepeat:NO keyCode:12];
        if ([host performKeyEquivalent:unbound] || burin_ui_command_get(1, 0) != 1 ||
            burin_ui_command_get(3, 0) != 0 || burin_ui_command_get(5, 0)) return 33;
        // Embedders may deliver keyDown: directly to the first responder.
        if (![window makeFirstResponder:archive] || window.firstResponder != archive ||
            burin_ui_command_get(3, 0) != 0) return 29;
        EmbeddingResponder *embedding = [EmbeddingResponder new];
        NSResponder *next = host.nextResponder;
        host.nextResponder = embedding;
        [archive keyDown:down];
        if (burin_ui_command_get(3, 0) != 1 || embedding.forwarded) return 86;
        [host keyDown:up];
        if (burin_ui_command_get(3, 0) != 0 || embedding.forwarded) return 87;
        [host keyDown:unbound];
        if (embedding.forwarded != 1) return 88;
        host.nextResponder = next;
        [archive keyDown:down];
        if (burin_ui_command_get(3, 0) != 1 || window.firstResponder != archive) return 23;
        [window.firstResponder keyDown:down];
        if (burin_ui_command_get(3, 0) != 2 || window.firstResponder != archive) return 34;
        [window.firstResponder keyDown:up];
        if (burin_ui_command_get(3, 0) != 1 || window.firstResponder != archive) return 35;
        [window sendEvent:enter];
        if (burin_ui_command_get(1, 0) != 2 || Archive()) return 24;
        if (![window.firstResponder isKindOfClass:NSButton.class]) return 25;
        // This fixture has one popover action. Arrows must preserve its
        // selection, Return must activate once, and Escape must close it.
        [window sendEvent:down];
        [window sendEvent:up];
        if (burin_ui_command_get(1, 0) != 2 || burin_ui_command_get(3, 0) != 0 ||
            burin_ui_command_get(5, 0)) return 26;
        [window sendEvent:escape];
        if (burin_ui_command_get(1, 0) || window.firstResponder != Launcher(host, 4)) return 27;
        [Launcher(host, 4) performClick:nil];
        [Button(surface, @"Show details") performClick:nil];
        [host layoutSubtreeIfNeeded];
        if (!HasText(surface, @"Details") || !HasText(surface, @"Saved locally.")) return 3;
        [window sendEvent:enter];
        if (!HasText(surface, @"Saved") || !burin_ui_command_get(5, 0)) return 4;
        uint32_t first = burin_ui_command_get(5, 0);
        if (first != 1 || burin_ui_command_get(1, 0)) return 28;
        if (noticeAnnouncements != 1 || lastPriority != NSAccessibilityPriorityMedium) return 40;
        NSButton *previousDismiss = [surface valueForKey:@"closeToast"];
        uint32_t lifetime = burin_ui_command_get(8, 0);
        [NSThread sleepForTimeInterval:0.15];
        [Launcher(host, 4) performClick:nil];
        [Button(surface, @"Send notice") performClick:nil];
        if (burin_ui_command_get(5, 0) == first || burin_ui_command_get(8, 0) != lifetime) return 10;
        uint32_t announced = burin_ui_command_get(11, 0);
        if (announced == first || noticeAnnouncements != 2) return 41;
        [NSApp sendAction:previousDismiss.action to:previousDismiss.target from:previousDismiss];
        if (burin_ui_command_get(5, 0) != announced) return 45;
        [NSThread sleepForTimeInterval:0.15];
        [(NSButton *)[surface valueForKey:@"closeToast"] performClick:nil];
        if (burin_ui_command_get(5, 0) != first || burin_ui_command_get(8, 0) > lifetime - 300) return 11;
        if (noticeAnnouncements != 2) return 42;
        // Leave the close button targeting a notice already removed from the model.
        [Launcher(host, 4) performClick:nil];
        [Button(surface, @"Send notice") performClick:nil];
        announced = burin_ui_command_get(11, 0);
        if (!burin_ui_command_event(7, 0, NULL, 0)) return 13;
        [(NSButton *)[surface valueForKey:@"closeToast"] performClick:nil];
        if (burin_ui_command_get(5, 0) != first) return 14;
        NSTimer *early = [surface valueForKey:@"expiry"];
        [early fire];
        if (burin_ui_command_get(5, 0) != first || early == [surface valueForKey:@"expiry"]) return 12;
        // Constrain the viewport so the action is well below the description.
        // A redundant refresh must not cancel the pending opening reveal.
        [window setContentSize:NSMakeSize(240, 102)];
        [Launcher(host, 4) performClick:nil];
        [Button(surface, @"Show details") performClick:nil];
        [surface performSelector:@selector(refresh)];
        [host layoutSubtreeIfNeeded];
        NSScrollView *panel = [surface valueForKey:@"panel"];
        NSButton *item = Button(surface, @"Send notice");
        if (!item || panel.contentView.bounds.origin.y < 1) return 72;
        [panel.contentView scrollToPoint:NSZeroPoint];
        [panel reflectScrolledClipView:panel.contentView];
        if (NSIntersectsRect(panel.documentVisibleRect, item.frame)) return 73;
        [NSThread sleepForTimeInterval:burin_ui_command_get(8, 0) / 1000.0 + 0.05];
        [(NSTimer *)[surface valueForKey:@"expiry"] fire];
        if (HasText(surface, @"Saved") || burin_ui_command_get(5, 0)) return 5;
        if (noticeAnnouncements != 3) return 43;
        [host layoutSubtreeIfNeeded];
        if (burin_ui_command_get(1, 0) != 2 || panel.contentView.bounds.origin.y > 0.5 ||
            NSIntersectsRect(panel.documentVisibleRect, item.frame)) return 74;
        [window sendEvent:escape];
        [window setContentSize:NSMakeSize(600, 500)];
        [host layoutSubtreeIfNeeded];

        // A shortcut must report the actual native focus before Zig captures
        // its opener, even if Zig still remembers a different control.
        NSView *inbox = Control(host, 1), *note = Control(host, 3);
        if (!inbox || !note || !burin_ui_command_event(9, 2, NULL, 0) ||
            ![window makeFirstResponder:inbox] || window.firstResponder != inbox) return 44;
        NSEvent *palette = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint
            modifierFlags:NSEventModifierFlagCommand timestamp:0 windowNumber:window.windowNumber context:nil
            characters:@"k" charactersIgnoringModifiers:@"k" isARepeat:NO keyCode:40];
        if (![host performKeyEquivalent:palette] || burin_ui_command_get(9, 0) != 1 ||
            burin_ui_command_get(1, 0) != 1) return 45;
        [window sendEvent:escape];
        if (window.firstResponder != inbox) return 46;
        // For externally opened overlays the native opener can still differ
        // from the ABI opener. Restore the live native control first.
        if (![window makeFirstResponder:note] || window.firstResponder != note ||
            !burin_ui_command_event(1, 2, NULL, 0)) return 47;
        [surface performSelector:@selector(refresh)];
        if (burin_ui_command_get(9, 0) != 2) return 48;
        [window sendEvent:escape];
        if (window.firstResponder != note) return 49;

        [Launcher(host, 4) performClick:nil];
        NSSearchField *search = [surface valueForKey:@"search"];
        if (!search.currentEditor || window.firstResponder != search.currentEditor) return 6;
        [search.currentEditor insertText:@"archive"];
        if (burin_ui_command_get(2, 0) != 1 || !Button(surface, @"Open archive")) return 7;
        [window sendEvent:enter];
        if (!Archive() || burin_ui_command_get(1, 0) || !surface.hidden) return 8;
        if (!Launcher(host, 5) || Control(host, 4)) return 9;

        // Navigation clears command state and restarts announcement IDs. A
        // reused insertion ID must still reach the OS announcement API.
        [Button(host, @"Inbox") performClick:nil];
        [Launcher(host, 4) performClick:nil];
        [Button(surface, @"Send notice") performClick:nil];
        if (burin_ui_command_get(11, 0) != 1 || noticeAnnouncements != 4) return 50;
        [Button(host, @"Archive") performClick:nil];
        if (burin_ui_command_get(11, 0)) return 51;
        [Button(host, @"Inbox") performClick:nil];
        [Launcher(host, 4) performClick:nil];
        [Button(surface, @"Send notice") performClick:nil];
        if (burin_ui_command_get(11, 0) != 1 || noticeAnnouncements != 5) return 52;

        // A press begun on the first result before filtering must not choose
        // the command that replaces it at the same index.
        [(NSButton *)[surface valueForKey:@"closeToast"] performClick:nil];
        [Launcher(host, 4) performClick:nil];
        NSButton *pressed = Button(surface, @"Open archive");
        if (burin_ui_command_get(1, 0) != 1 || !pressed || burin_ui_command_get(3, 0) != 0 ||
            !search.currentEditor || window.firstResponder != search.currentEditor) return 53;
        [search.currentEditor insertText:@"notice"];
        if (burin_ui_command_get(2, 0) != 1 || strcmp(burin_ui_command_text(2, 0), "Send notice")) return 54;
        NSButton *replacement = Button(surface, @"Send notice");
        if (!replacement || replacement == pressed || pressed.superview) return 55;
        [NSApp sendAction:pressed.action to:pressed.target from:pressed];
        if (burin_ui_command_get(1, 0) != 1 || burin_ui_command_get(5, 0) || Archive() ||
            noticeAnnouncements != 5) return 56;
        [NSApp sendAction:replacement.action to:replacement.target from:replacement];
        if (burin_ui_command_get(1, 0) || !burin_ui_command_get(5, 0) || noticeAnnouncements != 6) return 57;

        // A refused draft blocks navigation, links and command targets, but
        // the app-placed palette button still opens and returns focus.
        NSTextView *draft = (NSTextView *)Control(host, 3);
        NSString *overlong = [@"" stringByPaddingToLength:4097 withString:@"x" startingAtIndex:0];
        if (![draft isKindOfClass:NSTextView.class] || ![window makeFirstResponder:draft]) return 90;
        [draft insertText:overlong replacementRange:NSMakeRange(0, draft.string.length)];
        draft.selectedRange = NSMakeRange(5, 7);
        if (!HasText(host, @"Could not save this edit.")) return 91;
        [Button(host, @"Archive") performClick:nil];
        if (Archive() || ![draft.string isEqual:overlong] || !HasText(host, @"Could not save this edit.")) return 92;
        [Launcher(host, 4) performClick:nil];
        if (burin_ui_command_get(1, 0) != 1 || burin_ui_command_get(9, 0) != 4 || Control(host, 3) != draft ||
            ![draft.string isEqual:overlong] || !NSEqualRanges(draft.selectedRange, NSMakeRange(5, 7)) ||
            !HasText(host, @"Could not save this edit.")) return 93;
        [Button(surface, @"Open archive") performClick:nil];
        if (Archive() || Control(host, 3) != draft || ![draft.string isEqual:overlong] ||
            !HasText(host, @"Could not save this edit.")) return 94;
        [Launcher(host, 4) performClick:nil];
        [window sendEvent:escape];
        if (burin_ui_command_get(1, 0) || window.firstResponder != Launcher(host, 4) ||
            ![draft.string isEqual:overlong]) return 95;
        // Live composition belongs to the editor, so even the palette waits.
        if (![window makeFirstResponder:draft]) return 96;
        [draft setMarkedText:@"k" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
        if (!draft.hasMarkedText) return 100;
        [Launcher(host, 4) performClick:nil];
        if (burin_ui_command_get(1, 0) || !HasText(host, @"Finish composing text first.")) return 97;
        [draft unmarkText];
        [draft insertText:@"ok" replacementRange:NSMakeRange(0, draft.string.length)];
        [Button(host, @"Archive") performClick:nil];
        if (!Archive()) return 98;
        // The previous page's palette ID is stale here and opens nothing.
        [(id<Activation>)host activateControl:4];
        if (burin_ui_command_get(1, 0) || Control(host, 4) || !HasText(host, @"Invalid action.")) return 99;
        return 0;
    }
}
