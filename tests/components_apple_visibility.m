// Exercise viewport visibility bounds against the compiled examples/visibility.zig ABI.
#import <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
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
    [save sendActionsForControlEvents:UIControlEventTouchUpInside];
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

// The row and each visible side pane are arranged groups. Pre-order puts the
// row first; each visible pane is one slot and hidden panes leave no track.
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
        Groups(host).count == (NSUInteger)(1 + !!(visible & 1) + !!(visible & 2) + (visible == 1));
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
            if (!Submit(host) || ![body isEqual:@"workspace=main&draft=alpha&note=beta&action=save"]) return 42;
            Resize(host, 900 + 40 * cycle, 90);
            inspector = Field(host, @"Inspector");
            if (!Matches(host, 900 + 40 * cycle) || ![Text(inspector) isEqual:@"beta"]) return 43;
            if (focus && !Focused(inspector, NSMakeRange(4, 0))) return 44;
            if (!Submit(host) || ![body isEqual:@"workspace=main&draft=alpha&note=beta&action=save"]) return 45;
        }
        if (!Observed(host)) return 46;
    }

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
