// Exercise viewport visibility bounds against the compiled examples/visibility.zig ABI.
#import <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#import "ios_test_tap.h"
typedef UIView View;
typedef UIScrollView Scroll;
typedef UITextView Editor;
#else
#import <AppKit/AppKit.h>
typedef NSView View;
typedef NSScrollView Scroll;
typedef NSTextView Editor;
#endif
#include <math.h>
#include <stdio.h>
#include "burin_components.h"

View *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));

static NSString *body;
static NSString *const rejected = @"Could not save this edit.";
static NSString *const hidden = @"A hidden field has an edit that could not be saved. Widen the view to correct it.";
static unsigned rejections;

// Count rejection announcements made through the OS API. Every edit
// feedback message is both displayed and announced.
#if TARGET_OS_IOS
void UIAccessibilityPostNotification(UIAccessibilityNotifications name, id argument) {
    if (name == UIAccessibilityAnnouncementNotification && [argument isEqual:rejected]) ++rejections;
}
#else
void NSAccessibilityPostNotificationWithUserInfo(id element, NSAccessibilityNotificationName name,
    NSDictionary<NSAccessibilityNotificationUserInfoKey, id> *info) {
    (void)element;
    if ([name isEqual:NSAccessibilityAnnouncementRequestedNotification] &&
        [info[NSAccessibilityAnnouncementKey] isEqual:rejected]) ++rejections;
}
#endif

static BOOL Projected(uint32_t id) {
    uint32_t count = 0;
    const BurinElement *items = burin_ui_elements(&count);
    for (uint32_t i = 0; items && i < count; ++i)
        if (items[i].id == id) return YES;
    return NO;
}

static void Collect(View *view, Class kind, NSMutableArray *out) {
    if ([view isKindOfClass:kind]) [out addObject:view];
    for (View *child in view.subviews) Collect(child, kind, out);
}

static NSArray *All(View *host, Class kind) {
    NSMutableArray *out = [NSMutableArray array];
    Collect(host, kind, out);
    return out;
}

static Editor *Field(View *host, NSString *label) {
    Editor *hit = nil;
    for (Editor *field in All(host, [Editor class])) {
        NSString *name = field.accessibilityLabel;
        if (![name isEqual:label]) continue;
        if (hit) return nil; // A stale duplicate is a failure.
        hit = field;
    }
    return hit;
}

static id Button(View *host, NSString *title) {
#if TARGET_OS_IOS
    for (UIButton *button in All(host, UIButton.class))
        if ([button.configuration.attributedTitle.string isEqual:title]) return button;
#else
    for (NSButton *button in All(host, NSButton.class))
        if ([button.title isEqual:title]) return button;
#endif
    return nil;
}

static BOOL SetCompact(View *host, BOOL checked) {
#if TARGET_OS_IOS
    UISwitch *toggle = (UISwitch *)[host viewWithTag:5];
    if (![toggle isKindOfClass:UISwitch.class] || ![toggle.accessibilityLabel isEqual:@"Compact"] ||
        toggle.on == checked) return NO;
    toggle.on = checked;
    DispatchControlEvent(toggle, UIControlEventValueChanged);
    toggle = (UISwitch *)[host viewWithTag:5];
    if (![toggle isKindOfClass:UISwitch.class] || ![toggle.accessibilityLabel isEqual:@"Compact"] ||
        toggle.on != checked) return NO;
#else
    NSButton *toggle = Button(host, @"Compact");
    if (toggle.tag != 5 || toggle.state != (checked ? NSControlStateValueOff : NSControlStateValueOn)) return NO;
    [toggle performClick:nil];
    toggle = Button(host, @"Compact");
    if (toggle.tag != 5 || toggle.state != (checked ? NSControlStateValueOn : NSControlStateValueOff)) return NO;
#endif
    BurinChoice choice;
    return burin_ui_choice(5, &choice) && choice.kind == BURIN_CHECKBOX && choice.checked == (uint32_t)checked;
}

