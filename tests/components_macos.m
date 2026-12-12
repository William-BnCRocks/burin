#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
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
        NSView *root = BurinCreateComponentView(^(int kind, NSString *path, NSString *body) {
            sent = kind == 3 && [path isEqual:@"/messages"] && [body isEqual:@"body=Blue+%26+gold&intent=send"];
        });
        root.frame = NSMakeRect(0, 0, 800, 640);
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
        [Find(root, @"Sent") performClick:nil];
        NSTextView *restored = Find(root, nil);
        if (edit == restored || ![restored.string isEqual:@"Blue & gold"]) return 2;
        NSButton *send = Find(root, @"Send");
        NSColor *stamp = [NSColor colorWithSRGBRed:20.0/255 green:63.0/255 blue:63.0/255 alpha:1];
        if (!CGColorEqualToColor(send.layer.backgroundColor, stamp.CGColor) ||
            send.layer.cornerRadius != 14 || [Find(root, @"Draft") layer].borderWidth != 1) return 4;
        [send performClick:nil];
        if (!sent) return 3;
        puts("AppKit component edit, navigation and submission passed");
    }
    return 0;
}
