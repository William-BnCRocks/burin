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
#include <math.h>
#include <stdlib.h>
#include "burin_components.h"
#import "../hosts/apple_component_fonts.h"

@protocol Refresh
- (void)render;
- (void)activateControl:(uint32_t)identity;
@end

View *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));
static BurinElement tree[64];
static BurinLayout layouts[64];
const BurinLayout *burin_ui_layouts(void) { return layouts; }
static float viewportWidth;
int burin_ui_set_viewport_width(float width) {
    if (width > 0 && isfinite(width)) viewportWidth = width;
    return 0; // The fixture has the same elements at every width.
}
float burin_ui_viewport_width(void) { return viewportWidth; }
static uint16_t maxWidth;
uint16_t burin_ui_max_width(void) { return maxWidth; }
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
static const char *shellFamily = "Courier New";
const char *burin_ui_font_family(const BurinElement *element) {
    return element == &tree[1] && element->role == BURIN_TEXT ? shellFamily : NULL;
}

const BurinElement *burin_ui_elements(uint32_t *count) {
    *count = used;
    return tree;
}
static BOOL Projected(uint32_t id);
static BOOL checked;
int burin_ui_choice(uint32_t id, BurinChoice *out) {
    if (!out) return 0;
    *out = (BurinChoice){0};
    if (id != 93 || !Projected(id)) return 0;
    *out = (BurinChoice){.kind = BURIN_CHECKBOX, .checked = checked, .selected = UINT32_MAX,
        .label = "Notify", .label_len = sizeof("Notify") - 1};
    return 1;
}
const char *burin_ui_option_label(uint32_t id, uint32_t index, size_t *length) {
    (void)id;
    (void)index;
    if (length) *length = 0;
    return NULL;
}
int burin_ui_select(uint32_t id, uint32_t index) {
    (void)id;
    (void)index;
    return 0;
}
int burin_ui_password(uint32_t id) { (void)id; return 0; }
// Drafts over eight bytes are refused, as an overlong value would be. The
// note with ID 3 keeps its last accepted value.
static char noteValue[9];
static uint64_t noteOwner;
static BOOL replaceNote;
uint64_t burin_ui_owner(uint32_t id) {
    if (!id) abort();
    return id == 3 ? noteOwner : 0;
}
int burin_ui_edit(uint32_t id, const char *text, uint32_t len) {
    if (len > 8) return 0;
    if (id == 3) {
        if (len) memcpy(noteValue, text, len);
        noteValue[len] = 0;
    }
    return 1;
}
static uint32_t enabled, mode, selected, sequence, opener, activated, calls;
static NSString *query;
static BOOL Projected(uint32_t id) {
    for (uint32_t i = 0; id && i < used; ++i) if (tree[i].id == id) return YES;
    return NO;
}
static BOOL expanded;
int burin_ui_disclosure_state(uint32_t id) {
    return id == 91 && Projected(id) ? expanded : -1;
}
// Only the ID marks the palette button. Label and role are never consulted.
static uint32_t paletteButton = 78;
int burin_ui_submits_editor(uint32_t submit_id, uint32_t editor_id) {
    (void)submit_id;
    (void)editor_id;
    return 0;
}
int burin_ui_activate(uint32_t id) {
    ++calls;
    if (!Projected(id)) return -1;
    if (id == paletteButton && enabled) return burin_ui_command_event(1, id, NULL, 0) ? 4 : 0;
    if (id == 91) {
        expanded = !expanded;
        if (replaceNote) noteOwner += UINT64_C(1) << 32;
    }
    if (id == 93) checked = !checked;
    activated = id;
    return 1;
}
// This model has one page at every width, so it only records the width a
// host measured for the activation.
static float activationWidth;
int burin_ui_activate_at_width(uint32_t id, float width) {
    activationWidth = width;
    return burin_ui_activate(id);
}
uint32_t burin_ui_command_get(uint32_t kind, uint32_t index) {
    switch (kind) {
        case 0: return enabled;
        case 1: return mode;
        case 2: return mode == 1 ? 3 : mode == 2;
        case 3: return selected;
        case 4: return index != 1;
        case 5: return sequence;
        case 6: return 1;
        case 7: return mode == 2 ? 77 : 0;
        case 9: return opener;
        case 8: return 5000;
        case 10: return 77;
        case 16: return index == paletteButton && Projected(index);
        default: return 0;
    }
}
const char *burin_ui_command_text(uint32_t kind, uint32_t index) {
    switch (kind) {
        case 0: return "Open commands";
        case 1: return mode == 1 ? "Search commands" : "Details";
        case 2: return index == 0 ? "Review" : index == 1 ? "Disabled" : "Open file";
        case 3: return index == 2 ? "Cmd+O" : "";
        case 4: return "Saved";
        case 5: return mode == 2 ? "Review the current file." : "";
        case 6: return query.UTF8String ?: "";
        default: return "";
    }
}
int burin_ui_command_event(uint32_t kind, uint32_t arg, const char *text, uint32_t len) {
    if (kind == 5 && arg == (2048 | 'k')) kind = 1;
    if (kind == 5 && (arg & 255) == 27) kind = 4;
    if (kind == 5 && (arg & 255) == 13) { kind = 3; arg = selected; }
    if (kind == 5 && (arg & 255) == 40) { selected = 2; return 1; }
    switch (kind) {
        case 1: mode = 1; opener = arg; selected = 0; return 1;
        case 2:
            query = [[NSString alloc] initWithBytes:text length:len encoding:NSUTF8StringEncoding];
            return 1;
        case 3:
            if (arg == 1) return 0;
            if (mode == 1 && arg == 0) { mode = 2; return 1; }
            mode = 0;
            sequence = 1;
            return 2;
        case 4: mode = 0; return 1;
        case 6: case 7: sequence = 0; return 1;
        default: return 0;
    }
}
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
#if TARGET_OS_IOS
    if (![[(UILabel *)shell font].familyName isEqualToString:@"Courier New"]) return NO;
