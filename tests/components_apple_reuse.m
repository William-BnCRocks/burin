// Generate repeated, identically labelled controls through the public projection ABI.
#import <TargetConditionals.h>
#import <QuartzCore/QuartzCore.h>
#if TARGET_OS_IOS
#import "ios_test_tap.h"
typedef UIView View;
typedef UIStackView Stack;
typedef UITextView Editor;
typedef UIButton Button;
typedef UIScrollView Scroll;
#else
#import <AppKit/AppKit.h>
typedef NSView View;
typedef NSStackView Stack;
typedef NSTextView Editor;
typedef NSButton Button;
typedef NSScrollView Scroll;
#endif
#include "burin_components.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

View *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));
enum { Rows = 24, Field = 10000, Action = 70000 };
static BurinElement tree[128];
static BurinLayout layouts[128];
static char drafts[Rows + 1][64];
static uint32_t used, calls, phase;
static float width = 800;

static void Push(uint32_t role, uint32_t identity, const char *text, const char *value) {
    assert(used < 128);
    tree[used++] = (BurinElement){ .role = role, .id = identity, .text = text, .value = value,
        .foreground = 0x162337ff, .background = 0xf0f0f0ff, .padding = 2, .font_size = 15 };
}

const BurinElement *burin_ui_elements(uint32_t *count) {
    used = 0;
    Push(BURIN_APP, 0, phase >= 8 ? "Other" : "Notes", "");
    Push(BURIN_PAGE, 0, "List", phase >= 7 ? "/other" : "/");
    Push(BURIN_FORM, 0, "", phase >= 8 && phase <= 12 ? "/replace" : "/save");
    if (phase >= 13) {
        Push(BURIN_COLUMN, 0, "", "");
        if (phase == 13 && width >= 600) Push(BURIN_TEXTAREA, Field + 1, "Note", drafts[1]);
        Push(BURIN_TEXTAREA, Field + 2, "Note", drafts[2]);
        Push(BURIN_SUBMIT, Action + 2, "Save", "save");
        Push(BURIN_END, 0, "", "");
        Push(BURIN_COLUMN, 0, "", "");
        if (phase == 14) Push(BURIN_TEXTAREA, Field + 1, "Note", drafts[1]);
        Push(BURIN_TEXTAREA, Field + 3, "Note", drafts[3]);
        Push(BURIN_END, 0, "", "");
    } else for (unsigned i = 1; i <= Rows; ++i) {
        unsigned reversed = phase >= 8 ? 2 : phase >= 3 ? 3 : 0;
        unsigned row = i <= reversed ? reversed + 1 - i : i;
        if ((row == 1 && phase == 1) || (row == 3 && width < 600)) continue;
        if (phase >= 8 && row == 1) {
            Push(BURIN_END, 0, "", "");
            Push(BURIN_FORM, 0, "", "/save");
        }
        Push(BURIN_COLUMN, 0, "", "");
        Push(BURIN_TEXTAREA, Field + row, "Note", drafts[row]);
        Push(row == 1 && phase >= 5 ? BURIN_LINK : BURIN_SUBMIT, Action + row,
             row == 1 && (phase == 4 || phase == 6) ? "Done" : "Save", "save");
        if (row == 1 && phase == 4) tree[used - 1].background = 0x228844ff;
        Push(BURIN_END, 0, "", "");
    }
    for (int i = 0; i < 3; ++i) Push(BURIN_END, 0, "", "");
    *count = used;
    return tree;
}

uint64_t burin_ui_owner(uint32_t identity) {
    assert(identity);
    if (identity != Field + 3 && identity != Action + 3) return 0;
    uint64_t generation = phase >= 11 ? 3 : phase >= 9 ? 2 : 1;
    return (generation << 32) | 3;
}