// Command rows carry plain titles rather than configurations.
static id Titled(View *host, NSString *prefix) {
#if TARGET_OS_IOS
    for (UIButton *button in All(host, UIButton.class))
        if ([[button titleForState:UIControlStateNormal] hasPrefix:prefix]) return button;
#else
    for (NSButton *button in All(host, NSButton.class))
        if ([button.title hasPrefix:prefix]) return button;
#endif
    return nil;
}

// Dispatch the native action, as a release does, even for a detached button.
static void Press(id button) {
#if TARGET_OS_IOS
    Tap(button);
#else
    NSButton *control = button;
    [NSApp sendAction:control.action to:control.target from:control];
#endif
}

static BOOL Shown(View *host, NSString *message) {
#if TARGET_OS_IOS
    for (UILabel *label in All(host, UILabel.class))
        if (!label.hidden && [label.text isEqual:message]) return YES;
#else
    for (NSTextField *label in All(host, NSTextField.class))
        if (!label.hidden && [label.stringValue isEqual:message]) return YES;
#endif
    return NO;
}

static BOOL Rejected(View *host) {
    return Shown(host, rejected);
}

static NSString *Text(Editor *field) {
#if TARGET_OS_IOS
    return field.text;
#else
    return field.string;
#endif
}

static void Type(Editor *field, NSString *text) {
#if TARGET_OS_IOS
    field.text = text;
    [field.delegate textViewDidChange:field];
#else
    field.string = text;
    [field didChangeText];
#endif
}