#else
    if (![[(NSTextField *)shell font].familyName isEqualToString:@"Courier New"]) return NO;
#endif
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
    if (layout == Single) {
        shellFamily = "Helvetica";
        [(id<Refresh>)host render];
        View *refreshed = FindLabel(host, @"Shell");
        shellFamily = "Courier New";
        if (!refreshed || refreshed == updated) return NO;
    }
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

#if TARGET_OS_IOS
// The app mounts the fixture inside the window's safe area. A detached view
// has no keyboard geometry and cannot dispatch button or search events.
static __weak UIView *pageStage;
#endif

static void Resize(View *host, CGFloat width, CGFloat height) {
#if TARGET_OS_IOS
    if (host.superview != pageStage) {
        for (UIView *old in pageStage.subviews) [old removeFromSuperview];
        [pageStage addSubview:host];
    }
#endif
    host.frame = CGRectMake(0, 0, width, height);
#if TARGET_OS_IOS
    [pageStage.window layoutIfNeeded];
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

#if TARGET_OS_IOS
typedef UIButton TestButton;
typedef UITextField TestSearch;
typedef UITextView TestEditor;
#else
typedef NSButton TestButton;
typedef NSSearchField TestSearch;
typedef NSTextView TestEditor;
#endif

static void Click(TestButton *button) {
#if TARGET_OS_IOS
    [button sendActionsForControlEvents:UIControlEventTouchUpInside];
#else
    [button performClick:nil];
#endif
}

static BOOL CheckDisclosure(void) {
    used = 0;
    memset(layouts, 0, sizeof(layouts));
    Push(BURIN_APP, "Example");
    Push(BURIN_PAGE, "Inbox");
    // Identical titles and values. Only the ABI state changes on activation.
    Push(BURIN_SUBMIT, "詳細");
    tree[2].id = 91;
    Push(BURIN_SUBMIT, "詳細");
    tree[3].id = 92;
    // Neither opening nor closing the disclosure hides this editor.
    Push(BURIN_TEXTAREA, "Note");
    tree[4].id = 3;
    noteOwner = UINT64_C(0x100000003);
    memcpy(noteValue, "draft", sizeof("draft"));
    tree[4].value = noteValue;
    Push(BURIN_SUBMIT, "Notify");
    tree[5].id = 93;
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    expanded = NO;
    checked = NO;
    View *host = BurinCreateComponentView(nil);
#if !TARGET_OS_IOS
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 540, 520)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = host;
#endif
    Resize(host, 540, 520);
    NSRange selection = NSMakeRange(1, 3);
    // Open, close, toggle the sibling checkbox, then use the ordinary submit.
    for (int step = 0; step < 4; ++step) {
        TestButton *button = (TestButton *)[host viewWithTag:91];
        TestButton *submit = (TestButton *)[host viewWithTag:92];
        TestEditor *editor = (TestEditor *)[host viewWithTag:3];
        if (![editor isKindOfClass:[TestEditor class]]) return NO;
        if (!button || !submit || expanded != (step == 1) ||
            ![button.accessibilityLabel isEqual:@"詳細"] || ![submit.accessibilityLabel isEqual:@"詳細"]) return NO;
#if TARGET_OS_IOS
        UISwitch *toggle = (UISwitch *)[host viewWithTag:93];
        if (![toggle isKindOfClass:UISwitch.class] || toggle.on != (step == 3)) return NO;
        if (!step && ![editor becomeFirstResponder]) return NO;
        if (!editor.isFirstResponder) return NO;
        NSString *value = expanded ? NSLocalizedString(@"Expanded", @"Disclosure state") :
            NSLocalizedString(@"Collapsed", @"Disclosure state");
        if (![button.configuration.attributedTitle.string isEqual:@"詳細"] ||
            ![submit.configuration.attributedTitle.string isEqual:@"詳細"] ||
            ![button.accessibilityValue isEqual:value] || submit.accessibilityValue.length) return NO;
#else
        NSButton *toggle = (NSButton *)[host viewWithTag:93];
        if (![toggle isKindOfClass:NSButton.class] || (toggle.state == NSControlStateValueOn) != (step == 3)) return NO;
        if (!step && ![window makeFirstResponder:editor]) return NO;
        if (window.firstResponder != editor) return NO;
        if (![button.title isEqual:@"詳細"] || ![submit.title isEqual:@"詳細"] ||
            ![button.accessibilityRole isEqual:NSAccessibilityDisclosureTriangleRole] ||
            ![button.accessibilityValue isEqual:@(expanded)] ||
            button.isAccessibilityExpanded != expanded ||
            ![submit.accessibilityRole isEqual:NSAccessibilityButtonRole]) return NO;
#endif
        if (!step) editor.selectedRange = selection;
        if (!NSEqualRanges(editor.selectedRange, selection)) return NO;
        if (step == 2) {
#if TARGET_OS_IOS
            toggle.on = YES;
            [toggle sendActionsForControlEvents:UIControlEventValueChanged];
#else
            Click(toggle);
#endif
        } else Click(step < 2 ? button : submit);
    }
    if (activated != 92 || expanded || !checked) return NO;
#if !TARGET_OS_IOS
    // A keyboard activation can replace the focused button. A second
    // activation should reach the same control without an intervening Tab.
    for (NSNumber *identity in @[@91, @93]) {
        NSButton *button = (NSButton *)[host viewWithTag:identity.integerValue];
        if (!button || ![window makeFirstResponder:button]) return NO;
        for (int press = 0; press < 2; ++press) {
            Click(button);
            button = (NSButton *)[host viewWithTag:identity.integerValue];
            if (!button || window.firstResponder != button || activated != identity.unsignedIntValue) return NO;
            if (identity.intValue == 91 ? expanded != (press == 0) : checked != (press == 1)) return NO;
        }
    }
#endif
    TestEditor *old = (TestEditor *)[host viewWithTag:3];
#if TARGET_OS_IOS
    if (![old becomeFirstResponder]) return NO;
#else
    if (![window makeFirstResponder:old]) return NO;
#endif
    old.selectedRange = selection;
    replaceNote = YES;
    Click((TestButton *)[host viewWithTag:91]);
    replaceNote = NO;
    TestEditor *fresh = (TestEditor *)[host viewWithTag:3];
    if (!fresh || fresh == old || old.delegate || NSEqualRanges(fresh.selectedRange, selection)) return NO;
#if TARGET_OS_IOS
    return !fresh.isFirstResponder;
#else
    return window.firstResponder != fresh;
#endif
}

