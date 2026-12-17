// Exercise page topology independently of the sample application's routes.
#import <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
typedef UIView View;
typedef UIStackView Stack;
#else
#import <AppKit/AppKit.h>
typedef NSView View;
typedef NSStackView Stack;
#endif
#include "burin_components.h"

@protocol Refresh
- (void)render;
@end

View *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));
static BurinElement tree[64];
static BurinLayout layouts[64];
const BurinLayout *burin_ui_layouts(void) { return layouts; }
// The solver itself is tested in Zig. This fixture checks the geometry passed
// through the host boundary and the resulting native control frames.
int burin_ui_distribute(const BurinLayout *children, float *sizes, uint32_t count, float available) {
    if (count == 3 && children[0].fixed && children[1].fixed && children[2].fixed) {
        for (unsigned i = 0; i < count; i++) sizes[i] = children[i].fixed;
        return 1;
    }
    if (count != 2 || !children[0].fixed || children[1].weight != 1) return 0;
    sizes[0] = children[0].fixed;
    if (available >= 0) sizes[1] = MAX(0, available - sizes[0]);
    return 1;
}

static uint32_t used;

const BurinElement *burin_ui_elements(uint32_t *count) {
    *count = used;
    return tree;
}
int burin_ui_password(uint32_t id) { (void)id; return 0; }
int burin_ui_edit(uint32_t id, const char *text, uint32_t len) {
    (void)id; (void)text; (void)len;
    return 0;
}
int burin_ui_activate(uint32_t id) { (void)id; return 0; }
const char *burin_ui_path(void) { return ""; }
const char *burin_ui_body(void) { return ""; }
void burin_ui_reset(void) {}

static void Push(uint32_t role, const char *text) {
    tree[used++] = (BurinElement){ .role = role, .text = text, .value = "", .font_size = 14, .weight = 400 };
}

static View *FindLabel(View *view, NSString *text) {
#if TARGET_OS_IOS
    if ([view isKindOfClass:UILabel.class] && [((UILabel *)view).text isEqual:text]) return view;
#else
    if ([view isKindOfClass:NSTextField.class] && [((NSTextField *)view).stringValue isEqual:text]) return view;
#endif
    for (View *child in view.subviews) {
        View *found = FindLabel(child, text);
        if (found) return found;
    }
    return nil;
}

enum Layout { Single, Siblings, Nested, Detached };
static BOOL Check(enum Layout layout) {
    used = 0;
    Push(BURIN_APP, "Example");
    Push(BURIN_TEXT, "Shell");
    Push(BURIN_PAGE, "First");
    if (layout == Siblings) {
        Push(BURIN_TEXT, "Sibling");
        Push(BURIN_END, "");
        Push(BURIN_PAGE, "Second");
    }
    if (layout == Nested) Push(BURIN_PAGE, "Inner");
    uint32_t changed = used;
    Push(BURIN_TEXT, "Before");
    if (layout == Nested) Push(BURIN_END, "");
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    View *host = BurinCreateComponentView(nil);
    View *shell = FindLabel(host, @"Shell");
    if (!shell || !FindLabel(host, @"Before")) return NO;
    [(id<Refresh>)host render];
    if (shell != FindLabel(host, @"Shell")) return NO;
    if (layout == Detached) {
        Stack *root = [host valueForKey:@"root"];
        View *page = root.arrangedSubviews.lastObject;
        if (!page) return NO;
        [root removeArrangedSubview:page];
        [page removeFromSuperview];
    }
    tree[changed].text = "After";
    [(id<Refresh>)host render];
    View *updated = FindLabel(host, @"Shell");
    if (!updated || (shell == updated) != (layout == Single)) return NO;
    if (layout == Siblings && !FindLabel(host, @"Sibling")) return NO;
    return FindLabel(host, @"After") && !FindLabel(host, @"Before");
}

#if TARGET_OS_IOS
typedef UIScrollView Scroll;
#else
typedef NSScrollView Scroll;
#endif

static Scroll *Pane(View *label) {
    for (View *v = label.superview; v; v = v.superview)
        if ([v isKindOfClass:[Scroll class]]) return (Scroll *)v;
    return nil;
}