static BOOL Compose(Editor *field, NSString *text) {
#if TARGET_OS_IOS
    [field setMarkedText:text selectedRange:NSMakeRange(text.length, 0)];
    return field.markedTextRange != nil;
#else
    [field setMarkedText:text selectedRange:NSMakeRange(text.length, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
    return field.hasMarkedText;
#endif
}

static void Commit(View *host, Editor *field, NSString *text) {
    [field unmarkText];
    Type(field, text);
#if TARGET_OS_IOS
    [host layoutIfNeeded];
#else
    [host layoutSubtreeIfNeeded];
#endif
}

// Let deferred host work run, then lay out as a display pass would.
static void Settle(View *host) {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
#if TARGET_OS_IOS
    [host layoutIfNeeded];
#else
    [host layoutSubtreeIfNeeded];
#endif
}

static BOOL Focus(Editor *field, NSRange selection) {
#if TARGET_OS_IOS
    if (!field.window || ![field becomeFirstResponder]) return NO;
#else
    if (![field.window makeFirstResponder:field]) return NO;
#endif
    field.selectedRange = selection;
    return YES;
}

static BOOL Focused(Editor *field, NSRange selection) {
#if TARGET_OS_IOS
    if (!field.isFirstResponder) return NO;
#else
    if (field.window.firstResponder != field) return NO;
#endif
    return NSEqualRanges(field.selectedRange, selection);
}

static BOOL Submit(View *host) {
    body = nil;
    id save = Button(host, @"Save");
#if TARGET_OS_IOS
    Tap(save);
#else
    [save performClick:nil];
#endif
    return body != nil;
}

static void Resize(View *host, CGFloat width, CGFloat height) {
#if TARGET_OS_IOS
    host.frame = CGRectMake(0, 0, width, height);
    [host layoutIfNeeded];
#else
    [host.window setContentSize:CGSizeMake(width, height)];
    [host layoutSubtreeIfNeeded];
#endif
}

static CGFloat Offset(Scroll *scroll) {
#if TARGET_OS_IOS
    return scroll.contentOffset.y;
#else
    return scroll.contentView.bounds.origin.y;
#endif
}

static void ScrollTo(Scroll *scroll, CGFloat y) {
#if TARGET_OS_IOS
    scroll.contentOffset = CGPointMake(0, y);
#else
    [scroll.contentView scrollToPoint:NSMakePoint(0, y)];
    [scroll reflectScrolledClipView:scroll.contentView];
#endif
}

// The row, its draft column and each visible side pane use flow layout.
// The row comes first. Each visible pane occupies one slot.
static NSArray *Groups(View *host) {
    return All(host, NSClassFromString(@"BurinFlow"));
}

static NSUInteger Tracks(View *host) {
    return [[Groups(host).firstObject subviews] count];
}

static BOOL Observed(View *host) {
    Scroll *viewport = All(host, NSClassFromString(@"BurinViewport")).firstObject;
    NSArray *live = [[viewport valueForKey:@"groups"] allObjects];
    return [[NSSet setWithArray:live] isEqual:[NSSet setWithArray:Groups(host)]];
}

static unsigned Visible(CGFloat width) {
    return (width >= 600) | (width >= 900) << 1;
}

static BOOL Matches(View *host, CGFloat width) {
    unsigned visible = Visible(width);
    return !!Button(host, @"Sidebar") == !!(visible & 1) && !!Field(host, @"Inspector") == !!(visible & 2) &&
        Field(host, @"Draft") && Button(host, @"Save") &&
        Tracks(host) == (NSUInteger)(1 + !!(visible & 1) + !!(visible & 2)) &&
        Groups(host).count == (NSUInteger)(2 + !!(visible & 1) + !!(visible & 2) + (visible == 1));
}

static int Check(void) {
    // Without a width every bound is open, and rejected widths change nothing.
    if (!Projected(1) || !Projected(3)) return 10;
    if (burin_ui_set_viewport_width(0) || burin_ui_set_viewport_width(-1) || burin_ui_set_viewport_width(NAN) ||
        burin_ui_set_viewport_width(INFINITY) || !Projected(1) || !Projected(3)) return 11;
    if (!burin_ui_set_viewport_width(1000) || Projected(5) || burin_ui_set_viewport_width(950)) return 12;
    if (!burin_ui_set_viewport_width(899) || Projected(3) || !Projected(1)) return 13;
    if (burin_ui_set_viewport_width(600) || !burin_ui_set_viewport_width(599) || Projected(1)) return 14;
    if (!burin_ui_set_viewport_width(900) || !Projected(1) || !Projected(3)) return 15;

    View *host = BurinCreateComponentView(^(int kind, NSString *path, NSString *data) {
        (void)path;
        if (kind == 3) body = data;
    });
#if !TARGET_OS_IOS
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 700, 90)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = host;
#endif
    // Mounting adopts the usable width before the mounted projection is trusted.
    Resize(host, 700, 90);
    if (!Matches(host, 700)) return 20;
    Editor *draft = Field(host, @"Draft");
    Type(draft, @"alpha");
    BOOL focus = Focus(draft, NSMakeRange(2, 1));
#if !TARGET_OS_IOS
    if (!focus) return 21;
#endif
    if (!Submit(host) || ![body isEqual:@"workspace=main&draft=alpha&note=&action=save"]) return 22;

    // Seeded replay straddling both bounds. Only a transition replaces controls.
    uint32_t seed = 0x2400u;
    const CGFloat edges[] = { 599, 600, 601, 899, 900, 901 };
    CGFloat width = 700;
    for (int step = 0; step < 240; ++step) {
        @autoreleasepool {
            seed = seed * 1664525u + 1013904223u;
            CGFloat next = (seed >> 28) < 6 ? edges[seed >> 28] : 320 + (seed >> 8) % 1081;
            Editor *before = Field(host, @"Draft");
            Resize(host, next, 90);
            Editor *after = Field(host, @"Draft");
            if (!Matches(host, next)) return 30;
            if ((before == after) != (Visible(width) == Visible(next))) return 31;
            if (![Text(after) isEqual:@"alpha"]) return 32;
            if (focus && !Focused(after, NSMakeRange(2, 1))) return 33;
            if (Rejected(host) || rejections) return 35;
            width = next;
        }
        // Replaced groups must not stay registered for viewport resizes.
        if (!Observed(host)) return 34;
    }

    // A hidden focused editor regains focus and its draft on the next grow.
    Resize(host, 1000, 90);
    Editor *inspector = Field(host, @"Inspector");
    Type(inspector, @"beta");
    if (focus && !Focus(inspector, NSMakeRange(4, 0))) return 40;
    for (int cycle = 0; cycle < 4; ++cycle) {
        @autoreleasepool {
            Resize(host, 700 - 60 * cycle, 90);
            if (!Matches(host, 700 - 60 * cycle) || Field(host, @"Inspector")) return 41;
            if (Rejected(host) || rejections) return 47;
            if (!Submit(host) || ![body isEqual:@"workspace=main&draft=alpha&note=beta&action=save"]) return 42;
            Resize(host, 900 + 40 * cycle, 90);
            inspector = Field(host, @"Inspector");
            if (!Matches(host, 900 + 40 * cycle) || ![Text(inspector) isEqual:@"beta"]) return 43;
            if (focus && !Focused(inspector, NSMakeRange(4, 0))) return 44;
            if (!Submit(host) || ![body isEqual:@"workspace=main&draft=alpha&note=beta&action=save"]) return 45;
        }
        if (!Observed(host)) return 46;
    }

    // Hiding a healthy editor at the exact bound is not a rejected edit.
    Resize(host, 900, 90);
    inspector = Field(host, @"Inspector");
    Type(inspector, @"gamma");
    Resize(host, 899, 90);
    if (!Matches(host, 899) || Rejected(host) || rejections) return 48;
    if (!Submit(host) || ![body isEqual:@"workspace=main&draft=alpha&note=gamma&action=save"]) return 49;

    // A rejected draft stays rejected across a transition without a new
    // announcement, and still blocks submission.
    Resize(host, 1000, 90);
    Type(Field(host, @"Draft"), @"x\ny");
    if (!Rejected(host) || rejections != 1) return 55;
    Resize(host, 899, 90);
    if (!Matches(host, 899) || ![Text(Field(host, @"Draft")) isEqual:@"x\ny"] || !Rejected(host) ||
        rejections != 1) return 56;
    if (Submit(host) || rejections != 2) return 57;
    Type(Field(host, @"Draft"), @"alpha");
    if (Rejected(host)) return 58;

    // A refused draft whose editor leaves the viewport waits for it by field
    // ID. Meanwhile a submit that serializes it explains why it cannot send
    // the accepted value, while other edits and choices stay available.
    Resize(host, 1000, 90);
    Type(Field(host, @"Inspector"), @"x\ny");
    if (!Rejected(host) || rejections != 3) return 75;
    if (focus && !Focus(Field(host, @"Inspector"), NSMakeRange(1, 1))) return 86;
    Resize(host, 700, 90);
    if (!Matches(host, 700) || Field(host, @"Inspector") || rejections != 3) return 76;
    Type(Field(host, @"Draft"), @"alpha");
    if (!SetCompact(host, YES)) return 77;
    if (!SetCompact(host, NO)) return 85;
    if (Submit(host) || !Shown(host, hidden) || rejections != 3) return 78;
    // A link back to the same page keeps the page and its refused draft.
    Press(Button(host, @"Sidebar"));
    if (!Matches(host, 700) || Submit(host) || !Shown(host, hidden)) return 83;
    Resize(host, 1000, 90);
    inspector = Field(host, @"Inspector");
    if (!Matches(host, 1000) || ![Text(inspector) isEqual:@"x\ny"] || !Rejected(host) || rejections != 3) return 79;
    if (focus && !Focused(inspector, NSMakeRange(1, 1))) return 87;
    if (Submit(host) || rejections != 4) return 80;
    Type(inspector, @"gamma");
    if (Rejected(host) || Shown(host, hidden)) return 81;
    if (!Submit(host) || ![body isEqual:@"workspace=main&draft=alpha&note=gamma&action=save"]) return 82;
    // Once corrected, hiding the editor blocks nothing.
    Resize(host, 700, 90);
    if (!Submit(host) || ![body isEqual:@"workspace=main&draft=alpha&note=gamma&action=save"]) return 84;
    rejections = 0;

    // Composition keeps its editor mounted. The commit is saved before the
    // pending bounds hide it, so no transient rejection is shown.
    Resize(host, 1000, 90);
    inspector = Field(host, @"Inspector");
    if (focus && Focus(inspector, NSMakeRange(5, 0)) && Compose(inspector, @"de")) {
        Resize(host, 700, 90);
        if (Field(host, @"Inspector") != inspector || Rejected(host) || rejections) return 60;
        Commit(host, inspector, @"delta");
        if (!Matches(host, 700) || Field(host, @"Inspector") || Rejected(host) || rejections) return 61;
        if (!Submit(host) || ![body isEqual:@"workspace=main&draft=alpha&note=delta&action=save"]) return 62;
    }

    // Composition can end on the characters it already shows, with no edit.
    // The pending bounds still follow, after those characters are saved.
    Resize(host, 1000, 90);
    inspector = Field(host, @"Inspector");
    if (focus && Focus(inspector, NSMakeRange(5, 0)) && Compose(inspector, @"s")) {
        Resize(host, 700, 90);
        if (Field(host, @"Inspector") != inspector || burin_ui_viewport_width() != 1000) return 63;
        [inspector unmarkText];
        Settle(host);
        if (!Matches(host, 700) || Field(host, @"Inspector") || Rejected(host) || rejections) return 64;
        if (!Submit(host) || ![body isEqual:@"workspace=main&draft=alpha&note=deltas&action=save"]) return 65;
    }

    // A press begun on the first palette result must not choose the command
    // that replaces it after a width change filters that result out.
    // The app places the palette button in flow like any other submit, so it
    // is reacquired from the remounted page rather than the command surface.
    Resize(host, 700, 90);
    View *surface = [host valueForKey:@"commands"];
    id launch = Button(host, @"Commands");
    if (!Projected(6) || !launch || [launch tag] != 6) return 69;
    for (View *parent = [launch superview]; parent; parent = parent.superview)
        if (parent == surface) return 69;
    Press(launch);
    id pressed = Titled(surface, @"Toggle compact");
    if (burin_ui_command_get(1, 0) != 1 || burin_ui_command_get(2, 0) != 2 || !pressed ||
        [pressed tag] != 10 || burin_ui_command_get(15, 0) != 10) return 70;
    Resize(host, 1000, 90);
    id replacement = Titled(surface, @"Draft options");
    if (burin_ui_command_get(1, 0) != 1 || burin_ui_command_get(2, 0) != 1 || !replacement ||
        replacement == pressed || [replacement tag] != 11 || burin_ui_command_get(15, 0) != 11) return 71;
    Press(pressed);
    if (burin_ui_command_get(1, 0) != 1 || burin_ui_command_get(2, 0) != 1) return 72;
    Press(replacement);
    if (burin_ui_command_get(1, 0) != 2) return 73;
    Press(Titled(surface, @"Close"));
    if (burin_ui_command_get(1, 0)) return 74;

    // The outer offset survives a transition while the content still scrolls.
    Resize(host, 1000, 148);
    Scroll *outer = All(host, NSClassFromString(@"BurinViewport")).firstObject;
    ScrollTo(outer, 12);
    CGFloat offset = Offset(outer);
    if (offset < 1) return 50;
    Resize(host, 650, 148);
    if (!Matches(host, 650) || fabs(Offset(outer) - offset) > 0.5) return 51;
    return 0;
}

int main(void) {
    @autoreleasepool {
#if !TARGET_OS_IOS
        [NSApplication sharedApplication];
#endif
        int failure = Check();
        if (failure) fprintf(stderr, "visibility check %d failed\n", failure);
        else puts("Viewport visibility and retained edits passed");
        return failure;
    }
}