#if TARGET_OS_IOS
static BOOL CheckChoiceAnchors(UIView *surface) {
    UIView *original = [surface valueForKey:@"controls"];
    UIView *controls = [[UIView alloc] initWithFrame:surface.bounds];
    [surface addSubview:controls];
    [surface setValue:controls forKey:@"controls"];
    UIView *panel = [surface valueForKey:@"panel"];
    UISwitch *toggle = [UISwitch new];
    UIPickerView *picker = [[UIPickerView alloc] initWithFrame:CGRectMake(0, 0, 300, 162)];
    UISwitch *unrelated = [UISwitch new];
    unrelated.tag = 76;
    [controls addSubview:unrelated];
    [controls addSubview:toggle];
    [controls addSubview:picker];
    toggle.tag = picker.tag = 77;
    toggle.frame = CGRectMake(0, 20, 51, 31);
    for (UIView *anchor in @[toggle, picker]) {
        toggle.hidden = anchor == picker;
        [surface setNeedsLayout];
        [surface layoutIfNeeded];
        if (fabs(CGRectGetMinY(panel.frame) - CGRectGetMaxY(anchor.frame)) > 1) return NO;
    }
    [surface setValue:original forKey:@"controls"];
    [controls removeFromSuperview];
    return YES;
}
#endif

static BOOL CheckCommands(void) {
    used = 0;
    memset(layouts, 0, sizeof(layouts));
    activationWidth = 0;
    Push(BURIN_APP, "Example");
    Push(BURIN_PAGE, "Inbox");
    Push(BURIN_LINK, "File");
    tree[2].id = 77;
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    if ([BurinCreateComponentView(nil) valueForKey:@"commands"]) return NO;
    enabled = 1;
    View *plain = BurinCreateComponentView(nil);
    if (![plain valueForKey:@"commands"] || [plain viewWithTag:78]) return NO;
    used -= 2;
    Push(BURIN_SUBMIT, "Open commands");
    tree[3].id = 78;
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    View *host = BurinCreateComponentView(nil);
#if !TARGET_OS_IOS
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 540, 520)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = host;
#endif
    Resize(host, 540, 520);
    View *surface = [host valueForKey:@"commands"];
    TestButton *launcher = (TestButton *)[host viewWithTag:78];
    TestSearch *search = [surface valueForKey:@"search"];
    if (![launcher isKindOfClass:[TestButton class]] || !surface.hidden) return NO;
    Click(launcher);
    if (opener != 78) return NO;
    Resize(host, 540, 520);
    NSArray<TestButton *> *items = [surface valueForKey:@"items"];
#if !TARGET_OS_IOS
    if (!search.currentEditor || window.firstResponder != search.currentEditor) return NO;
#endif
    if (mode != 1 || surface.hidden || search.hidden || items.count != 3 || items[1].enabled) return NO;
    if (items[2].frame.size.height <= 0 || !FindLabel(surface, @"Search commands")) return NO;
#if TARGET_OS_IOS
    search.text = @"café";
    [search sendActionsForControlEvents:UIControlEventEditingChanged];
#else
    search.stringValue = @"café";
    [search.delegate controlTextDidChange:[NSNotification notificationWithName:NSControlTextDidChangeNotification object:search]];
#endif
    if (![query isEqualToString:@"café"]) return NO;
    Click(items[0]);
    Resize(host, 360, 420);
    if (mode != 2 || !search.hidden || !FindLabel(surface, @"Review the current file.")) return NO;
#if TARGET_OS_IOS
    if (!CheckChoiceAnchors(surface)) return NO;
#endif
    Click([surface valueForKey:@"dismiss"]);
    if (mode || !surface.hidden) return NO;
#if !TARGET_OS_IOS
    // The popover points to File, but focus returns to the button that opened it.
    if (window.firstResponder != launcher || opener != 78) return NO;
#endif
#if TARGET_OS_IOS
    Click(launcher);
    Click(items[2]);
#else
    // Exercise the real macOS responder path, including repeated keys.
    NSEvent *(^key)(NSString *, unsigned short, NSEventModifierFlags, BOOL) =
        ^NSEvent *(NSString *text, unsigned short code, NSEventModifierFlags flags, BOOL repeat) {
            return [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:flags
                timestamp:0 windowNumber:window.windowNumber context:nil characters:text
                charactersIgnoringModifiers:text isARepeat:repeat keyCode:code];
        };
    [host performKeyEquivalent:key(@"k", 40, NSEventModifierFlagCommand, YES)];
    if (mode) return NO;
    if (![host performKeyEquivalent:key(@"k", 40, NSEventModifierFlagCommand, NO)] || mode != 1) return NO;
    if (![host performKeyEquivalent:key(@"", 125, 0, NO)] || selected != 2) return NO;
    if (![host performKeyEquivalent:key(@"", 36, 0, NO)]) return NO;
