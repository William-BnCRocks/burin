// Run in a simulator process with simctl spawn. Without UIApplicationMain,
// dispatch the actions registered on the actual UIKit controls directly.
#import <UIKit/UIKit.h>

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

static BOOL HasLabel(UIView *view, NSString *text) {
    if ([view isKindOfClass:UILabel.class] && [((UILabel *)view).text isEqual:text]) return YES;
    for (UIView *child in view.subviews) if (HasLabel(child, text)) return YES;
    return NO;
}

UIView *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));

static void Tap(UIButton *button) {
    for (id target in button.allTargets) {
        for (NSString *name in [button actionsForTarget:target forControlEvent:UIControlEventTouchUpInside]) {
            SEL action = NSSelectorFromString(name);
            void (*send)(id, SEL, UIButton *) = (void *)[target methodForSelector:action];
            send(target, action, button);
        }
    }
}

int main(void) {
    @autoreleasepool {
        __block BOOL sent = NO;
        __block int effects = 0;
        UIView *root = BurinCreateComponentView(^(int kind, NSString *path, NSString *body) {
            ++effects;
            sent = kind == 3 && [path isEqual:@"/messages"] && [body isEqual:@"body=Blue+%26+gold&intent=send"];
        });
        root.frame = CGRectMake(0, 0, 390, 844);
        [root layoutIfNeeded];
        UITextView *editor = (UITextView *)[root viewWithTag:4];
        if (![editor isKindOfClass:UITextView.class]) return 1;
        UILabel *error = [root valueForKey:@"error"];
        Tap((UIButton *)[root viewWithTag:6]);
        if (error.hidden || ![error.text isEqual:@"Complete all required fields."]) return 5;
        editor.text = @"valid";
        [editor.delegate textViewDidChange:editor];
        if (error.hidden || ![error.text isEqual:@"Complete all required fields."]) return 6;

        // 2048 two-byte characters fit exactly. One more ASCII byte must fail.
        NSString *limit = [@"" stringByPaddingToLength:2048 withString:@"é" startingAtIndex:0];
        editor.text = [limit stringByAppendingString:@"x"];
        [editor.delegate textViewDidChange:editor];
        if (error.hidden || ![error.text isEqual:@"Could not save this edit."]) return 7;
        editor.text = limit;
        [editor.delegate textViewDidChange:editor];
        if (!error.hidden || error.text.length) return 8;

        editor.text = @"Blue & gold";
        [editor.delegate textViewDidChange:editor];
        editor.selectedRange = NSMakeRange(2, 2);
        [editor setMarkedText:@"かな" selectedRange:NSMakeRange(1, 0)];
        if (!editor.markedTextRange) return 10;
        [(id<BurinRefresh>)root render];
        Tap((UIButton *)[root viewWithTag:2]);
        if ([root viewWithTag:4] != editor || !editor.markedTextRange ||
            !HasLabel(root, @"First light, final proofs") || ![error.text isEqual:@"Finish composing text first."]) return 11;
        // A model-driven page change may still arrive while composing.
        if (burin_ui_activate(2) != 1) return 17;
        [(id<BurinRefresh>)root render];
        if ([root viewWithTag:4] != editor || !editor.markedTextRange ||
            !ModelHasDraft("Blue & gold") || !HasLabel(root, @"Re: Winter issue")) return 18;
        if (burin_ui_activate(1) != 1) return 19;
        [(id<BurinRefresh>)root render];
        [editor unmarkText];
        editor.text = @"Blue & gold";
        [editor.delegate textViewDidChange:editor];
        editor.selectedRange = NSMakeRange(2, 2);
        Tap((UIButton *)[root viewWithTag:2]);
        UITextView *restored = (UITextView *)[root viewWithTag:4];
        if (editor != restored || ![restored.text isEqual:@"Blue & gold"] ||
            !NSEqualRanges(editor.selectedRange, NSMakeRange(2, 2)) || !HasLabel(root, @"Re: Winter issue") ||
            HasLabel(root, @"First light, final proofs")) return 2;
        UIButton *send = (UIButton *)[root viewWithTag:6];
        UIColor *stamp = [UIColor colorWithRed:20.0/255 green:63.0/255 blue:63.0/255 alpha:1];
        if (![send.backgroundColor isEqual:stamp] || send.layer.cornerRadius != 14 ||
            [root viewWithTag:5].layer.borderWidth != 1) return 4;
        Tap(send);
        if (!sent) return 3;
        // Replacing the model value invalidates callbacks from old controls.
        if (!burin_ui_edit(4, "remote", 6)) return 12;
        [(id<BurinRefresh>)root render];
        UITextView *current = (UITextView *)[root viewWithTag:4];
        if (current == editor || ![current.text isEqual:@"remote"]) return 13;
        editor.text = @"stale";
        [(id<UITextViewDelegate>)root textViewDidChange:editor];
        if (!ModelHasDraft("remote")) return 16;
        [(id<BurinRefresh>)root render];
        if ([root viewWithTag:4] != current) return 14;
        Tap(send);
        if (effects != 1 || !ModelHasDraft("remote")) return 15;
        puts("UIKit palette, navigation and submission passed");
    }
    return 0;
}
