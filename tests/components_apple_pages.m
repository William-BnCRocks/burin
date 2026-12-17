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
static BurinElement tree[12];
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

int main(void) {
    @autoreleasepool {
#if !TARGET_OS_IOS
        [NSApplication sharedApplication];
#endif
        for (int i = Single; i <= Detached; ++i)
            if (!Check((enum Layout)i)) return i + 1;
        return 0;
    }
}
