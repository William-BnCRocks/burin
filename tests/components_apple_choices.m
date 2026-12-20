// Link with the component ABI built from tests/components_choices.zig.
#import <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#import "ios_test_tap.h"
typedef UIView View;
typedef UISwitch Toggle;
typedef UIPickerView Picker;
typedef UITextView Editor;
#else
#import <AppKit/AppKit.h>
typedef NSView View;
typedef NSButton Toggle;
typedef NSPopUpButton Picker;
typedef NSTextView Editor;
#endif
#include "burin_components.h"
#include <stdio.h>

View *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));

static id Find(View *view, Class type, NSInteger tag) {
    if ([view isKindOfClass:type] && view.tag == tag) return view;
    for (View *child in view.subviews) {
        id found = Find(child, type, tag);
        if (found) return found;
    }
    return nil;
}

static void Resize(View *view, CGFloat width) {
#if TARGET_OS_IOS
    view.frame = CGRectMake(0, 0, width, 800);
    [view layoutIfNeeded];
#else
    [view.window setContentSize:NSMakeSize(width, 800)];
    [view layoutSubtreeIfNeeded];
#endif
}

static BOOL Matches(View *view, BOOL checked, NSInteger selected) {
    Toggle *toggle = Find(view, [Toggle class], 1);
    Picker *picker = Find(view, [Picker class], 2);
    Picker *empty = Find(view, [Picker class], 3);
    if (![toggle.accessibilityLabel isEqual:@"猫: [ ]"] ||
        ![picker.accessibilityLabel isEqual:@"Sort: α"]) return NO;
    BurinChoice choice;
    if (!burin_ui_choice(1, &choice) || choice.checked != (uint32_t)checked ||
        !burin_ui_choice(2, &choice) || choice.selected != (uint32_t)selected) return NO;
    if (burin_ui_viewport_width() < 600) {
        if (![empty.accessibilityLabel isEqual:@"Empty"] ||
            !burin_ui_choice(3, &choice) || choice.selected != UINT32_MAX || choice.count) return NO;
    } else if (empty || burin_ui_choice(3, &choice)) return NO;
#if TARGET_OS_IOS
    return toggle.on == checked && !empty.userInteractionEnabled &&
        [picker numberOfRowsInComponent:0] == 2 && [picker selectedRowInComponent:0] == selected &&
        [[picker.delegate pickerView:picker titleForRow:0 forComponent:0] isEqual:@"A: 猫"] &&
        [[picker.delegate pickerView:picker titleForRow:1 forComponent:0] isEqual:@"Last"] &&
        [picker.accessibilityValue isEqual:selected ? @"Last" : @"A: 猫"];
#else
    return [toggle.title isEqual:@"猫: [ ]"] && toggle.state == (checked ? NSControlStateValueOn : NSControlStateValueOff) &&
        !empty.enabled && !empty.numberOfItems && picker.indexOfSelectedItem == selected &&
        [picker.itemTitles isEqual:@[@"A: 猫", @"Last"]];
#endif
}

static void ChooseFirst(Picker *picker) {
#if TARGET_OS_IOS
    [picker selectRow:0 inComponent:0 animated:NO];
    [picker.delegate pickerView:picker didSelectRow:0 inComponent:0];
#else
    [picker selectItemAtIndex:0];
    [picker sendAction:picker.action to:picker.target];
#endif
}

static int Check(void) {
    burin_ui_set_viewport_width(700);
    uint32_t count;
    if (!burin_ui_elements(&count) || !count) {
        fprintf(stderr, "Choice fixture did not project\n");
        return 11;
    }
    __block NSString *body;
    View *host = BurinCreateComponentView(^(int kind, NSString *path, NSString *data) {
        (void)path;
        if (kind == 3) body = data;
    });
#if TARGET_OS_IOS
    __attribute__((objc_precise_lifetime)) UIWindow *window =
        [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 700, 800)];
    window.rootViewController = [UIViewController new];
    [window.rootViewController.view addSubview:host];
    [window makeKeyAndVisible];
#else
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 700, 800)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = host;
#endif
    Resize(host, 700);
    if (!Matches(host, YES, 1)) return 1;
    // Invalidate the projection just before delivery. The ABI must reject
    // even a valid row until the next projection. Keep the mounted picker.
    if (!burin_ui_set_viewport_width(400)) return 9;
    ChooseFirst(Find(host, [Picker class], 2));
    if (!burin_ui_set_viewport_width(700) || !burin_ui_elements(&count)) return 10;
    if (!Matches(host, YES, 1)) return 2;
    Editor *note = Find(host, [Editor class], 4);
    Toggle *toggle = Find(host, [Toggle class], 1);
    NSRange selection = NSMakeRange(1, 3);
#if TARGET_OS_IOS
    if (![note becomeFirstResponder]) return 12;
    note.text = @"draft";
    note.selectedRange = selection;
    toggle.on = NO;
    DispatchControlEvent(toggle, UIControlEventValueChanged);
#else
    if (![window makeFirstResponder:note]) return 12;
    note.string = @"draft";
    note.selectedRange = selection;
    [toggle performClick:nil];
#endif
    if (!Matches(host, NO, 1)) return 3;
    note = Find(host, [Editor class], 4);
#if TARGET_OS_IOS
    if (!note.isFirstResponder) return 13;
#else
    if (window.firstResponder != note) return 13;
#endif
    if (!NSEqualRanges(note.selectedRange, selection)) return 14;
    ChooseFirst(Find(host, [Picker class], 2));
    if (!Matches(host, NO, 0)) return 4;
    Resize(host, 400);
    if (burin_ui_viewport_width() >= 600 || !Matches(host, NO, 0)) return 5;
    Resize(host, 700);
    if (burin_ui_viewport_width() < 600 || !Matches(host, NO, 0)) return 6;
    note = Find(host, [Editor class], 4);
#if TARGET_OS_IOS
    if (![note.text isEqual:@"draft"]) return 7;
    Tap(Find(host, UIButton.class, 5));
#else
    if (![note.string isEqual:@"draft"]) return 7;
    [(NSButton *)Find(host, NSButton.class, 5) performClick:nil];
#endif
    return [body isEqual:@"sort=a%26b&note=draft&action=save"] ? 0 : 8;
}

int main(void) {
    @autoreleasepool {
#if !TARGET_OS_IOS
        [NSApplication sharedApplication];
#endif
        int result = Check();
        if (result) fprintf(stderr, "Apple choice check %d failed\n", result);
        else puts("Apple choices passed");
        return result;
    }
}
