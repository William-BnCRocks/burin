// Run in a simulator process with simctl spawn. Without UIApplicationMain,
// dispatch the actions registered on the actual UIKit controls directly.
#import <UIKit/UIKit.h>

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
        UIView *root = BurinCreateComponentView(^(int kind, NSString *path, NSString *body) {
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
        Tap((UIButton *)[root viewWithTag:2]);
        UITextView *restored = (UITextView *)[root viewWithTag:4];
        if (editor == restored || ![restored.text isEqual:@"Blue & gold"]) return 2;
        UIButton *send = (UIButton *)[root viewWithTag:6];
        UIColor *stamp = [UIColor colorWithRed:20.0/255 green:63.0/255 blue:63.0/255 alpha:1];
        if (![send.backgroundColor isEqual:stamp] || send.layer.cornerRadius != 14 ||
            [root viewWithTag:5].layer.borderWidth != 1) return 4;
        Tap(send);
        if (!sent) return 3;
        puts("UIKit palette, navigation and submission passed");
    }
    return 0;
}
