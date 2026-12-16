#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#include "burin_components.h"
#include <string.h>

static BOOL ModelHasDraft(const char *expected) {
    uint32_t count = 0;
    const BurinElement *items = burin_ui_elements(&count);
    for (uint32_t i = 0; i < count; ++i)
        if (items[i].role == BURIN_TEXTAREA && items[i].id == 4)
            return strcmp(items[i].value, expected) == 0;
    return NO;
}

@protocol BurinRefresh
- (void)render;
@end

static BOOL HasLabel(NSView *view, NSString *text) {
    if ([view isKindOfClass:NSTextField.class] && [((NSTextField *)view).stringValue isEqual:text]) return YES;
    for (NSView *child in view.subviews) if (HasLabel(child, text)) return YES;
    return NO;
}

NSView *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));

static id Find(NSView *v, NSString *label) {
    if (!label && [v isKindOfClass:NSTextView.class]) return v;
    if (label && [v isKindOfClass:NSButton.class] && [((NSButton *)v).title isEqual:label]) return v;
    for (NSView *child in v.subviews) {
        id hit = Find(child, label);
        if (hit) return hit;
    }
    return nil;
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        __block BOOL sent = NO;
        __block int effects = 0;
        NSView *root = BurinCreateComponentView(^(int kind, NSString *path, NSString *body) {
            ++effects;
            sent = kind == 3 && [path isEqual:@"/messages"] && [body isEqual:@"body=Blue+%26+gold&intent=send"];
        });
        root.frame = NSMakeRect(0, 0, 800, 640);
        NSWindow *window = [[NSWindow alloc] initWithContentRect:root.frame styleMask:NSWindowStyleMaskTitled
                                                        backing:NSBackingStoreBuffered defer:NO];
        window.contentView = root;
        [root layoutSubtreeIfNeeded];
        NSTextView *edit = Find(root, nil);
        if (!edit) return 1;
        NSTextField *error = [root valueForKey:@"error"];
        [Find(root, @"Send") performClick:nil];
        if (error.hidden || ![error.stringValue isEqual:@"Complete all required fields."]) return 5;
        edit.string = @"valid";
        [edit didChangeText];
        if (error.hidden || ![error.stringValue isEqual:@"Complete all required fields."]) return 6;

        // 2048 two-byte characters fit exactly. One more ASCII byte must fail.
        NSString *limit = [@"" stringByPaddingToLength:2048 withString:@"é" startingAtIndex:0];
        edit.string = [limit stringByAppendingString:@"x"];
        [edit didChangeText];
        if (error.hidden || ![error.stringValue isEqual:@"Could not save this edit."]) return 7;
        edit.string = limit;
        [edit didChangeText];
        if (!error.hidden || error.stringValue.length) return 8;

        edit.string = @"Blue & gold";
        [edit didChangeText];
        if (![window makeFirstResponder:edit]) return 9;
        [edit setSelectedRange:NSMakeRange(2, 2)];
        [edit setMarkedText:@"かな" selectedRange:NSMakeRange(1, 0) replacementRange:NSMakeRange(2, 2)];
        NSRange marked = edit.markedRange;
        if (!edit.hasMarkedText) return 10;
        [(id<BurinRefresh>)root render];
        [Find(root, @"Sent") performClick:nil];
        if (Find(root, nil) != edit || window.firstResponder != edit ||
            !NSEqualRanges(marked, edit.markedRange) || !HasLabel(root, @"First light, final proofs") ||
            ![error.stringValue isEqual:@"Finish composing text first."]) return 11;
        // A model-driven page change may still arrive while composing.
        if (burin_ui_activate(2) != 1) return 17;
        [(id<BurinRefresh>)root render];
        if (Find(root, nil) != edit || window.firstResponder != edit ||
            !NSEqualRanges(marked, edit.markedRange) ||
            !ModelHasDraft("Blue & gold") || !HasLabel(root, @"Re: Winter issue")) return 18;
        if (burin_ui_activate(1) != 1) return 19;
        [(id<BurinRefresh>)root render];
        [edit unmarkText];
        edit.string = @"Blue & gold";
        [edit didChangeText];
        [edit setSelectedRange:NSMakeRange(2, 2)];
        [Find(root, @"Sent") performClick:nil];
        NSTextView *restored = Find(root, nil);
        if (edit != restored || ![restored.string isEqual:@"Blue & gold"] || window.firstResponder != edit ||
            !NSEqualRanges(edit.selectedRange, NSMakeRange(2, 2)) || !HasLabel(root, @"Re: Winter issue") ||
            HasLabel(root, @"First light, final proofs")) return 2;
        NSButton *send = Find(root, @"Send");
        NSColor *stamp = [NSColor colorWithSRGBRed:20.0/255 green:63.0/255 blue:63.0/255 alpha:1];
        if (!CGColorEqualToColor(send.layer.backgroundColor, stamp.CGColor) ||
            send.layer.cornerRadius != 14 || [Find(root, @"Draft") layer].borderWidth != 1) return 4;
        [send performClick:nil];
        if (!sent) return 3;
        // A changed committed value must replace the editor. Even explicitly
        // replayed callbacks from the detached controls must have no effect.
        if (!burin_ui_edit(4, "remote", 6)) return 12;
        [(id<BurinRefresh>)root render];
        NSTextView *current = Find(root, nil);
        if (current == edit || ![current.string isEqual:@"remote"]) return 13;
        edit.string = @"stale";
        [(id<NSTextViewDelegate>)root textDidChange:[NSNotification notificationWithName:NSTextDidChangeNotification
                                                                                 object:edit]];
        if (!ModelHasDraft("remote")) return 16;
        [(id<BurinRefresh>)root render];
        if (Find(root, nil) != current) return 14;
        [send sendAction:send.action to:send.target];
        if (effects != 1 || !ModelHasDraft("remote")) return 15;
        puts("AppKit component edit, navigation and submission passed");
    }
    return 0;
}
