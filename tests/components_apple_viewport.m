// Exercise refused edits and widths against the compiled tests/components_apple_viewport.zig ABI.
#import <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#import "ios_test_tap.h"
typedef UIView View;
typedef UITextView Editor;
typedef UITextView Secure;
#else
#import <AppKit/AppKit.h>
typedef NSView View;
typedef NSTextView Editor;
typedef NSSecureTextField Secure;
#endif
#include <stdio.h>
#include "burin_components.h"

View *BurinCreateComponentView(void (^effect)(int, NSString *, NSString *));

static NSString *body;
static NSString *const rejected = @"Could not save this edit.";
static NSString *const hidden = @"A hidden field has an edit that could not be saved. Widen the view to correct it.";

static void Collect(View *view, Class kind, NSMutableArray *out) {
    if ([view isKindOfClass:kind]) [out addObject:view];
    for (View *child in view.subviews) Collect(child, kind, out);
}

static id Labelled(View *host, Class kind, NSString *label) {
    NSMutableArray *all = [NSMutableArray array];
    Collect(host, kind, all);
    id hit = nil;
    for (id control in all) {
        if (![[control accessibilityLabel] isEqual:label]) continue;
        if (hit) return nil; // A stale duplicate is a failure.
        hit = control;
    }
    return hit;
}

static id Button(View *host, NSString *title) {
    NSMutableArray *all = [NSMutableArray array];
#if TARGET_OS_IOS
    Collect(host, UIButton.class, all);
    for (UIButton *button in all)
        if ([button.configuration.attributedTitle.string isEqual:title]) return button;
#else
    Collect(host, NSButton.class, all);
    for (NSButton *button in all)
        if ([button.title isEqual:title]) return button;
#endif
    return nil;
}

static BOOL Shown(View *host, NSString *text) {
    NSMutableArray *all = [NSMutableArray array];
#if TARGET_OS_IOS
    Collect(host, UILabel.class, all);
    for (UILabel *label in all)
        if (!label.hidden && [label.text isEqual:text]) return YES;
#else
    Collect(host, NSTextField.class, all);
    for (NSTextField *label in all)
        if (!label.hidden && [label.stringValue isEqual:text]) return YES;
#endif
    return NO;
}

static void Press(id button) {
#if TARGET_OS_IOS
    Tap(button);
#else
    NSButton *control = button;
    [NSApp sendAction:control.action to:control.target from:control];
#endif
}

static BOOL Submit(View *host) {
    body = nil;
    Press(Button(host, @"Save"));
    return body != nil;
}

static void Type(Editor *field, NSString *text) {
#if TARGET_OS_IOS
    field.text = text;
    [field.delegate textViewDidChange:field];
#else
    field.string = text;
    [field didChangeText];
#endif
}

static NSString *Text(Editor *field) {
#if TARGET_OS_IOS
    return field.text;
#else
    return field.string;
#endif
}

static void Resize(View *host, CGFloat width, CGFloat height) {
#if TARGET_OS_IOS
    host.frame = CGRectMake(0, 0, width, height);
    [host layoutIfNeeded];
#else
    [host.window setContentSize:CGSizeMake(width, height)];
    [host layoutSubtreeIfNeeded];
#endif
}

// Let deferred host work run, then lay out as a display pass would.
static void Settle(View *host) {
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
#if TARGET_OS_IOS
    [host layoutIfNeeded];
#else
    [host layoutSubtreeIfNeeded];
#endif
}

#if !TARGET_OS_IOS
// AppKit edits a secure field through the window's field editor.
static NSTextView *Editing(Secure *field) {
    return (NSTextView *)field.currentEditor;
}
#endif

static NSString *Value(Secure *field) {
#if TARGET_OS_IOS
    return field.text;
#else
    return Editing(field) ? Editing(field).string : field.stringValue;
#endif
}