static void Resize(View *host, CGFloat width, CGFloat height) {
    host.frame = CGRectMake(0, 0, width, height);
#if TARGET_OS_IOS
    [host layoutIfNeeded];
#else
    [host.window setContentSize:CGSizeMake(width, height)];
    [host layoutSubtreeIfNeeded];
#endif
}

static BOOL CheckTracks(void) {
    used = 0;
    Push(BURIN_APP, "Example");
    Push(BURIN_PAGE, "Current");
    Push(BURIN_ROW, "");
    tree[2].gap = 8;
    layouts[2] = (BurinLayout){ .arranged = 1, .viewport = 1, .collapse_below = 600 };
    for (int i = 0; i < 2; ++i) {
        Push(BURIN_COLUMN, "");
        layouts[used - 1] = (BurinLayout){ .arranged = 1, .scroll = 1, .tracked = 1,
            .scroll_id = i + 1, .fixed = i ? 0 : 180, .weight = i ? 1 : 0 };
        Push(BURIN_TEXT, i ? "Detail" : "Rail");
        for (int n = 0; n < 10; ++n) {
            Push(BURIN_TEXT, "Entry");
            tree[used - 1].min_height = 60;
        }
        Push(BURIN_END, "");
    }
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    View *host = BurinCreateComponentView(nil);
#if !TARGET_OS_IOS
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 900, 400) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = host;
#endif
    Resize(host, 900, 400);
    Scroll *left = Pane(FindLabel(host, @"Rail"));
    Scroll *right = Pane(FindLabel(host, @"Detail"));
    if (!left || left == right || left.frame.size.width != 180 || right.frame.size.width != 712 ||
        left.frame.size.height != 400 || right.frame.size.height != 400) return NO;
#if TARGET_OS_IOS
    left.contentOffset = CGPointMake(0, 80);
    if (left.contentSize.height < 600 || right.contentOffset.y || left.contentOffset.y != 80) return NO;
#else
    [left.contentView scrollToPoint:NSMakePoint(0, 80)];
    if (left.documentView.frame.size.height < 600 || right.contentView.bounds.origin.y ||
        left.contentView.bounds.origin.y != 80) return NO;
#endif
    Resize(host, 480, 400);
    if (left.frame.size.width != 480 || right.frame.size.width != 480 ||
        left.frame.size.height < 600 || right.superview.frame.origin.y < left.frame.size.height) return NO;
    Resize(host, 800, 360);
    if (right.frame.size.width != 612 || right.frame.size.height != 360 ||
        right != Pane(FindLabel(host, @"Detail"))) return NO;
    Resize(host, 800, 420);
    if (left.frame.size.height != 420 || right.frame.size.height != 420) return NO;
    // A replacement projection changed both a track and the order of the
    // scroll identities. Offset must follow the identity, not the old slot.
#if TARGET_OS_IOS
    left.contentOffset = CGPointMake(0, 50);
#else
    [left.contentView scrollToPoint:NSMakePoint(0, 50)];
#endif
    layouts[3].scroll_id = 2;
    layouts[16].scroll_id = 1;
    layouts[3].fixed = 196;
    [(id<Refresh>)host render];
    Resize(host, 800, 360);
    left = Pane(FindLabel(host, @"Rail"));
    right = Pane(FindLabel(host, @"Detail"));
    if (left.frame.size.width != 196) return NO;
#if TARGET_OS_IOS
    return !left.contentOffset.y && right.contentOffset.y == 50;
#else
    return !left.contentView.bounds.origin.y && right.contentView.bounds.origin.y == 50;
#endif
}

static BOOL CheckWrap(void) {
    used = 0;
    memset(layouts, 0, sizeof(layouts));
    Push(BURIN_APP, "Example");
    Push(BURIN_ROW, "");
    tree[1].gap = 8;
    layouts[1].arranged = 1;
    Push(BURIN_TEXT, "An intentionally long line that wraps onto several lines in a narrow container.");
    Push(BURIN_TEXT, "Second line");
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    View *host = BurinCreateComponentView(nil);
    Resize(host, 120, 200);
    View *a = FindLabel(host, @"An intentionally long line that wraps onto several lines in a narrow container.");
    View *b = FindLabel(host, @"Second line");
    if (!a || !b) return NO;
    CGRect first = [a convertRect:a.bounds toView:host];
    CGRect second = [b convertRect:b.bounds toView:host];
    return first.size.height > second.size.height && second.size.height > 0 &&
        !CGRectIntersectsRect(first, second) && first.origin.x == second.origin.x;
}