const BurinLayout *burin_ui_layouts(void) { return layouts; }
int burin_ui_set_viewport_width(float next) {
    if (next <= 0) return 0;
    int changed = (width < 600) != (next < 600);
    width = next;
    return changed;
}
float burin_ui_viewport_width(void) { return width; }
uint16_t burin_ui_max_width(void) { return 740; }
int burin_ui_edit(uint32_t identity, const char *bytes, uint32_t length) {
    unsigned row = identity - Field;
    if (!row || row > Rows || length >= sizeof drafts[0]) return 0;
    if (length) memcpy(drafts[row], bytes, length);
    drafts[row][length] = 0;
    return 1;
}
int burin_ui_activate(uint32_t identity) {
    ++calls;
    assert(identity == Action + 2 || (phase == 11 && identity == Action + 4));
    ++phase;
    return 1;
}
int burin_ui_activate_at_width(uint32_t identity, float next) {
    burin_ui_set_viewport_width(next);
    return burin_ui_activate(identity);
}
const char *burin_ui_font_family(const BurinElement *e) { (void)e; return NULL; }
int burin_ui_disclosure_state(uint32_t n) { (void)n; return -1; }
int burin_ui_password(uint32_t n) { (void)n; return 0; }
int burin_ui_choice(uint32_t n, BurinChoice *out) { (void)n; (void)out; return 0; }
int burin_ui_select(uint32_t n, uint32_t i) { (void)n; (void)i; return 0; }
const char *burin_ui_option_label(uint32_t n, uint32_t i, size_t *len) {
    (void)n; (void)i; (void)len; return NULL;
}
int burin_ui_submits_editor(uint32_t n, uint32_t i) {
    return n == Action + 4 && i == Field + 3;
}
int burin_ui_distribute(const BurinLayout *tracks, float *sizes, uint32_t n, float available) {
    (void)tracks; (void)sizes; (void)n; (void)available; return 0;
}
const char *burin_ui_path(void) { return ""; }
const char *burin_ui_body(void) { return ""; }
uint32_t burin_ui_command_get(uint32_t k, uint32_t i) { (void)k; (void)i; return 0; }
const char *burin_ui_command_text(uint32_t k, uint32_t i) { (void)k; (void)i; return ""; }
int burin_ui_command_event(uint32_t k, uint32_t i, const char *text, uint32_t len) {
    (void)k; (void)i; (void)text; (void)len; return 0;
}

static id Find(View *view, Class type, NSInteger tag) {
    if ([view isKindOfClass:type] && view.tag == tag) return view;
    for (View *child in view.subviews) {
        id match = Find(child, type, tag);
        if (match) return match;
    }
    return nil;
}

static void Press(Button *button) {
    assert(button);
#if TARGET_OS_IOS
    Tap(button);
#else
    [button sendAction:button.action to:button.target];
#endif
}

static void Resize(View *host, CGFloat size) {
#if TARGET_OS_IOS
    host.frame = CGRectMake(0, 0, size, 480);
    [host layoutIfNeeded];
#else
    [host.window setContentSize:NSMakeSize(size, 480)];
    [host layoutSubtreeIfNeeded];
#endif
}

@interface WriteCount : NSObject
@property(nonatomic) NSUInteger count;
@end
@implementation WriteCount
- (void)observeValueForKeyPath:(NSString *)path ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    (void)path; (void)object; (void)change; (void)context;
    ++_count;
}
@end