static BOOL Focused(Secure *field) {
#if TARGET_OS_IOS
    return field.isFirstResponder;
#else
    return Editing(field) && field.window.firstResponder == Editing(field);
#endif
}

// Type as the user would. AppKit needs the field editor, so it focuses first.
static BOOL Enter(Secure *field, NSString *text) {
#if TARGET_OS_IOS
    field.text = text;
    [field.delegate textViewDidChange:field];
    return field.window && [field becomeFirstResponder];
#else
    if (!Focused(field) && ![field.window makeFirstResponder:field]) return NO;
    NSTextView *editor = Editing(field);
    editor.string = text;
    [editor didChangeText];
    return YES;
#endif
}

static BOOL Compose(Secure *field, NSString *text) {
#if TARGET_OS_IOS
    field.selectedRange = NSMakeRange(field.text.length, 0);
    [field setMarkedText:text selectedRange:NSMakeRange(text.length, 0)];
    return field.markedTextRange != nil;
#else
    NSTextView *editor = Editing(field);
    editor.selectedRange = NSMakeRange(editor.string.length, 0);
    [editor setMarkedText:text selectedRange:NSMakeRange(text.length, 0) replacementRange:NSMakeRange(NSNotFound, 0)];
    return editor.hasMarkedText;
#endif
}

static void Unmark(Secure *field) {
#if TARGET_OS_IOS
    [field unmarkText];
#else
    [Editing(field) unmarkText];
#endif
}

// Read the model directly. Submitting would save the mounted editor again.
static BOOL NoteEquals(NSString *expected) {
    uint32_t count = 0;
    const BurinElement *items = burin_ui_elements(&count);
    for (uint32_t i = 0; items && i < count; ++i)
        if (items[i].role == BURIN_TEXTAREA && items[i].id == 2)
            return [[NSString stringWithUTF8String:items[i].value] isEqual:expected];
    return NO;
}

static BOOL Focus(Editor *field) {
#if TARGET_OS_IOS
    return field.window && [field becomeFirstResponder];
#else
    return [field.window makeFirstResponder:field];
#endif
}

static BOOL Holds(Editor *field) {
#if TARGET_OS_IOS
    return field.isFirstResponder;
#else
    return field.window.firstResponder == field;
#endif
}

#if TARGET_OS_IOS
static int CheckComposition(View *host) {
    Editor *note = Labelled(host, [Editor class], @"Note");
    Type(note, @"a");
    for (int cancel = 0; cancel < 2; ++cancel) {
        NSString *before = note.text;
        note.selectedRange = NSMakeRange(before.length, 0);
        [note setMarkedText:@"b" selectedRange:NSMakeRange(1, 0)];
        if (!note.markedTextRange || ![note.text isEqual:[before stringByAppendingString:@"b"]]) return 60;
        Resize(host, 500, 200);
        if (burin_ui_viewport_width() != 700 || Labelled(host, [Editor class], @"Note") != note ||
            !note.markedTextRange || !NoteEquals(before)) return 61;
        Resize(host, 700, 200);
        if (Labelled(host, [Editor class], @"Note") != note || !note.markedTextRange ||
            !NoteEquals(before) || ![[host valueForKey:@"viewportPending"] boolValue]) return 62;

        // Simulate an IME finishing without a final delegate notification.
        id<UITextViewDelegate> delegate = note.delegate;
        note.delegate = nil;
        if (cancel) [note setMarkedText:@"" selectedRange:NSMakeRange(0, 0)];
        [note unmarkText];
        note.delegate = delegate;
        [host setNeedsLayout];
        [host layoutIfNeeded];
        if (note.markedTextRange || ![note.text isEqual:@"ab"] || !NoteEquals(@"ab") ||
            Labelled(host, [Editor class], @"Note") != note || burin_ui_viewport_width() != 700 ||
            [[host valueForKey:@"viewportPending"] boolValue]) return 63;
    }
    Type(note, @"");
    return 0;
}
#endif