static CGPoint Offset(Scroll *pane) {
#if TARGET_OS_IOS
    return pane.contentOffset;
#else
    return pane.contentView.bounds.origin;
#endif
}

static void Move(Scroll *pane, CGPoint offset) {
#if TARGET_OS_IOS
    pane.contentOffset = offset;
#else
    [pane.contentView scrollToPoint:offset];
#endif
}

static BOOL CheckScrollRow(BOOL tracked) {
    used = 0;
    memset(layouts, 0, sizeof(layouts));
    Push(BURIN_APP, "Example");
    Push(BURIN_PAGE, "Shared title");
    tree[1].value = "/first";
    Push(BURIN_ROW, "");
    tree[2].gap = 8;
    tree[2].padding = 6;
    layouts[2] = (BurinLayout){ .arranged = 1, .scroll = 1, .height = 120, .scroll_id = tracked ? 11 : 0 };
    Push(BURIN_TEXT, "First long label spanning a substantial part of the row");
    Push(BURIN_TEXT, "Middle long label spanning another part of the row");
    Push(BURIN_TEXT, "Rightmost");
    tree[5].min_height = 360;
    if (tracked) for (int i = 3; i <= 5; i++) layouts[i] = (BurinLayout){ .tracked = 1, .fixed = 300 };
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    View *host = BurinCreateComponentView(nil);
#if !TARGET_OS_IOS
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 400, 300)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = host;
#endif
    Resize(host, 400, 300);
    View *right = FindLabel(host, @"Rightmost");
    Scroll *pane = Pane(right);
    if (!right || !pane || pane.frame.size.width != 400 || pane.frame.size.height != 120) return NO;
#if TARGET_OS_IOS
    CGSize extent = pane.contentSize;
    CGSize visible = pane.bounds.size;
#else
    if (!pane.hasHorizontalScroller) return NO;
    CGSize extent = pane.documentView.frame.size;
    CGSize visible = pane.contentSize;
#endif
    if ((tracked && extent.width != 928) || extent.width <= 500 || extent.height < 372) return NO;
    View *slot = right.superview;
    while ([slot.superview isKindOfClass:[Stack class]]) slot = slot.superview;
    if (slot.frame.origin.y != 6 || slot.frame.origin.x <= 400 || slot.frame.size.height < 360) return NO;
    if (fabs(CGRectGetMaxX(slot.frame) + 6 - extent.width) > 1) return NO;
    Move(pane, CGPointMake(extent.width - visible.width, 200));
    if (fabs(Offset(pane).x + visible.width - extent.width) > 1 || Offset(pane).y != 200) return NO;
    Move(pane, CGPointMake(75, 200));
    tree[5].text = "Updated";
    [(id<Refresh>)host render];
    Resize(host, 400, 300);
    Scroll *updated = Pane(FindLabel(host, @"Updated"));
    if (!updated || updated == pane || !CGPointEqualToPoint(Offset(updated), CGPointMake(75, 200))) return NO;
    tree[1].value = "/second";
    [(id<Refresh>)host render];
    Resize(host, 400, 300);
    Scroll *destination = Pane(FindLabel(host, @"Updated"));
    return destination && destination != updated && CGPointEqualToPoint(Offset(destination), CGPointZero);
}

int main(void) {
    @autoreleasepool {
#if !TARGET_OS_IOS
        [NSApplication sharedApplication];
#endif
        for (int i = Single; i <= Detached; ++i)
            if (!Check((enum Layout)i)) return i + 1;
        if (!CheckTracks()) return 5;
        if (!CheckWrap()) return 6;
        if (!CheckScrollRow(YES)) return 7;
        if (!CheckScrollRow(NO)) return 8;
        return 0;
    }
}
