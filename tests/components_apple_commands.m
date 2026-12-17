// Link the same Zig command example used by the browser and other native hosts.
#import <AppKit/AppKit.h>
#include "burin_components.h"

NSView *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));

static NSButton *Button(NSView *view, NSString *title) {
    if ([view isKindOfClass:NSButton.class] && [((NSButton *)view).title hasPrefix:title])
        return (NSButton *)view;
    for (NSView *child in view.subviews) {
        NSButton *button = Button(child, title);
        if (button) return button;
    }
    return nil;
}

static BOOL HasText(NSView *view, NSString *text) {
    if (!view || view.hidden) return NO;
    if ([view isKindOfClass:NSTextField.class] && [((NSTextField *)view).stringValue isEqual:text]) return YES;
    for (NSView *child in view.subviews) if (HasText(child, text)) return YES;
    return NO;
}

static BOOL Archive(void) {
    uint32_t count = 0;
    const BurinElement *items = burin_ui_elements(&count);
    for (uint32_t i = 0; i < count; ++i)
        if (items[i].role == BURIN_PAGE) return !strcmp(items[i].value, "/archive.html");
    return NO;
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 600, 500)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        NSView *host = BurinCreateComponentView(nil);
        window.contentView = host;
        [host layoutSubtreeIfNeeded];
        NSButton *launcher = Button(host, @"Commands");
        if (!launcher || Archive()) return 1;
        [launcher performClick:nil];
        [host layoutSubtreeIfNeeded];
        NSView *surface = [host valueForKey:@"commands"];
        NSButton *disabled = Button(surface, @"Unavailable");
        if (!disabled || disabled.enabled || burin_ui_command_get(2, 0) != 4) return 2;
        [Button(surface, @"Show details") performClick:nil];
        [host layoutSubtreeIfNeeded];
        if (!HasText(surface, @"Details") || !HasText(surface, @"Saved locally.")) return 3;
        [Button(surface, @"Send notice") performClick:nil];
        if (!HasText(surface, @"Saved") || !burin_ui_command_get(5, 0)) return 4;
        uint32_t first = burin_ui_command_get(5, 0);
        uint32_t lifetime = burin_ui_command_get(8, 0);
        [NSThread sleepForTimeInterval:0.15];
        [launcher performClick:nil];
        [Button(surface, @"Send notice") performClick:nil];
        if (burin_ui_command_get(5, 0) == first || burin_ui_command_get(8, 0) != lifetime) return 10;
        [NSThread sleepForTimeInterval:0.15];
        [(NSButton *)[surface valueForKey:@"closeToast"] performClick:nil];
        if (burin_ui_command_get(5, 0) != first || burin_ui_command_get(8, 0) > lifetime - 300) return 11;
        // Leave the close button targeting a notice already removed from the model.
        [launcher performClick:nil];
        [Button(surface, @"Send notice") performClick:nil];
        if (!burin_ui_command_event(7, 0, NULL, 0)) return 13;
        [(NSButton *)[surface valueForKey:@"closeToast"] performClick:nil];
        if (burin_ui_command_get(5, 0) != first) return 14;
        NSTimer *early = [surface valueForKey:@"expiry"];
        [early fire];
        if (burin_ui_command_get(5, 0) != first || early == [surface valueForKey:@"expiry"]) return 12;
        [NSThread sleepForTimeInterval:burin_ui_command_get(8, 0) / 1000.0 + 0.05];
        [(NSTimer *)[surface valueForKey:@"expiry"] fire];
        if (HasText(surface, @"Saved") || burin_ui_command_get(5, 0)) return 5;

        [launcher performClick:nil];
        NSSearchField *search = [surface valueForKey:@"search"];
        if (!search.currentEditor || window.firstResponder != search.currentEditor) return 6;
        [search.currentEditor insertText:@"archive"];
        if (burin_ui_command_get(2, 0) != 1 || !Button(surface, @"Open archive")) return 7;
        NSEvent *enter = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0
            timestamp:0 windowNumber:window.windowNumber context:nil characters:@"\r"
            charactersIgnoringModifiers:@"\r" isARepeat:NO keyCode:36];
        if (![host performKeyEquivalent:enter]) return 9;
        if (!Archive() || burin_ui_command_get(1, 0) || !surface.hidden) return 8;
        return 0;
    }
}