#endif
    // A command target is activated at the usable width the host offered.
    if (activated != 77 || mode || !sequence || !FindLabel(surface, @"Saved") ||
        activationWidth <= 0 || activationWidth != burin_ui_viewport_width()) return NO;
    Click([surface valueForKey:@"closeToast"]);
    if (sequence || !surface.hidden) return NO;
    launcher = (TestButton *)[host viewWithTag:78];
    if (!launcher) return NO;
    Click(launcher);
    Click(items[2]);
    [(NSTimer *)[surface valueForKey:@"expiry"] fire];
    return !sequence && surface.hidden;
}

static void Type(TestEditor *field, NSString *text) {
#if TARGET_OS_IOS
    field.text = text;
    [field.delegate textViewDidChange:field];
#else
    field.string = text;
    [(id<NSTextViewDelegate>)field.delegate textDidChange:
        [NSNotification notificationWithName:NSTextDidChangeNotification object:field]];
#endif
}

static NSString *Draft(TestEditor *field) {
#if TARGET_OS_IOS
    return field.text;
#else
    return field.string;
#endif
}

static NSString *Message(View *host) {
#if TARGET_OS_IOS
    UILabel *error = [host valueForKey:@"error"];
    return error.hidden ? nil : error.text;
#else
    NSTextField *error = [host valueForKey:@"error"];
    return error.hidden ? nil : error.stringValue;
#endif
}

// A refused draft keeps every submitting or navigating path closed, while
// the palette button still opens without clearing the draft or its error.
static BOOL CheckRefusedDraft(void) {
    used = 0;
    memset(layouts, 0, sizeof(layouts));
    mode = sequence = opener = activated = 0;
    activationWidth = 0;
    enabled = 1;
    Push(BURIN_APP, "Example");
    Push(BURIN_PAGE, "Inbox");
    Push(BURIN_TEXTAREA, "Note");
    tree[used - 1].id = 79;
    Push(BURIN_LINK, "File");
    tree[used - 1].id = 77;
    Push(BURIN_SUBMIT, "Send");
    tree[used - 1].id = 80;
    // Same role and label as an ordinary submit. Only its ID makes it a palette button.
    Push(BURIN_SUBMIT, "Send");
    tree[used - 1].id = 78;
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    View *host = BurinCreateComponentView(nil);
#if !TARGET_OS_IOS
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 540, 520)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = host;
#endif
    Resize(host, 540, 520);
    View *surface = [host valueForKey:@"commands"];
    TestEditor *note = (TestEditor *)[host viewWithTag:79];
    TestButton *link = (TestButton *)[host viewWithTag:77], *send = (TestButton *)[host viewWithTag:80];
    TestButton *palette = (TestButton *)[host viewWithTag:78];
    if (![note isKindOfClass:[TestEditor class]] || !link || !send || !palette) return NO;
    Type(note, @"far too long");
    note.selectedRange = NSMakeRange(4, 3);
    NSString *refused = @"Could not save this edit.";
    if (![Message(host) isEqual:refused]) return NO;
    uint32_t before = calls;
    Click(link);
    Click(send);
    if (calls != before || activated || ![Message(host) isEqual:refused]) return NO;
    Click(palette);
    if (calls != before + 1 || mode != 1 || opener != 78 || activated || surface.hidden ||
        [host viewWithTag:79] != note || ![Draft(note) isEqual:@"far too long"] ||
        !NSEqualRanges(note.selectedRange, NSMakeRange(4, 3)) || ![Message(host) isEqual:refused]) return NO;
    // A command whose target is an ordinary control keeps the protection.
    NSArray<TestButton *> *items = [surface valueForKey:@"items"];
    if (items.count != 3) return NO;
    Click(items[2]);
    if (calls != before + 1 || activated || mode || ![Draft(note) isEqual:@"far too long"] ||
        ![Message(host) isEqual:refused]) return NO;
    Click([surface valueForKey:@"closeToast"]);
    Click(palette);
    Click([surface valueForKey:@"dismiss"]);
    if (mode || calls != before + 2 || ![Message(host) isEqual:refused]) return NO;
    // Composition blocks the palette button as it blocks the palette key.
#if TARGET_OS_IOS
    [note setMarkedText:@"k" selectedRange:NSMakeRange(1, 0)];
    if (!note.markedTextRange) return NO;
#else
    if (window.firstResponder != palette || ![window makeFirstResponder:note]) return NO;
    [note setMarkedText:@"k" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
    if (!note.hasMarkedText) return NO;
#endif
    Click(palette);
    if (mode || calls != before + 2 || ![Message(host) isEqual:@"Finish composing text first."]) return NO;
    [note unmarkText];
    // A stale or hidden palette ID is an ordinary activation and stays refused.
    paletteButton = 81;
    [(id<Refresh>)host activateControl:81];
    paletteButton = 78;
    if (calls != before + 2 || mode || ![Message(host) isEqual:refused]) return NO;
    Type(note, @"short");
    if (Message(host)) return NO;
    Click(link);
    if (activated != 77 || Message(host) || activationWidth <= 0 ||
        activationWidth != burin_ui_viewport_width()) return NO;
    enabled = 0;
    return YES;
}

static BOOL Spans(View *host, NSString *text, CGFloat x, CGFloat width) {
    View *label = FindLabel(host, text);
    if (!label) return NO;
#if TARGET_OS_IOS
    CGRect frame = [label convertRect:label.bounds toView:host];
#else
    // A text field's frame extends past the alignment rectangle it is laid out by.
    CGRect frame = [label.superview convertRect:[label alignmentRectForFrame:label.frame] toView:host];
#endif
    return fabs(frame.origin.x - x) < 0.5 && fabs(frame.size.width - width) < 0.5;
}

