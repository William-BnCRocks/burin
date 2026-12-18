// Run in a simulator process with simctl spawn, linked like
// components_fonts_apple.m against the components_fonts.zig fixture.
// That test proves which font the UIKit label selects; this one proves the
// registered face is what UIKit actually draws, and that release restores
// the fallback for new views while an existing label stays drawable.
#import "../hosts/apple_component_fonts.h"
#import <UIKit/UIKit.h>

UIView *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));

static UILabel *Body(UIView *view) {
    if ([view isKindOfClass:UILabel.class] && [((UILabel *)view).text isEqual:@"Body"]) return (UILabel *)view;
    for (UIView *child in view.subviews) {
        UILabel *label = Body(child);
        if (label) return label;
    }
    return nil;
}

// Draws the label's own layer at scale 1 into an opaque white bitmap.
static NSData *Render(UILabel *label) {
    label.frame = CGRectMake(0, 0, 160, 40);
    label.textColor = UIColor.blackColor;
    label.backgroundColor = UIColor.whiteColor;
    [label layoutIfNeeded];
    NSMutableData *pixels = [NSMutableData dataWithLength:160 * 40 * 4];
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(pixels.mutableBytes, 160, 40, 8, 160 * 4, space,
                                                 kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!context) return nil;
    CGContextTranslateCTM(context, 0, 40);
    CGContextScaleCTM(context, 1, -1);
    [label.layer renderInContext:context];
    CGContextRelease(context);
    return pixels;
}

static NSUInteger Ink(NSData *pixels) {
    const uint8_t *p = pixels.bytes;
    NSUInteger ink = 0;
    for (NSUInteger i = 0; i < pixels.length; i += 4) ink += p[i] < 128;
    return ink;
}

// Monospace advance is a property of the drawn face, not of the family name.
static BOOL Monospaced(UIFont *font) {
    CGFloat narrow = [@"iiiiiiii" sizeWithAttributes:@{NSFontAttributeName: font}].width;
    CGFloat wide = [@"MMMMMMMM" sizeWithAttributes:@{NSFontAttributeName: font}].width;
    return fabs(narrow - wide) < 0.01;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 1;
        NSURL *file = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];

        UILabel *fallback = Body(BurinCreateComponentView(nil));
        NSData *before = Render(fallback);
        if (!fallback || !before || !Ink(before) || [fallback.font.familyName isEqual:@"DejaVu Sans Mono"]) return 2;
        if (Monospaced(fallback.font)) return 3;

        if (!BurinRegisterFont(file, NULL)) return 4;
        UILabel *mono = Body(BurinCreateComponentView(nil));
        NSData *registered = Render(mono);
        if (![mono.font.fontName isEqual:@"DejaVuSansMono"] || !Monospaced(mono.font)) return 5;
        if (!registered || !Ink(registered) || [registered isEqual:before]) return 6;

        if (!BurinUnregisterFont(file, NULL)) return 7;
        // A second release of the same file must fail rather than silently succeed.
        if (BurinUnregisterFont(file, NULL)) return 8;
        UILabel *after = Body(BurinCreateComponentView(nil));
        NSData *released = Render(after);
        if ([after.font.familyName isEqual:@"DejaVu Sans Mono"] || ![released isEqual:before]) return 9;
        // The label created while registered still holds its resolved font and draws.
        if (!Ink(Render(mono))) return 10;

        // Registration is repeatable after release.
        if (!BurinRegisterFont(file, NULL)) return 11;
        UILabel *again = Body(BurinCreateComponentView(nil));
        BOOL same = [again.font.fontName isEqual:@"DejaVuSansMono"] && [Render(again) isEqual:registered];
        if (!BurinUnregisterFont(file, NULL) || !same) return 12;
        printf("UIKit font registration, drawing and release passed (ink %lu -> %lu)\n",
               (unsigned long)Ink(before), (unsigned long)Ink(registered));
    }
    return 0;
}