int main(void) {
    @autoreleasepool {
#if !TARGET_OS_IOS
        [NSApplication sharedApplication];
#endif
        View *host = BurinCreateComponentView(nil);
        CGRect frame = CGRectMake(0, 0, 800, 480);
#if TARGET_OS_IOS
        __attribute__((objc_precise_lifetime)) UIWindow *window = [[UIWindow alloc] initWithFrame:frame];
        window.rootViewController = [UIViewController new];
        [window.rootViewController.view addSubview:host];
        [window makeKeyAndVisible];
        NSString *property = @"text";
#else
        __attribute__((objc_precise_lifetime)) NSWindow *window = [[NSWindow alloc] initWithContentRect:frame styleMask:NSWindowStyleMaskBorderless
            backing:NSBackingStoreBuffered defer:NO];
        window.contentView = host;
        NSString *property = @"string";
#endif
        Resize(host, 800);
        Editor *editor = Find(host, [Editor class], Field + 2);
        Button *button = Find(host, [Button class], Action + 2);
        Button *stale = Find(host, [Button class], Action + 1);
        Editor *removed = Find(host, [Editor class], Field + 1);
        Button *untouched = Find(host, [Button class], Action + Rows);
        WriteCount *writes = [WriteCount new];
        [editor addObserver:writes forKeyPath:property options:0 context:NULL];
#if TARGET_OS_IOS
        assert([editor becomeFirstResponder]);
        editor.text = @"Keep this draft";
        [editor.delegate textViewDidChange:editor];
#else
        assert([window makeFirstResponder:editor]);
        editor.string = @"Keep this draft";
        [editor didChangeText];
#endif
        assert(writes.count && !strcmp(drafts[2], "Keep this draft"));
        writes.count = 0;
        NSRange selection = NSMakeRange(2, 4);
        editor.selectedRange = selection;
        Scroll *scroll = nil;
        for (View *view = button.superview; view; view = view.superview)
            if ([view isKindOfClass:[Scroll class]]) scroll = (Scroll *)view;
        assert(scroll);
#if TARGET_OS_IOS
        scroll.contentOffset = CGPointMake(0, 12);
#else
        [scroll.contentView scrollToPoint:NSMakePoint(0, 12)];
        [scroll reflectScrolledClipView:scroll.contentView];
#endif
        Button *replacement = nil;
        for (unsigned step = 1; step <= 5; ++step) {
            Press(button);
            Resize(host, 800);
            assert(calls == step && editor == Find(host, [Editor class], Field + 2));
            assert(button == Find(host, [Button class], Action + 2));
            assert(untouched == Find(host, [Button class], Action + Rows));
            Button *first = Find(host, [Button class], Action + 1);
            if (step == 1) {
                assert(!first && !removed.delegate && !Find(host, [Editor class], Field + 1));
            } else {
                assert(first && first != stale);
                Press(stale);
                assert(calls == step);
                Stack *form = (Stack *)button.superview.superview;
                assert(form.arrangedSubviews[step == 2 ? 0 : 2] == first.superview);
                BOOL precedes = [form.subviews indexOfObjectIdenticalTo:first.superview] <
                    [form.subviews indexOfObjectIdenticalTo:button.superview];
                assert(precedes == (step == 2));
                if (step == 2) replacement = first;
                assert((first == replacement) == (step != 5));
                if (step == 4) {
                    assert([first.accessibilityLabel isEqual:@"Done"]);
                    assert(!CGColorEqualToColor(first.layer.backgroundColor, button.layer.backgroundColor));
                }
                if (step == 5) {
#if TARGET_OS_IOS
                    assert(first.accessibilityTraits & UIAccessibilityTraitLink);
#else
                    assert([first.accessibilityRole isEqual:NSAccessibilityLinkRole]);
#endif
                }
            }
        }
        for (unsigned i = 0; i < 4; ++i) {
            Resize(host, i % 2 ? 800 : 500);
            assert((Find(host, [Button class], Action + 3) != nil) == (i % 2 != 0));
            assert(editor == Find(host, [Editor class], Field + 2));
            assert(NSEqualRanges(editor.selectedRange, selection));
#if TARGET_OS_IOS
            assert(editor.isFirstResponder && scroll.contentOffset.y == 12);
#else
            assert(window.firstResponder == editor && scroll.contentView.bounds.origin.y == 12);
#endif
        }
        assert(!writes.count);
        [editor removeObserver:writes forKeyPath:property];
#if TARGET_OS_IOS
        [editor setMarkedText:@"仮" selectedRange:NSMakeRange(1, 0)];
#else
        [editor setMarkedText:@"仮" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
#endif
        Resize(host, 500);
        assert(width == 800 && editor == Find(host, [Editor class], Field + 2));
#if TARGET_OS_IOS
        assert(editor.markedTextRange);
#else
        assert(editor.hasMarkedText);
#endif
        [editor unmarkText];
        Resize(host, 800);
        // A broken binding at the end must reject the earlier title patch.
        Button *link = Find(host, [Button class], Action + 1);
        untouched.enabled = NO;
        Press(button);
        Button *rebuilt = Find(host, [Button class], Action + 2);
        assert(rebuilt && rebuilt != button && [link.accessibilityLabel isEqual:@"Save"]);
        Button *updated = Find(host, [Button class], Action + 1);
        assert([updated.accessibilityLabel isEqual:@"Done"]);
        Press(rebuilt);
        Button *other = Find(host, [Button class], Action + 2);
        assert(other && other != rebuilt);
        Press(other);
        assert(calls == 8 && other != Find(host, [Button class], Action + 2));

        // Only the high half of the third record's owner changes.
        Button *save = Find(host, [Button class], Action + 2);
        Button *previous = Find(host, [Button class], Action + 3);
        Editor *third = Find(host, [Editor class], Field + 3);
        Press(save);
        assert(calls == 9 && save == Find(host, [Button class], Action + 2));
        assert(previous != Find(host, [Button class], Action + 3));
        assert(third && !third.delegate && third != Find(host, [Editor class], Field + 3));
        Press(previous);
        assert(calls == 9);

        third = Find(host, [Editor class], Field + 3);
        NSString *oversize = [@"x" stringByPaddingToLength:64 withString:@"x" startingAtIndex:0];
#if TARGET_OS_IOS
        third.text = oversize;
        [third.delegate textViewDidChange:third];
#else
        third.string = oversize;
        [(id<NSTextViewDelegate>)third.delegate textDidChange:
            [NSNotification notificationWithName:NSTextDidChangeNotification object:third]];
#endif
        assert(!drafts[3][0]);
        Resize(host, 500);
        assert(!Find(host, [Editor class], Field + 3));
        Press(Find(host, [Button class], Action + 4));
        assert(calls == 9);
        Press(Find(host, [Button class], Action + 2));
        assert(calls == 10);
        Resize(host, 800);
        third = Find(host, [Editor class], Field + 3);
        assert([[third valueForKey:property] isEqual:oversize]);

        // A different form replaces the hidden record without changing the visible tree.
        Resize(host, 500);
        Press(Find(host, [Button class], Action + 2));
        assert(calls == 11);
        Press(Find(host, [Button class], Action + 4));
        assert(calls == 12);
        Resize(host, 800);
        third = Find(host, [Editor class], Field + 3);
        assert([[third valueForKey:property] isEqual:@""]);

        Press(Find(host, [Button class], Action + 2));
        assert(calls == 13 && width == 800);
        Editor *leading = Find(host, [Editor class], Field + 1);
        Editor *kept = Find(host, [Editor class], Field + 2);
        Editor *sibling = Find(host, [Editor class], Field + 3);
        save = Find(host, [Button class], Action + 2);
        Stack *column = (Stack *)save.superview;
        Stack *form = (Stack *)column.superview;
        View *second = form.arrangedSubviews[1];
        assert(leading && kept && sibling && form.arrangedSubviews[0] == column);
#if TARGET_OS_IOS
        assert([kept becomeFirstResponder]);
        kept.text = @"Across widths";
        [kept.delegate textViewDidChange:kept];
#else
        assert([window makeFirstResponder:kept]);
        kept.string = @"Across widths";
        [kept didChangeText];
#endif
        kept.selectedRange = selection;
        for (unsigned wide = 0; wide < 2; ++wide) {
            Resize(host, wide ? 800 : 500);
            Editor *first = Find(host, [Editor class], Field + 1);
            assert(!leading.delegate && (wide ? first && first != leading : !first));
            assert(form.arrangedSubviews[0] == column && form.arrangedSubviews[1] == second);
            assert(kept == Find(host, [Editor class], Field + 2) && kept.delegate);
            assert(sibling == Find(host, [Editor class], Field + 3) && sibling.delegate);
            assert(save == Find(host, [Button class], Action + 2));
            assert(NSEqualRanges(kept.selectedRange, selection));
            assert(!strcmp(drafts[2], "Across widths"));
#if TARGET_OS_IOS
            assert(kept.isFirstResponder && [kept.text isEqual:@"Across widths"]);
#else
            assert(window.firstResponder == kept && [kept.string isEqual:@"Across widths"]);
#endif
        }
        // Moving the leading editor splits one branch and merges into the other.
        Editor *moving = Find(host, [Editor class], Field + 1);
        Press(save);
        assert(calls == 14 && !moving.delegate && !kept.delegate && !sibling.delegate);
        assert(form.arrangedSubviews.count == 2);
        assert(![form.arrangedSubviews containsObject:column]);
        assert(![form.arrangedSubviews containsObject:second]);
        assert(Find(form.arrangedSubviews[0], [Editor class], Field + 2));
        assert(Find(form.arrangedSubviews[1], [Editor class], Field + 1));
        assert(Find(form.arrangedSubviews[1], [Editor class], Field + 3));
        puts("Apple mounted control reuse passed");
    }
    return 0;
}