// The app's maximum width centres the shell and page inside the padding,
// while the root and the offered viewport keep the full window width.
static BOOL CheckMaxWidth(uint16_t limit) {
    used = 0;
    memset(layouts, 0, sizeof(layouts));
    maxWidth = limit;
    Push(BURIN_APP, "Example");
    tree[0].padding = 16;
    Push(BURIN_TEXT, "Shell");
    Push(BURIN_PAGE, "Current");
    Push(BURIN_TEXT, "Body");
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    View *host = BurinCreateComponentView(nil);
#if !TARGET_OS_IOS
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1440, 400) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = host;
#endif
    Resize(host, 1440, 400);
    View *root = [host valueForKey:@"root"];
    View *body = FindLabel(host, @"Body");
    CGFloat x = limit ? 180 : 16, width = limit ? 1080 : 1408;
    if (!body || root.frame.size.width != 1440 || viewportWidth != 1440 ||
        !Spans(host, @"Shell", x, width) || !Spans(host, @"Body", x, width)) return NO;
    // Narrower than the limit and padding, content fills the padded width.
    Resize(host, 800, 400);
    if (root.frame.size.width != 800 || body != FindLabel(host, @"Body") ||
        !Spans(host, @"Shell", 16, 768) || !Spans(host, @"Body", 16, 768)) return NO;
    Resize(host, 1440, 400);
    if (root.frame.size.width != 1440 || body != FindLabel(host, @"Body") ||
        !Spans(host, @"Shell", x, width) || !Spans(host, @"Body", x, width)) return NO;
    // A different page replaces only the page under the retained shell.
    View *shell = FindLabel(host, @"Shell");
    tree[2].value = "next";
    tree[3].text = "Next";
    [(id<Refresh>)host render];
    Resize(host, 1440, 400);
    BOOL fits = root == [host valueForKey:@"root"] && shell == FindLabel(host, @"Shell") &&
        !FindLabel(host, @"Body") && Spans(host, @"Shell", x, width) && Spans(host, @"Next", x, width);
    maxWidth = 0;
    return fits;
}

static CGRect Placed(View *host, View *view) {
#if TARGET_OS_IOS
    return [view convertRect:view.bounds toView:host];
#else
    // AppKit lays a control out by its alignment rectangle, not its frame.
    CGRect frame = [view.superview convertRect:[view alignmentRectForFrame:view.frame] toView:host];
    // Measure from the top as UIKit does.
    frame.origin.y = host.bounds.size.height - CGRectGetMaxY(frame);
    return frame;
#endif
}

// The native control that edits a field, not its label.
static View *Control(TestEditor *editor) {
#if TARGET_OS_IOS
    return editor;
#else
    return editor.enclosingScrollView;
#endif
}

static BOOL Inside(CGRect frame, CGFloat width) {
    return frame.size.width >= 1 && CGRectGetMinX(frame) > 23.5 && CGRectGetMaxX(frame) < width - 23.5;
}

// A plain row under the app's maximum width shrinks and grows back with the
// window. Where its note and link fit they stay side by side. Where they do
// not, each control keeps the padded width and the link moves below the note.
// The editor, the link and the typed note survive every resize.
static BOOL CheckCappedRow(uint16_t limit, BOOL nested) {
    used = 0;
    memset(layouts, 0, sizeof(layouts));
    maxWidth = limit;
    Push(BURIN_APP, "Example");
    tree[0].padding = 24;
    Push(BURIN_PAGE, "Sign in");
    Push(BURIN_FORM, "");
    // A native column must include the natural width of a nested row.
    if (nested) {
        Push(BURIN_ROW, "");
        Push(BURIN_COLUMN, "");
    }
    Push(BURIN_ROW, "");
    tree[used - 1].gap = 8;
    Push(BURIN_TEXTAREA, "Note");
    tree[used - 1].id = 3;
    Push(BURIN_LINK, "Forgotten password");
    tree[used - 1].id = 4;
    Push(BURIN_END, "");
    if (nested) {
        Push(BURIN_END, "");
        Push(BURIN_END, "");
    }
    Push(BURIN_SUBMIT, "Sign in");
    tree[used - 1].id = 5;
    for (int i = 0; i < 3; ++i) Push(BURIN_END, "");
    View *host = BurinCreateComponentView(nil);
#if !TARGET_OS_IOS
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 320, 400)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = host;
#endif
    Resize(host, 320, 400);
    TestEditor *editor = (TestEditor *)[host viewWithTag:3];
    View *link = [host viewWithTag:4], *submit = [host viewWithTag:5];
    if (![editor isKindOfClass:[TestEditor class]] || !link || !submit) return NO;
    noteValue[0] = 0;
    Type(editor, @"Hello");
    CGRect fields[2], links[2];
    // Without a limit only a width where the row fits is checked.
    const CGFloat widths[] = { 320, 160, 100, 160, 320 };
    for (NSUInteger i = 0; i < (limit ? sizeof(widths) / sizeof(widths[0]) : 1); ++i) {
        CGFloat width = widths[i];
        Resize(host, width, 400);
        if ([host viewWithTag:3] != editor || [host viewWithTag:4] != link || [host viewWithTag:5] != submit ||
            ![Draft(editor) isEqual:@"Hello"] || strcmp(noteValue, "Hello")) return NO;
        CGRect field = Placed(host, Control(editor)), action = Placed(host, link);
        if (CGRectIntersectsRect(field, action)) return NO;
        if (width == 320 && (field.size.width < 1 || action.size.width < 1 ||
            (CGRectGetMaxX(field) > CGRectGetMinX(action) && CGRectGetMaxX(action) > CGRectGetMinX(field))))
            return NO;
        if (!limit) continue;
        // The same width must give the same placement in both directions.
        if (i < 2) {
            fields[i] = field;
            links[i] = action;
        } else if (i > 2 && (!CGRectEqualToRect(fields[4 - i], field) || !CGRectEqualToRect(links[4 - i], action)))
            return NO;
        // The window, and so the app, take the width offered.
        if (host.bounds.size.width != width || !Inside(field, width) || !Inside(action, width) ||
            !Inside(Placed(host, submit), width)) return NO;
        if (width == 100) {
            View *caption = FindLabel(host, @"Note");
            if (!caption) return NO;
            CGRect label = Placed(host, caption);
            if (fabs(CGRectGetMinX(field) - 24) > 0.5 || fabs(field.size.width - 52) > 0.5 ||
                CGRectGetMinY(field) < CGRectGetMaxY(label) - 0.5 ||
                CGRectGetMinY(action) < CGRectGetMaxY(field) - 0.5) return NO;
        }
    }
    maxWidth = 0;
    return YES;
}

