// Link the components_fonts.zig fixture, platform host and CoreText.
// Use a local DejaVuSansMono.ttf on a host without that family installed.
#import "../hosts/apple_component_fonts.h"
#import <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
typedef UIView View;
typedef UIFont Font;
#else
#import <AppKit/AppKit.h>
typedef NSView View;
typedef NSFont Font;
#endif
View *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));

static Font *Body(View *view) {
#if TARGET_OS_IOS
    if ([view isKindOfClass:UILabel.class] && [((UILabel *)view).text isEqual:@"Body"])
        return ((UILabel *)view).font;
#else
    if ([view isKindOfClass:NSTextField.class] && [((NSTextField *)view).stringValue isEqual:@"Body"])
        return ((NSTextField *)view).font;
#endif
    for (View *child in view.subviews) {
        Font *font = Body(child);
        if (font) return font;
    }
    return nil;
}

static BOOL Check(NSURL *file) {
    @autoreleasepool {
        Font *font = Body(BurinCreateComponentView(nil));
        if (!font) return NO;
        NSLog(@"Body uses %@ (%@)", font.familyName, font.fontName);
        if (!file) return ![font.familyName isEqual:@"DejaVu Sans Mono"];
        NSURL *actual = CFBridgingRelease(CTFontCopyAttribute((__bridge CTFontRef)font, kCTFontURLAttribute));
        return [font.familyName isEqual:@"DejaVu Sans Mono"] &&
            [font.fontName isEqual:@"DejaVuSansMono"] &&
            [actual.URLByResolvingSymlinksInPath.path isEqual:file.URLByResolvingSymlinksInPath.path];
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
#if !TARGET_OS_IOS
        [NSApplication sharedApplication];
#endif
        if (argc != 2) return 1;
        NSURL *file = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]];
        if (!Check(nil)) return 2;
        if (!BurinRegisterFont(file, NULL)) return 3;
        BOOL selected = Check(file);
        if (!BurinUnregisterFont(file, NULL)) return 4;
        if (!selected) return 5;
        return Check(nil) ? 0 : 6;
    }
}