// Before any width the whole tree overflows, so a new host cannot display
// it. The first accepted width mounts the page and retires that message,
// but a refused draft afterwards keeps its own through later projections.
static int CheckFirstMount(void) {
    NSString *const unable = @"Unable to display content.";
    NSString *refused = [@"" stringByPaddingToLength:4097 withString:@"7" startingAtIndex:0];
    for (int draft = 0; draft < 2; ++draft) {
        burin_ui_reset();
        View *host = BurinCreateComponentView(^(int kind, NSString *path, NSString *data) {
            (void)kind; (void)path; (void)data;
        });
        if (burin_ui_viewport_width() != 0 || !Shown(host, unable) || Labelled(host, [Secure class], @"PIN")) return 70;
#if !TARGET_OS_IOS
        NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 700, 200)
            styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
        window.contentView = host;
#endif
        Resize(host, 700, 200);
        Secure *pin = Labelled(host, [Secure class], @"PIN");
        if (burin_ui_viewport_width() != 700 || Shown(host, unable) || !pin ||
            !Labelled(host, [Editor class], @"Note") || Shown(host, rejected)) return 71;
        if (!draft) continue;
        Enter(pin, refused);
        if (!Shown(host, rejected) || Shown(host, unable)) return 72;
        Resize(host, 500, 200);
        pin = Labelled(host, [Secure class], @"PIN");
        if (burin_ui_viewport_width() != 500 || !pin || ![Value(pin) isEqual:refused] ||
            !Shown(host, rejected) || Shown(host, unable)) return 73;
        Enter(pin, @"");
        if (Shown(host, rejected) || Shown(host, unable)) return 74;
    }
    burin_ui_reset();
    return 0;
}

static BOOL Unlock(View *host) {
    body = nil;
    Press(Button(host, @"Unlock"));
    return body != nil;
}

// A memo shown only below 400 keeps a refused draft while a wide width hides
// it. A long PIN then refuses 300 for space until the lock link reopens the
// same page at 300, clearing the PIN. That returns the memo with its draft.
static int CheckSamePageLink(View *host) {
    Resize(host, 1000, 200);
    Press(Button(host, @"Report"));
    Press(Button(host, @"Vault"));
    Secure *pin = Labelled(host, [Secure class], @"PIN");
    if (burin_ui_viewport_width() != 1000 || !pin || Labelled(host, [Editor class], @"Memo") ||
        !Button(host, @"Lock") || !Button(host, @"Unlock")) return 80;
    Resize(host, 300, 200);
    Editor *memo = Labelled(host, [Editor class], @"Memo");
    if (burin_ui_viewport_width() != 300 || !memo || !Button(host, @"Keep")) return 81;
    NSString *refused = [@"" stringByPaddingToLength:4097 withString:@"7" startingAtIndex:0];
    Type(memo, refused);
    if (!Shown(host, rejected) || ![Text(memo) isEqual:refused]) return 82;
    Resize(host, 700, 200);
    if (burin_ui_viewport_width() != 700 || Labelled(host, [Editor class], @"Memo") ||
        Unlock(host) || !Shown(host, hidden)) return 83;
    NSString *full = [@"" stringByPaddingToLength:4096 withString:@"7" startingAtIndex:0];
    pin = Labelled(host, [Secure class], @"PIN");
    if (pin) Enter(pin, full);
    if (!pin || ![Value(pin) isEqual:full] || Shown(host, rejected) || Shown(host, hidden)) return 84;
    Resize(host, 300, 200);
    if (burin_ui_viewport_width() != 700 || Labelled(host, [Editor class], @"Memo") || Button(host, @"Keep") ||
        Labelled(host, [Secure class], @"PIN") != pin || ![Value(pin) isEqual:full]) return 85;

    Press(Button(host, @"Lock"));
    memo = Labelled(host, [Editor class], @"Memo");
    pin = Labelled(host, [Secure class], @"PIN");
    if (burin_ui_viewport_width() != 300 || !memo || !Button(host, @"Keep") || !pin ||
        ![Value(pin) isEqual:@""]) return 86;
    if (![Text(memo) isEqual:refused] || !Shown(host, rejected) || Shown(host, hidden)) return 87;
    if (Unlock(host) || ![Text(memo) isEqual:refused] || !Shown(host, rejected)) return 88;
    Type(memo, @"ok");
    if (Shown(host, rejected) || !Unlock(host) || ![body isEqual:@"pin=&memo=ok&action=unlock"] ||
        Shown(host, hidden)) return 89;
    Resize(host, 700, 200);
    if (burin_ui_viewport_width() != 700 || Labelled(host, [Editor class], @"Memo")) return 90;
    Resize(host, 300, 200);
    memo = Labelled(host, [Editor class], @"Memo");
    if (burin_ui_viewport_width() != 300 || !memo || ![Text(memo) isEqual:@"ok"] || Shown(host, rejected) ||
        !Unlock(host) || ![body isEqual:@"pin=&memo=ok&action=unlock"]) return 91;
    return 0;
}