// The outermost native view a flow placed for a control.
static View *Slot(View *view) {
    View *slot = view.superview;
    while ([slot.superview isKindOfClass:[Stack class]]) slot = slot.superview;
    return slot;
}

static BOOL Bounded(CGRect frame, CGSize size) {
    return isfinite(frame.origin.x) && isfinite(frame.origin.y) && isfinite(frame.size.width) &&
        isfinite(frame.size.height) && frame.size.width >= 0 && frame.size.height > 0 &&
        CGRectGetMinX(frame) >= 0 && CGRectGetMinY(frame) >= 0 &&
        CGRectGetMaxX(frame) <= size.width + 0.5 && CGRectGetMaxY(frame) <= size.height + 0.5;
}

// Ask for layout without changing the viewport or the row width.
static BOOL CheckLinkHeight(View *host, CGFloat expected) {
    Resize(host, host.bounds.size.width, host.bounds.size.height);
    View *row = Slot([host viewWithTag:7]).superview, *submit = [host viewWithTag:5];
    if (!row || !submit) return NO;
    return fabs(row.bounds.size.height - expected) < 0.5 &&
           fabs(CGRectGetMinY(Placed(host, submit)) - CGRectGetMaxY(Placed(host, row))) < 0.5;
}

// Cross the point where padding consumes all available width. Each link
// gets a separate line and the submit button stays below the row. Restore
// the same geometry on the way back, including inside a native column.
static BOOL CheckPaddedRow(BOOL nested, BOOL groupLink) {
    used = 0;
    memset(layouts, 0, sizeof(layouts));
    maxWidth = 360;
    const uint16_t inset = 24, padding = 30, gap = 8;
    const CGFloat edge = 2 * (inset + padding);
    Push(BURIN_APP, "Example");
    tree[0].padding = inset;
    Push(BURIN_PAGE, "Account");
    Push(BURIN_FORM, "");
    if (nested) {
        Push(BURIN_ROW, "");
        Push(BURIN_COLUMN, "");
    }
    Push(BURIN_ROW, "");
    tree[used - 1].padding = padding;
    tree[used - 1].gap = gap;
    if (groupLink) Push(BURIN_ROW, "");
    const uint32_t link = used;
    Push(BURIN_LINK, "Help");
    tree[used - 1].id = 6;
    if (groupLink) Push(BURIN_END, "");
    Push(BURIN_LINK, "Reset");
    tree[used - 1].id = 7;
    Push(BURIN_END, "");
    if (nested) {
        Push(BURIN_END, "");
        Push(BURIN_END, "");
    }
    Push(BURIN_SUBMIT, "Sign in");
    tree[used - 1].id = 5;
    for (int i = 0; i < 3; ++i) Push(BURIN_END, "");
    View *host = BurinCreateComponentView(nil);
#if !TARGET_OS_IOS
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 320, 400)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = host;
#endif
    Resize(host, 320, 400);
    View *help = [host viewWithTag:6], *reset = [host viewWithTag:7], *submit = [host viewWithTag:5];
    if (!help || !reset || !submit) return NO;
    CGRect rows[3], firsts[3], seconds[3], submits[3];
    const CGFloat widths[] = { 320, edge - 1, edge, edge + 1, edge, edge - 1, 320 };
    for (NSUInteger i = 0; i < sizeof(widths) / sizeof(widths[0]); ++i) {
        CGFloat width = widths[i], room = width - 2 * inset;
        Resize(host, width, 400);
        if ([host viewWithTag:6] != help || [host viewWithTag:7] != reset || [host viewWithTag:5] != submit ||
            host.bounds.size.width != width) return NO;
        View *first = groupLink ? Slot(help).superview : Slot(help);
        View *second = Slot(reset), *row = first.superview;
        if (!row || second.superview != row) return NO;
        // A zero-width stack or flow must not paint its previous children.
        if (first.hidden != (width <= edge) || second.hidden != (width <= edge)) return NO;
        CGSize size = row.bounds.size;
        CGRect one = first.frame, two = second.frame, placed = Placed(host, row), below = Placed(host, submit);
        if (!isfinite(size.height) || !Bounded(one, size) || !Bounded(two, size) ||
            CGRectGetMinY(below) < CGRectGetMaxY(placed) - 0.5 || !Inside(below, width)) return NO;
        if (width > edge + 1) {
            if (one.origin.y != two.origin.y || fabs(CGRectGetMinX(two) - CGRectGetMaxX(one) - gap) > 0.5 ||
                size.width < CGRectGetMaxX(two) + padding - 0.5 || size.width > room + 0.5 ||
                (!nested && fabs(size.width - room) > 0.5)) return NO;
        } else {
            CGFloat available = MAX(0, width - edge);
            if (fabs(size.width - room) > 0.5 || fabs(one.size.width - available) > 0.01 ||
                fabs(two.size.width - available) > 0.01 || fabs(CGRectGetMinY(two) - CGRectGetMaxY(one) - gap) > 0.5 ||
                size.height < CGRectGetMaxY(two) + padding - 0.5) return NO;
        }
        if (nested && !groupLink && width == edge + 1) {
            // A height change can invalidate the outer row's size without
            // changing the nested row's width. Its links must still occupy
            // one point each immediately after the sizing pass.
            Scroll *viewport = Pane(row);
            View *outer = Slot(row).superview;
            if (!viewport || !outer) return NO;
            CGRect original = viewport.frame, shorter = original;
            CGRect helpFrame = help.frame, resetFrame = reset.frame;
            shorter.size.height -= 1;
            viewport.frame = shorter;
            [outer intrinsicContentSize];
            BOOL same = CGRectEqualToRect(one, first.frame) && CGRectEqualToRect(two, second.frame) &&
                        CGRectEqualToRect(helpFrame, help.frame) && CGRectEqualToRect(resetFrame, reset.frame);
            viewport.frame = original;
            if (!same) return NO;
        }
        if (i < 3) {
            rows[i] = placed;
            firsts[i] = one;
            seconds[i] = two;
            submits[i] = below;
        } else if (i > 3 && (!CGRectEqualToRect(rows[6 - i], placed) || !CGRectEqualToRect(firsts[6 - i], one) ||
                             !CGRectEqualToRect(seconds[6 - i], two) || !CGRectEqualToRect(submits[6 - i], below)))
            return NO;
    }
    // Changing a nested link can wrap its sibling without changing the
    // row width. Both the expansion and the shrink must be visible now.
    if (groupLink && !nested) {
        View *row = Slot(reset).superview;
        if (!row) return NO;
        CGFloat initial = row.intrinsicContentSize.height;
        NSString *title = @"Help for the current project, setup and documentation";
#if TARGET_OS_IOS
        UIButton *button = (UIButton *)help;
        UIButtonConfiguration *original = button.configuration;
        NSAttributedString *saved = original.attributedTitle;
#else
        NSButton *button = (NSButton *)help;
        NSAttributedString *saved = button.attributedTitle;
#endif
        if (!saved.length) return NO;
        NSAttributedString *longTitle = [[NSAttributedString alloc] initWithString:title
            attributes:[saved attributesAtIndex:0 effectiveRange:NULL]];
#if TARGET_OS_IOS
        UIButtonConfiguration *change = [original copy];
        change.attributedTitle = longTitle;
        button.configuration = change;
#else
        button.attributedTitle = longTitle;
#endif
        [help invalidateIntrinsicContentSize];
        CGFloat larger = row.intrinsicContentSize.height;
        if (larger <= initial || !CheckLinkHeight(host, larger)) return NO;
#if TARGET_OS_IOS
        button.configuration = original;
#else
        button.attributedTitle = saved;
#endif
        [help invalidateIntrinsicContentSize];
        CGFloat restored = row.intrinsicContentSize.height;
        if (restored != initial || !CheckLinkHeight(host, initial)) return NO;

        // Applications change the Zig projection. The host must reflow it
        // without a sizing call from the app or a change in viewport width.
        tree[link].text = title.UTF8String;
        [(id<Refresh>)host render];
        if (!CheckLinkHeight(host, larger)) return NO;
        tree[link].text = "Help";
        [(id<Refresh>)host render];
        if (!CheckLinkHeight(host, initial)) return NO;
    }
    maxWidth = 0;
    return YES;
}

