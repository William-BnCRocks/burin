// Link with the components library built from examples/tasks.zig.
#import <TargetConditionals.h>
#if TARGET_OS_IOS
#import "ios_test_tap.h"
typedef UIView View;
typedef UIButton TestButton;
typedef UITextView Editor;
#else
#import <AppKit/AppKit.h>
typedef NSView View;
typedef NSButton TestButton;
typedef NSTextView Editor;
#endif
#include <stdio.h>
#include <stdlib.h>
#include "burin_components.h"

View *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));
static View *host;

#define Check(...) do { if (!(__VA_ARGS__)) { fprintf(stderr, "Tasks line %d: %s\n", __LINE__, #__VA_ARGS__); exit(1); } } while (0)

static id Find(View *view, Class kind, uint32_t key) {
    if ([view isKindOfClass:kind] && view.tag == key) return view;
    for (View *child in view.subviews) {
        id hit = Find(child, kind, key);
        if (hit) return hit;
    }
    return nil;
}

static BOOL Required(View *view) {
    NSString *message = @"Complete all required fields.";
#if TARGET_OS_IOS
    if ([view isKindOfClass:UILabel.class] && !view.hidden && [((UILabel *)view).text isEqual:message]) return YES;
#else
    if ([view isKindOfClass:NSTextField.class] && !view.hidden && [((NSTextField *)view).stringValue isEqual:message]) return YES;
#endif
    for (View *child in view.subviews) if (Required(child)) return YES;
    return NO;
}

static void Press(uint32_t key) {
    TestButton *button = Find(host, [TestButton class], key);
    Check(button.enabled && !button.hidden);
#if TARGET_OS_IOS
    Tap(button);
#else
    Check([NSApp sendAction:button.action to:button.target from:button]);
#endif
}

// Copy fields in projection order and check the mounted values before any action can resave them.
static NSArray *Fields(void) {
    NSMutableArray *fields = [NSMutableArray array];
    uint32_t count = 0;
    const BurinElement *items = burin_ui_elements(&count);
    Check(items && count);
    for (uint32_t i = 0; i < count; ++i) {
        if (items[i].role != BURIN_TEXTAREA) continue;
        Editor *field = Find(host, [Editor class], items[i].id);
        NSString *value = [NSString stringWithUTF8String:items[i].value];
#if TARGET_OS_IOS
        Check([field.text isEqual:value]);
#else
        Check([field.string isEqual:value]);
#endif
        [fields addObject:@[@(items[i].id), value]];
    }
    return fields;
}

static void Edit(uint32_t key, NSString *value) {
    Editor *field = Find(host, [Editor class], key);
    Check(field && field.delegate);
#if TARGET_OS_IOS
    field.text = value;
    [field.delegate textViewDidChange:field];
#else
    field.string = value;
    [field didChangeText];
#endif
    Check([Fields() containsObject:@[@(key), value]]);
}

static uint32_t Add(NSString *title) {
    NSArray *before = Fields();
    Edit(1, title);
    Press(2);
    NSArray *after = Fields();
    Check(after.count == before.count + 1 && [after containsObject:@[@1, @""]]);
    for (NSArray *row in after)
        if ([row[1] isEqual:title] && ![before containsObject:row]) return [row[0] unsignedIntValue];
    return 0;
}

int main(void) {
    @autoreleasepool {
#if !TARGET_OS_IOS
        [NSApplication sharedApplication];
#endif
        burin_ui_reset();
        host = BurinCreateComponentView(^(int kind, NSString *path, NSString *body) {
            (void)kind; (void)path; (void)body;
            Check(0);
        });
#if TARGET_OS_IOS
        host.frame = CGRectMake(0, 0, 700, 900);
        [host layoutIfNeeded];
#else
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 700, 900)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        window.contentView = host;
        [host layoutSubtreeIfNeeded];
#endif
        Edit(1, @"");
        NSArray *initial = Fields();
        Press(2);
        Check(Required(host) && [Fields() isEqual:initial]);

        uint32_t a = Add(@"Cut paper");
        uint32_t b = Add(@"Fold paper");
        Check(a && b && a != b);
        Edit(a, @"Cut draft");
        Edit(b, @"  Fold twice  ");
        Press(b + 1); // Save trims the title.
        NSArray *draft = @[@(a), @"Cut draft"];
        NSArray *saved = @[@(b), @"Fold twice"];
        NSArray *rows = Fields();
        Check([rows indexOfObject:draft] < [rows indexOfObject:saved] && [rows containsObject:saved]);
        Press(b + 3); // Up
        rows = Fields();
        Check([rows indexOfObject:saved] < [rows indexOfObject:draft] && [rows containsObject:draft]);
        Press(b + 2); // Finish
        Press(5); // Done
        NSArray *done = Fields();
        Check([done containsObject:saved] && ![done containsObject:draft] && !Find(host, [Editor class], a));
        Press(3); // All
        Check([Fields() isEqual:rows]);
        Press(7); // Help
        Check(!Fields().count && !Find(host, [Editor class], b));
        Press(8); // Back to tasks
        Check([Fields() containsObject:saved]);
        puts("Mounted Tasks session passed");
    }
    return 0;
}