static int Check(void) {
    int mounted = CheckFirstMount();
    if (mounted) return mounted;

    // The account page fits 700 and overflows from 900, which keeps 700.
    burin_ui_set_viewport_width(700);
    if (burin_ui_viewport_width() != 700) return 10;
    if (burin_ui_set_viewport_width(1000) || burin_ui_viewport_width() != 700) return 11;

    View *host = BurinCreateComponentView(^(int kind, NSString *path, NSString *data) {
        (void)path;
        if (kind == 3) body = data;
    });
#if !TARGET_OS_IOS
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 700, 200)
        styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    window.contentView = host;
#endif
    Resize(host, 700, 200);
    Secure *pin = Labelled(host, [Secure class], @"PIN");
    if (!pin || !Labelled(host, [Editor class], @"Note") || !Button(host, @"Report") ||
        Button(host, @"Details") || Shown(host, @"Row")) return 20;
    BOOL focus = Enter(pin, @"1234");
#if !TARGET_OS_IOS
    if (!focus) return 21;
#endif
    if (!Submit(host) || ![body isEqual:@"pin=1234&note=&action=save"]) return 22;

    // A refused secure edit stays in the replacement editor when a width
    // change rebuilds its page, and the accepted value is never submitted.
    NSString *refused = [@"" stringByPaddingToLength:4097 withString:@"7" startingAtIndex:0];
    Enter(pin, refused);
    if (Submit(host)) return 23;
    Resize(host, 500, 200);
    Secure *replaced = Labelled(host, [Secure class], @"PIN");
    if (!replaced || replaced == pin || Labelled(host, [Editor class], @"Note") ||
        ![Value(replaced) isEqual:refused]) return 24;
    if (focus && !Focused(replaced)) return 25;
    if (Submit(host)) return 26;
    Resize(host, 700, 200);
    pin = Labelled(host, [Secure class], @"PIN");
    if (!pin || ![Value(pin) isEqual:refused] || Submit(host)) return 27;
    Enter(pin, @"5678");
    if (!Submit(host) || ![body isEqual:@"pin=5678&note=&action=save"]) return 28;

#if !TARGET_OS_IOS
    // Correct each kind first while the other draft is still refused.
    Editor *ordinary = Labelled(host, [Editor class], @"Note");
    if (!Enter(pin, refused) || !Shown(host, rejected)) return 33;
    Type(ordinary, @"x\ny");
    Type(ordinary, @"");
    if (!Shown(host, rejected) || Submit(host) || !Shown(host, rejected)) return 34;
    if (!Enter(pin, @"5678") || Shown(host, rejected)) return 35;
    Type(ordinary, @"x\ny");
    if (!Shown(host, rejected) || !Enter(pin, refused) || !Enter(pin, @"5678") ||
        !Shown(host, rejected) || Submit(host)) return 36;
    Type(ordinary, @"");
    if (Shown(host, rejected) || !Focused(pin)) return 37;