static void ChangeLabel(View *label, NSString *text) {
#if TARGET_OS_IOS
    ((UILabel *)label).text = text;
#else
    ((NSTextField *)label).stringValue = text;
#endif
    [label invalidateIntrinsicContentSize];
}

// A fixed track has the same width when collapsed. Use its controls'
// natural positions there to check the result beside a taller group.
static BOOL CheckRowTracks(uint32_t role, uint16_t limit) {
    used = 0;
    memset(layouts, 0, sizeof(layouts));
    maxWidth = limit;
    const uint16_t track = 180, gap = 4;
    Push(BURIN_APP, "Example");
    Push(BURIN_PAGE, "Current");
    Push(BURIN_ROW, "");
    tree[used - 1].gap = gap;
    layouts[used - 1] = (BurinLayout){ .arranged = 1, .collapse_below = track + gap };
    Push(role, "");
    layouts[used - 1] = (BurinLayout){ .tracked = 1, .fixed = track };
    tree[used - 1].border_width = 2;
    tree[used - 1].gap = 6;
    Push(BURIN_ROW, "");
    Push(BURIN_TEXT, "Status");
    Push(BURIN_END, "");
    Push(BURIN_TEXT, "Summary");
    tree[used - 1].min_height = 40;
    Push(BURIN_TEXT, "Notes");
    Push(BURIN_END, "");
    Push(BURIN_COLUMN, "");
    layouts[used - 1] = (BurinLayout){ .tracked = 1, .weight = 1 };
    Push(BURIN_TEXT, "Detail");
    tree[used - 1].min_height = 300;
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    Push(BURIN_TEXT, "Footer");
    Push(BURIN_END, "");
    Push(BURIN_END, "");
    View *host = BurinCreateComponentView(nil);
#if !TARGET_OS_IOS
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, track, 600)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = host;
#endif
    CGRect natural[3];
    NSArray<NSString *> *labels = @[@"Status", @"Summary", @"Notes"];
    // At the breakpoint the fixed track and gap consume every point.
    // One point wider, the same controls should be visible again.
    View *detail = nil;
    const CGFloat widths[] = { track, 720, track + gap, track + gap + 1, 720, track };
    for (NSUInteger pass = 0; pass < sizeof(widths) / sizeof(*widths); ++pass) {
        Resize(host, widths[pass], 600);
        View *surface = FindLabel(host, @"Status");
        while (surface && surface.layer.borderWidth != 2) surface = surface.superview;
        if (!surface || surface.bounds.size.width != track) return NO;
        for (NSUInteger j = 0; j < labels.count; ++j) {
            View *leaf = FindLabel(surface, labels[j]);
            if (!leaf) return NO;
            CGRect frame = Placed(host, leaf);
            if (!pass) natural[j] = frame;
            else if (!CGRectEqualToRect(frame, natural[j])) return NO;
        }
        View *current = FindLabel(host, @"Detail");
        if (!pass) detail = current;
        if (!detail || detail != current ||
            Slot(detail).hidden != (widths[pass] == track + gap)) return NO;
        if (widths[pass] == 720) {
            View *footer = FindLabel(host, @"Footer");
            if (!footer || surface.bounds.size.height != 300 ||
                CGRectGetMaxY(Placed(host, surface)) != CGRectGetMinY(Placed(host, footer))) return NO;
        }
    }
    // Repeat the edit at a new width before layout. Neither measurement
    // can outlive the text used to compute it.
    View *summary = FindLabel(host, @"Summary");
    View *column = Slot(summary).superview;
    if (!summary || !column) return NO;
    CGRect original = column.frame;
    for (int step = 0; step < 2; ++step) {
        CGFloat width = step ? track - 10 : track;
        if (step) {
            CGRect frame = column.frame;
            frame.size.width = width;
            column.frame = frame;
        }
        if (column.bounds.size.width != width) return NO;
        CGFloat before = column.intrinsicContentSize.height;
        ChangeLabel(summary, @"One\nTwo\nThree\nFour\nFive");
        CGFloat after = column.intrinsicContentSize.height;
        ChangeLabel(summary, @"Summary");
        CGFloat restored = column.intrinsicContentSize.height;
        if (column.bounds.size.width != width || after <= before || restored != before) return NO;
    }
    column.frame = original;
    maxWidth = 0;
    return YES;
}

#if TARGET_OS_IOS
// A capped row follows UIKit's reading direction. Two links stay on
// the first line and the third wraps to the same leading edge.
static BOOL CheckMirroredRow(uint32_t role) {
    used = 0;
    memset(layouts, 0, sizeof(layouts));
    maxWidth = 360;
    const uint16_t inset = 24, padding = 10, gap = 8;
    Push(BURIN_APP, "Example");
    tree[0].padding = inset;
    Push(BURIN_PAGE, "Account");
    Push(role, "");
    tree[used - 1].padding = padding;
    tree[used - 1].gap = gap;
    const char *names[] = { "Home", "Docs", "Help" };
    for (int i = 0; i < 3; ++i) {
        Push(BURIN_LINK, names[i]);
        tree[used - 1].id = 6 + i;
    }
    for (int i = 0; i < 3; ++i) Push(BURIN_END, "");
    View *host = BurinCreateComponentView(nil);
    Resize(host, 600, 400);
    View *row = Slot([host viewWithTag:6]).superview;
    if (!row) return NO;
    CGFloat narrow = 0;
    CGRect wide[3];
    for (int step = 0; step < 4; ++step) {
        BOOL rtl = step < 3, wrapped = step == 1;
        // Exercise inherited direction on the navigation bar and an
        // explicit direction on the ordinary row, even at unchanged size.
        BOOL inherited = NO;
        if (@available(iOS 17.0, *)) {
            if (role == BURIN_NAV) {
                host.traitOverrides.layoutDirection = rtl ? UITraitEnvironmentLayoutDirectionRightToLeft
                                                          : UITraitEnvironmentLayoutDirectionLeftToRight;
                inherited = YES;
            }
        }
        if (!inherited)
            row.semanticContentAttribute = rtl ? UISemanticContentAttributeForceRightToLeft
                                               : UISemanticContentAttributeForceLeftToRight;
        Resize(host, wrapped ? narrow : 600, 400);
        CGFloat width = row.bounds.size.width;
        if ((!wrapped && width != maxWidth) ||
            row.effectiveUserInterfaceLayoutDirection != (rtl ? UIUserInterfaceLayoutDirectionRightToLeft
                                                              : UIUserInterfaceLayoutDirectionLeftToRight)) return NO;
        CGFloat leading = padding;
        for (int i = 0; i < 3; ++i) {
            View *slot = Slot([host viewWithTag:6 + i]);
            if (slot.superview != row || !Bounded(slot.frame, row.bounds.size)) return NO;
            CGRect frame = slot.frame;
            if (wrapped && i == 2) {
                leading = padding;
                if (CGRectGetMinY(frame) < CGRectGetMaxY(wide[0]) + gap - 0.5) return NO;
            } else if (frame.origin.y != padding) return NO;
            CGFloat start = rtl ? width - CGRectGetMaxX(frame) : CGRectGetMinX(frame);
            if (fabs(start - leading) > 0.01) return NO;
            if (step == 0) wide[i] = frame;
            if (step == 2 && !CGRectEqualToRect(wide[i], frame)) return NO;
            leading += frame.size.width + gap;
        }
        if (step == 0)
            narrow = 2 * (inset + padding) + wide[0].size.width + gap + wide[1].size.width + ceil(wide[2].size.width / 2);
    }
    maxWidth = 0;
    return YES;
}

int BurinCheckComponentPages(UIView *stage) {
    pageStage = stage;
#else
int main(void) {
#endif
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
        if (!CheckCommands()) return 9;
        if (!CheckRefusedDraft()) return 10;
        if (!CheckMaxWidth(1080)) return 11;
        if (!CheckMaxWidth(0)) return 12;
        if (!CheckCappedRow(360, NO) || !CheckCappedRow(360, YES)) return 13;
        if (!CheckCappedRow(0, NO)) return 14;
        if (!CheckPaddedRow(NO, NO) || !CheckPaddedRow(YES, NO) ||
            !CheckPaddedRow(NO, YES) || !CheckPaddedRow(YES, YES)) return 15;
#if TARGET_OS_IOS
        if (!CheckMirroredRow(BURIN_NAV) || !CheckMirroredRow(BURIN_ROW)) return 16;
#endif
        if (!CheckRowTracks(BURIN_COLUMN, 1080) || !CheckRowTracks(BURIN_CARD, 1080) ||
            !CheckRowTracks(BURIN_FORM, 1080) || !CheckRowTracks(BURIN_COLUMN, 0)) return 17;
        if (!CheckDisclosure()) return 18;
        return 0;
    }
}