#endif

    // Secure composition that ends on the characters it shows reports no
    // edit. The pending width still follows once those characters are saved.
    if (focus && Compose(pin, @"9")) {
        Resize(host, 500, 200);
        if (!Labelled(host, [Editor class], @"Note") || burin_ui_viewport_width() != 700) return 30;
        Unmark(pin);
        Settle(host);
        if (Labelled(host, [Editor class], @"Note") || burin_ui_viewport_width() != 500) return 31;
        if (!Submit(host) || ![body isEqual:@"pin=56789&note=&action=save"]) return 32;
        Resize(host, 700, 200);
    }

#if TARGET_OS_IOS
    int failure = CheckComposition(host);
    if (failure) return failure;
#endif

    // Two forms post to the same endpoint. A hidden refused draft blocks only
    // the submit that serializes it; the other form still sends its fields.
    Type(Labelled(host, [Editor class], @"Note"), @"x\ny");
    if (!Shown(host, rejected)) return 50;
    Resize(host, 500, 200);
    if (Labelled(host, [Editor class], @"Note") || Submit(host) || !Shown(host, hidden)) return 51;
    Type(Labelled(host, [Editor class], @"Code"), @"42");
    body = nil;
    Press(Button(host, @"Send"));
    if (![body isEqual:@"code=42&action=send"] || Shown(host, hidden)) return 52;
    // Leaving the page retires the hidden draft, as navigation clears the PIN.
    Press(Button(host, @"Report"));
    if (!Button(host, @"Account") || Labelled(host, [Secure class], @"PIN")) return 55;
    Press(Button(host, @"Account"));
    Resize(host, 700, 200);
    Editor *note = Labelled(host, [Editor class], @"Note");
    if (!note || ![Text(note) isEqual:@""] || Shown(host, rejected)) return 53;
    if (!Submit(host) || ![body isEqual:@"pin=&note=&action=save"]) return 54;

    // A long code leaves no room for the compact submit, so the narrow width
    // is refused and the mounted page stays. Returning, shortening the code
    // and crossing back installs that width and its control.
    NSString *full = [@"" stringByPaddingToLength:4096 withString:@"7" startingAtIndex:0];
    Editor *code = Labelled(host, [Editor class], @"Code");
    Type(code, full);
    if (Shown(host, rejected)) return 42;
    Resize(host, 300, 200);
    for (int pass = 0; pass < 2; ++pass) {
        if (burin_ui_viewport_width() != 700 || Button(host, @"Go") || !Labelled(host, [Editor class], @"Note") ||
            Labelled(host, [Editor class], @"Code") != code || ![Text(code) isEqual:full] || Shown(host, rejected)) return 43;
        Settle(host);
    }
    Resize(host, 700, 200);
    Type(code, @"42");
    if (burin_ui_viewport_width() != 700 || Button(host, @"Go")) return 44;
    Resize(host, 300, 200);
    code = Labelled(host, [Editor class], @"Code");
    if (burin_ui_viewport_width() != 300 || !Button(host, @"Go") || Labelled(host, [Editor class], @"Note") ||
        ![Text(code) isEqual:@"42"]) return 45;

    // Shortening at the refused width installs it without another resize,
    // keeping the corrected value and its focus.
    Resize(host, 700, 200);
    code = Labelled(host, [Editor class], @"Code");
    BOOL held = Focus(code);
    Type(code, full);
    Resize(host, 300, 200);
    if (burin_ui_viewport_width() != 700 || Button(host, @"Go") || Labelled(host, [Editor class], @"Code") != code ||
        ![Text(code) isEqual:full] || (held && !Holds(code))) return 46;
    Type(code, @"42");
    Settle(host);
    code = Labelled(host, [Editor class], @"Code");
    if (burin_ui_viewport_width() != 300 || !Button(host, @"Go") || ![Text(code) isEqual:@"42"] ||
        (held && !Holds(code)) || Shown(host, rejected)) return 47;
    // The installed width refuses a code that would no longer fit, and the
    // refused draft stays until it is corrected.
    Type(code, full);
    if (!Shown(host, rejected) || ![Text(code) isEqual:full] || !Button(host, @"Go")) return 48;
    Type(code, @"");
    Resize(host, 700, 200);
    if (Shown(host, rejected) || burin_ui_viewport_width() != 700 || Button(host, @"Go")) return 49;

    // An overflow no edit can relieve is offered again after leaving and
    // after shortening, and each refusal keeps the editor and model value.
    note = Labelled(host, [Editor class], @"Note");
    Type(note, @"abc");
    Resize(host, 1000, 200);
    Resize(host, 700, 200);
    Resize(host, 1000, 200);
    Type(note, @"ab");
    for (int pass = 0; pass < 2; ++pass) {
        Settle(host);
        if (burin_ui_viewport_width() != 700 || Shown(host, @"Row") || Labelled(host, [Editor class], @"Note") != note ||
            ![Text(note) isEqual:@"ab"] || !NoteEquals(@"ab") || Shown(host, rejected)) return 56;
    }
    Resize(host, 700, 200);
    Type(note, @"");

    // Report overflows from 600 below 900, so at 700 its link is refused and
    // the account page keeps its controls and a valid password.
    pin = Labelled(host, [Secure class], @"PIN");
    Enter(pin, @"4321");
    Press(Button(host, @"Report"));
    if (burin_ui_viewport_width() != 700 || Button(host, @"Account") || Labelled(host, [Secure class], @"PIN") != pin ||
        ![Value(pin) isEqual:@"4321"] || Labelled(host, [Editor class], @"Note") != note ||
        !Shown(host, @"The content is too large.")) return 38;
    if (!Submit(host) || ![body isEqual:@"pin=4321&note=&action=save"]) return 39;

    // Account refuses 1000 and keeps 700. The link measures Report at the
    // view's 1000 instead, so the press installs the page and that width.
    Resize(host, 1000, 200);
    if (burin_ui_viewport_width() != 700 || Labelled(host, [Editor class], @"Note") != note ||
        Labelled(host, [Secure class], @"PIN") != pin || ![Value(pin) isEqual:@"4321"] ||
        Shown(host, @"Row") || Shown(host, @"Unable to display content.")) return 40;
    Press(Button(host, @"Report"));
    if (burin_ui_viewport_width() != 1000 || !Button(host, @"Details") || Shown(host, @"Row") ||
        Labelled(host, [Secure class], @"PIN") || Shown(host, @"The content is too large.")) return 41;
    Settle(host);
    if (burin_ui_viewport_width() != 1000 || !Button(host, @"Details") ||
        Labelled(host, [Secure class], @"PIN")) return 41;

    // Report refuses 700 and keeps 1000. Account fits the view's 700, and
    // the navigation that left it cleared the password.
    Resize(host, 700, 200);
    if (burin_ui_viewport_width() != 1000 || !Button(host, @"Details") || Shown(host, @"Row")) return 57;
    Press(Button(host, @"Account"));
    pin = Labelled(host, [Secure class], @"PIN");
    if (burin_ui_viewport_width() != 700 || !pin || ![Value(pin) isEqual:@""] || Button(host, @"Details") ||
        !Labelled(host, [Editor class], @"Note") || Shown(host, @"Row") ||
        Shown(host, @"The content is too large.")) return 58;
    if (!Submit(host) || ![body isEqual:@"pin=&note=&action=save"]) return 59;
    return CheckSamePageLink(host);
}

int main(void) {
    @autoreleasepool {
#if !TARGET_OS_IOS
        [NSApplication sharedApplication];
#endif
        int failure = Check();
        if (failure) fprintf(stderr, "viewport edit check %d failed\n", failure);
        else puts("Refused viewport edits and widths passed");
        return failure;
    }
}
