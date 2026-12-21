// xcrun --sdk macosx clang -fobjc-arc -mmacosx-version-min=11.0 -Iinclude -c hosts/macos/BurinComponents.m
// Link AppKit, QuartzCore and the Zig ABI. Install BurinCreateComponentView(effect) on the main thread.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import "../apple_component_snapshot.h"
#import "../apple_component_commands.h"

typedef void (^BurinEffect)(int, NSString *, NSString *);

static NSColor *Color(uint32_t rgba) {
    return [NSColor colorWithSRGBRed:(rgba >> 24) / 255.0 green:((rgba >> 16) & 255) / 255.0
                           blue:((rgba >> 8) & 255) / 255.0 alpha:(rgba & 255) / 255.0];
}

static NSFont *Font(const BurinElement *element) {
    BurinElement e = *element;
    const NSFontWeight weights[] = { NSFontWeightRegular, NSFontWeightUltraLight, NSFontWeightThin,
        NSFontWeightLight, NSFontWeightRegular, NSFontWeightMedium, NSFontWeightSemibold,
        NSFontWeightBold, NSFontWeightHeavy, NSFontWeightBlack };
    CGFloat size = e.font_size ?: NSFont.systemFontSize;
    NSFontWeight weight = weights[MIN(9, (e.weight + 50) / 100)];
    NSString *family = String(burin_ui_font_family(element));
    if (family.length) {
        NSFontDescriptor *descriptor = [NSFontDescriptor fontDescriptorWithFontAttributes:@{
            NSFontFamilyAttribute: family, NSFontTraitsAttribute: @{NSFontWeightTrait: @(weight)}
        }];
        NSFont *font = [NSFont fontWithDescriptor:descriptor size:size];
        if (font && [font.familyName caseInsensitiveCompare:family] == NSOrderedSame) return font;
    }
    return [NSFont systemFontOfSize:size weight:weight];
}

static NSTextAlignment Alignment(BurinElement e) {
    return e.align == 1 ? NSTextAlignmentCenter : e.align == 2 ? NSTextAlignmentRight : NSTextAlignmentLeft;
}

static void SetTitle(NSButton *button, BurinElement e, NSString *text) {
    NSMutableParagraphStyle *paragraph = [NSMutableParagraphStyle new];
    paragraph.alignment = Alignment(e);
    paragraph.firstLineHeadIndent = paragraph.headIndent = e.padding;
    paragraph.tailIndent = -e.padding;
    button.attributedTitle = [[NSAttributedString alloc] initWithString:text attributes:@{
        NSFontAttributeName: button.font, NSForegroundColorAttributeName: Color(e.foreground),
        NSParagraphStyleAttributeName: paragraph,
    }];
}

static CGFloat TitleWidth(NSButton *button, BurinElement e, NSString *text) {
    return [text sizeWithAttributes:@{NSFontAttributeName: button.font}].width + 2 * e.padding;
}

static void BurinRefreshTitle(BurinStackChild *child, const BurinElement *element) {
    NSButton *button = (NSButton *)child.views.firstObject;
    NSString *text = String(element->text);
    SetTitle(button, *element, text);
    [button setAccessibilityLabel:text];
    button.layer.backgroundColor = Color(element->background).CGColor;
    child.titleHeight.constant = button.intrinsicContentSize.height + 2 * element->padding;
    if (child.titleWidth) child.titleWidth.constant = TitleWidth(button, *element, text);
}

static void BurinApplyStyle(NSView *view, BurinElement e) {
    view.wantsLayer = YES;
    view.layer.backgroundColor = Color(e.background).CGColor;
    view.layer.borderColor = Color(e.border).CGColor;
    view.layer.borderWidth = e.border_width;
    view.layer.cornerRadius = e.radius;
    view.layer.masksToBounds = e.radius > 0;
    if (e.min_height) [view.heightAnchor constraintGreaterThanOrEqualToConstant:e.min_height].active = YES;
}

static NSStackView *Stack(BurinElement e) {
    NSStackView *stack = [NSStackView new];
    stack.spacing = e.gap;
    stack.distribution = NSStackViewDistributionFill;
    stack.detachesHiddenViews = NO;
    stack.orientation = (e.role == BURIN_ROW || e.role == BURIN_NAV) ? NSUserInterfaceLayoutOrientationHorizontal :
        NSUserInterfaceLayoutOrientationVertical;
    stack.alignment = (e.role != BURIN_ROW && e.role != BURIN_NAV) ? NSLayoutAttributeLeading :
        e.align == 1 ? NSLayoutAttributeCenterY : e.align == 2 ? NSLayoutAttributeBottom : NSLayoutAttributeTop;
    CGFloat p = e.padding;
    stack.edgeInsets = NSEdgeInsetsMake(p, p, p, p);
    BurinApplyStyle(stack, e);
    return stack;
}

// A nonzero limit caps the view within the padding. It fills below the
// window's own size, so it never resizes the window or hugs its content.
static void Insert(NSStackView *stack, NSView *view, NSUInteger index, CGFloat limit) {
    view.translatesAutoresizingMaskIntoConstraints = NO;
    [stack insertArrangedSubview:view atIndex:index];
    if (stack.orientation != NSUserInterfaceLayoutOrientationVertical) return;
    CGFloat inset = 2 * stack.edgeInsets.left;
    NSLayoutConstraint *fill = [view.widthAnchor constraintEqualToAnchor:stack.widthAnchor constant:-inset];
    if (limit) {
        fill.priority = NSLayoutPriorityDragThatCannotResizeWindow;
        [NSLayoutConstraint activateConstraints:@[
            [view.widthAnchor constraintLessThanOrEqualToAnchor:stack.widthAnchor constant:-inset],
            [view.widthAnchor constraintLessThanOrEqualToConstant:limit],
        ]];
    }
    fill.active = YES;
}

static void Add(NSStackView *stack, NSView *view, CGFloat limit) {
    Insert(stack, view, stack.arrangedSubviews.count, limit);
}

static NSTextField *Label(const BurinElement *element, NSString *text) {
    BurinElement e = *element;
    NSTextField *label = [NSTextField wrappingLabelWithString:text];
    label.font = Font(element);
    label.textColor = Color(e.foreground);
    label.alignment = Alignment(e);
    if (e.role == BURIN_HEADING || e.role == BURIN_TITLE)
        [label setAccessibilityRole:@"AXHeading"];
    return label;
}

@interface BurinEditor : NSTextView
@property(nonatomic) uint32_t elementID;
@end
@implementation BurinEditor
- (NSInteger)tag { return self.elementID; }
@end

@interface BurinClipView : NSClipView
@end
@implementation BurinClipView
- (BOOL)isFlipped { return YES; }
@end

// The field editor holds the value while the secure field is being edited.
static NSString *SecureValue(NSSecureTextField *field) {
    NSTextView *editor = (NSTextView *)field.currentEditor;
    return editor ? editor.string : field.stringValue;
}

@interface BurinComponentView : NSView <NSTextViewDelegate, NSTextFieldDelegate>
@property(nonatomic, copy) BurinEffect effect;
- (void)activateControl:(uint32_t)identity;
@end

@implementation BurinComponentView {
    BurinViewport *_scroll;
    BurinCommandSurface *_commands;
    NSTextField *_error;
    NSStackView *_root;
    NSMutableArray<BurinEditor *> *_fields;
    NSMutableSet<BurinEditor *> *_rejectedFields;
    NSMutableArray<NSSecureTextField *> *_secureFields;
    NSMutableSet<NSSecureTextField *> *_rejectedSecure;
    // Refused drafts of hidden editors by field ID, until they return, the
    // user corrects them or the page changes.
    NSMutableDictionary<NSNumber *, BurinDraft *> *_dormant;
    NSString *_pagePath;
    BOOL _showingEditError;
    // The message shown says the last projection could not be displayed.
    BOOL _showingDisplayError;
    BurinSnapshot *_snapshot;
    NSStackView *_page;
    CGFloat _viewportWidth;
    CGFloat _refusedWidth;
    BOOL _viewportPending, _keyLoopPending;
    NSHashTable *_composed;
    NSArray *_focusRecord;
    NSRange _focusSelection;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    self.wantsLayer = YES;
    _dormant = [NSMutableDictionary dictionary];
    _composed = [NSHashTable weakObjectsHashTable];
    _error = [NSTextField wrappingLabelWithString:@""];
    _error.textColor = NSColor.systemRedColor;
    _scroll = [[BurinViewport alloc] initWithFrame:CGRectZero];
    _scroll.contentView = [BurinClipView new];
    _scroll.hasVerticalScroller = YES;
    _scroll.autohidesScrollers = YES;
    _scroll.drawsBackground = NO;
    NSStackView *layout = [NSStackView new];
    layout.orientation = NSUserInterfaceLayoutOrientationVertical;
    layout.alignment = NSLayoutAttributeLeading;
    layout.spacing = 0;
    layout.distribution = NSStackViewDistributionFill;
    Add(layout, _error, 0);
    Add(layout, _scroll, 0);
    _error.hidden = YES;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:layout];
    NSLayoutGuide *safe = self.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [layout.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [layout.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [layout.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [layout.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
    ]];
    if (burin_ui_command_get(0, 0)) {
        _commands = [[BurinCommandSurface alloc] initWithFrame:CGRectZero];
        _commands.controls = _scroll;
        __weak BurinComponentView *owner = self;
        _commands.activate = ^(uint32_t identity) { [owner activateControl:identity]; };
        _commands.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_commands];
        [NSLayoutConstraint activateConstraints:@[
            [_commands.leadingAnchor constraintEqualToAnchor:layout.leadingAnchor],
            [_commands.trailingAnchor constraintEqualToAnchor:layout.trailingAnchor],
            [_commands.topAnchor constraintEqualToAnchor:layout.topAnchor],
            [_commands.bottomAnchor constraintEqualToAnchor:layout.bottomAnchor],
        ]];
    }
    [self adoptViewportWidth];
    [self render];
    return self;
}

- (CGFloat)usableWidth {
    NSEdgeInsets insets = self.safeAreaInsets;
    return NSWidth(self.bounds) - insets.left - insets.right;
}

// Visibility bounds use the logical usable width. Nonzero means a bound was
// crossed and the projection is stale; other resizes keep mounted controls.
- (BOOL)adoptViewportWidth {
    CGFloat width = [self usableWidth];
    _viewportPending = NO;
    // Leaving a refused width retires the refusal, so a later return offers it again.
    if (width != _refusedWidth) _refusedWidth = 0;
    BOOL offerWidth = width > 0 && width != _viewportWidth && width != _refusedWidth;
    // Returning to the mounted width cancels the resize, but the editor
    // can still finish composition without sending an edit notification.
    if (!offerWidth && !_composed.count) return NO;
    // Composition belongs to the mounted editor, so its control must stay
    // available until it commits. Install the new bounds after that.
    if ([self composing]) {
        _viewportPending = YES;
        for (BurinEditor *field in _fields) if (field.hasMarkedText) [_composed addObject:field];
        for (NSSecureTextField *field in _secureFields)
            if (((NSTextView *)field.currentEditor).hasMarkedText) [_composed addObject:field];
        [self awaitComposition];
        return NO;
    }
    // A composition can end on the characters it showed, which reports no
    // edit. Save them before the new bounds can hide their editor.
    for (BurinEditor *field in _fields) if ([_composed containsObject:field]) [self save:field];
    for (NSSecureTextField *field in _secureFields) if ([_composed containsObject:field]) [self saveSecure:field];
    [_composed removeAllObjects];
    if (!offerWidth) return NO;
    // Zero means unchanged or refused, so read back the width the model kept.
    BOOL changed = burin_ui_set_viewport_width((float)width) != 0;
    if (burin_ui_viewport_width() != (float)width) {
        // An overflowing projection keeps the previous bounds and controls.
        // This projection is not offered the same width again until the
        // view leaves it or an edit frees space.
        _refusedWidth = width;
        return NO;
    }
    _viewportWidth = width;
    _refusedWidth = 0;
    return changed;
}

// Composition can end without changing its characters, so no edit reports
// it. Look again until the deferred bounds can be installed.
- (void)awaitComposition {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:_cmd object:nil];
    if (!_viewportPending || !self.window) return;
    if (![self composing]) self.needsLayout = YES;
    else [self performSelector:_cmd withObject:nil afterDelay:0.1 inModes:@[NSRunLoopCommonModes]];
}

- (void)setFrameSize:(NSSize)size {
    CGFloat previous = NSWidth(self.frame);
    [super setFrameSize:size];
    if (NSWidth(self.frame) != previous) self.needsLayout = YES;
}

- (void)layout {
    NSPoint origin = _scroll.contentView.bounds.origin;
    BOOL changed = [self adoptViewportWidth];
    if (changed) [self reprojectKeepingHiddenFocus:YES];
    [super layout];
    if (!changed && !_keyLoopPending) return;
    // AppKit can reset the clip origin when it lays out the replacement document.
    [_scroll layoutSubtreeIfNeeded];
    if (!NSEqualPoints(origin, _scroll.contentView.bounds.origin)) {
        [_scroll.contentView scrollToPoint:origin];
        [_scroll reflectScrolledClipView:_scroll.contentView];
    }
    if (_keyLoopPending && self.window) {
        _keyLoopPending = NO;
        [self.window recalculateKeyViewLoop];
    }
}

- (void)viewDidMoveToWindow {
    [super viewDidMoveToWindow];
    if (self.window && _keyLoopPending) self.needsLayout = YES;
}

- (BOOL)composing {
    for (BurinEditor *field in _fields) if (field.hasMarkedText) return YES;
    for (NSSecureTextField *field in _secureFields)
        if (((NSTextView *)field.currentEditor).hasMarkedText) return YES;
    return NO;
}

// Resizing can temporarily hide an editor. Closing a disclosure should
// release it, while leaving a visible sibling's selection intact.
- (void)reprojectKeepingHiddenFocus:(BOOL)keepHidden {
    NSResponder *first = self.window.firstResponder;
    NSTextView *editor = [first isKindOfClass:NSTextView.class] ? (NSTextView *)first : nil;
    id focused = editor.isFieldEditor ? (id)editor.delegate : first;
    BOOL editing = [_fields containsObject:focused] || [_secureFields containsObject:focused];
    if (editing) {
        _focusRecord = [_snapshot control:(uint32_t)[focused tag]];
        _focusSelection = editor.selectedRange;
    } else if ([focused isKindOfClass:NSView.class] && focused != self && [focused isDescendantOf:self]) {
        _focusRecord = nil;
    }
    // Committed values stay in the model while their controls are hidden.
    // Each accepted edit was saved while its control was available; saving
    // now would target the new bounds. Capture the mounted owner with each draft.
    for (BurinEditor *field in _rejectedFields)
        _dormant[@(field.elementID)] = [_snapshot draft:field.string forField:(uint32_t)field.elementID];
    for (NSSecureTextField *field in _rejectedSecure)
        _dormant[@(field.tag)] = [_snapshot draft:SecureValue(field) forField:(uint32_t)field.tag];
    [self render];
    [self restoreDrafts];
    if (!keepHidden && !editing) return;
    uint32_t focusTarget = [_focusRecord[BurinIDIndex] unsignedIntValue];
    NSView *target = nil;
    for (BurinEditor *field in _fields)
        if (focusTarget && field.elementID == focusTarget) target = field;
    for (NSSecureTextField *field in _secureFields)
        if (focusTarget && field.tag == focusTarget) target = field;
    if (!target && !keepHidden) _focusRecord = nil;
    if (target && target == focused && first == self.window.firstResponder) {
        _focusRecord = nil;
        return;
    }
    if (!target || ![self.window makeFirstResponder:target]) return;
    NSTextView *restored = [target isKindOfClass:NSTextView.class] ? (NSTextView *)target :
        (NSTextView *)((NSSecureTextField *)target).currentEditor;
    NSUInteger length = restored.string.length;
    NSUInteger location = MIN(_focusSelection.location, length);
    restored.selectedRange = NSMakeRange(location, MIN(_focusSelection.length, length - location));
    _focusRecord = nil;
}

// A projection that shows an editor again, after a resize or a link on the
// same page, gives it back its refused draft.
- (void)restoreDrafts {
    BOOL returned = NO;
    for (BurinEditor *field in _fields) {
        NSString *draft = _dormant[@(field.elementID)].text;
        if (!draft) continue;
        if (![field.string isEqual:draft]) field.string = draft;
        [_rejectedFields addObject:field];
        returned = YES;
        [_dormant removeObjectForKey:@(field.elementID)];
    }
    for (NSSecureTextField *field in _secureFields) {
        NSString *draft = _dormant[@(field.tag)].text;
        if (!draft) continue;
        if (![field.stringValue isEqual:draft]) field.stringValue = draft;
        [_rejectedSecure addObject:field];
        returned = YES;
        [_dormant removeObjectForKey:@(field.tag)];
    }
    // A returning draft replaces any message about it being hidden.
    if (returned) [self showRefusal:NO];
    else [self updateRefusal];
}

- (BOOL)handleCommandKey:(NSEvent *)event {
    if (_commands && event.type == NSEventTypeKeyDown && !event.isARepeat) {
        NSResponder *responder = self.window.firstResponder;
        NSTextView *editor = [responder isKindOfClass:NSTextView.class] ? (NSTextView *)responder : nil;
        if (!editor.hasMarkedText) {
            NSEventModifierFlags flags = event.modifierFlags;
            uint32_t modifiers = ((flags & NSEventModifierFlagShift) ? 256 : 0) |
                ((flags & NSEventModifierFlagControl) ? 512 : 0) | ((flags & NSEventModifierFlagOption) ? 1024 : 0) |
                ((flags & NSEventModifierFlagCommand) ? 2048 : 0);
            uint32_t code = event.keyCode == 126 ? 38 : event.keyCode == 125 ? 40 :
                event.keyCode == 53 ? 27 : (event.keyCode == 36 || event.keyCode == 76) ? 13 : 0;
            // AppKit charactersIgnoringModifiers still applies Shift. Ask the
            // current keyboard layout for the base key, retaining modifier flags.
            if ([_commands handleKey:code text:[event charactersByApplyingModifiers:0]
                           modifiers:modifiers editing:editor.isEditable]) return YES;
        }
    }
    return NO;
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    return [self handleCommandKey:event] || [super performKeyEquivalent:event];
}

- (void)keyDown:(NSEvent *)event {
    // A container can intercept the responder chain before NSWindow gets
    // a chance to try key equivalents. Consume handled commands here.
    if (![self handleCommandKey:event]) [super keyDown:event];
}

- (void)feedback:(NSString *)message {
    _showingEditError = NO;
    _showingDisplayError = NO;
    _error.stringValue = message ?: @"";
    _error.hidden = !message.length;
    if (message.length) NSAccessibilityPostNotificationWithUserInfo(self, NSAccessibilityAnnouncementRequestedNotification,
        @{NSAccessibilityAnnouncementKey: message, NSAccessibilityPriorityKey: @(NSAccessibilityPriorityHigh)});
}

// A refusal that returns with its editor is shown again, not announced.
- (void)showRefusal:(BOOL)announce {
    NSString *message = @"Could not save this edit.";
    if (announce) {
        [self feedback:message];
    } else {
        _error.stringValue = message;
        _error.hidden = NO;
    }
    _showingEditError = YES;
    _showingDisplayError = NO;
}

- (void)updateRefusal {
    if (_rejectedFields.count || _rejectedSecure.count) {
        if (!_showingEditError) [self showRefusal:NO];
    } else if (_showingEditError) {
        [self feedback:nil];
    }
}

// A hidden refused draft blocks only a submit whose form serializes that
// editor, which would send its accepted value. Other actions stay available.
- (BOOL)submitUsesHiddenRefusal:(uint32_t)identity {
    for (NSNumber *field in _dormant)
        if ([_snapshot keepsEditor:_dormant[field].record] &&
            burin_ui_submits_editor(identity, field.unsignedIntValue)) return YES;
    return NO;
}

- (BOOL)save:(BurinEditor *)field {
    if (![_fields containsObject:field] || ![field isDescendantOf:_root]) return NO;
    if (field.hasMarkedText || ![_snapshot isCurrent:field.elementID]) return NO;
    NSData *bytes = [field.string dataUsingEncoding:NSUTF8StringEncoding];
    BOOL saved = bytes.length <= UINT32_MAX && burin_ui_edit(field.elementID, bytes.bytes, (uint32_t)bytes.length);
    if (!saved) {
        [_rejectedFields addObject:field];
        [self showRefusal:YES];
    } else {
        [self committed:bytes.length replacing:[_snapshot commit:field.string forField:field.elementID]];
        [_rejectedFields removeObject:field];
        [self updateRefusal];
    }
    return saved;
}

// A commit can free projection space. Leave the controls mounted until layout.
- (void)retryRefusedWidth {
    if (_refusedWidth) {
        _refusedWidth = 0;
        self.needsLayout = YES;
    }
}

- (void)committed:(NSUInteger)length replacing:(NSString *)previous {
    if (_refusedWidth && length < [previous lengthOfBytesUsingEncoding:NSUTF8StringEncoding])
        [self retryRefusedWidth];
}

- (void)textDidChange:(NSNotification *)note {
    BurinEditor *field = note.object;
    [self save:field];
    if (_viewportPending) self.needsLayout = YES;
}

- (BOOL)saveSecure:(NSSecureTextField *)field {
    if (![_secureFields containsObject:field] || ![field isDescendantOf:_root]) return NO;
    if (((NSTextView *)field.currentEditor).hasMarkedText || ![_snapshot isCurrent:(uint32_t)field.tag]) return NO;
    NSString *value = SecureValue(field);
    NSData *bytes = [value dataUsingEncoding:NSUTF8StringEncoding];
    if (!bytes || bytes.length > UINT32_MAX ||
        !burin_ui_edit((uint32_t)field.tag, bytes.bytes, (uint32_t)bytes.length)) {
        [_rejectedSecure addObject:field];
        [self showRefusal:YES];
        return NO;
    }
    [self committed:bytes.length replacing:[_snapshot commit:value forField:(uint32_t)field.tag]];
    [_rejectedSecure removeObject:field];
    [self updateRefusal];
    return YES;
}

- (void)controlTextDidChange:(NSNotification *)note {
    if ([note.object isKindOfClass:NSSecureTextField.class]) [self saveSecure:note.object];
    if (_viewportPending) self.needsLayout = YES;
}

- (void)pick:(NSPopUpButton *)sender {
    if (!_root || ![sender isDescendantOf:_root]) return;
    if (![_snapshot isCurrent:(uint32_t)sender.tag]) return;
    BurinChoiceSnapshot *choice = [_snapshot choice:(uint32_t)sender.tag];
    uint32_t previous = choice.selected;
    if (![choice selectIndex:sender.indexOfSelectedItem]) {
        [sender selectItemAtIndex:choice.selected == UINT32_MAX ? -1 : (NSInteger)choice.selected];
        [self showRefusal:YES];
    } else {
        if (previous != choice.selected) [self retryRefusedWidth];
        [self updateRefusal];
    }
}

- (void)activate:(NSButton *)sender {
    if (!_root || ![sender isDescendantOf:_root]) return;
    // AppKit toggles first. A refused activation leaves this control mounted.
    BurinChoiceSnapshot *choice = [_snapshot choice:(uint32_t)sender.tag];
    if (choice.kind == BURIN_CHECKBOX)
        sender.state = choice.checked ? NSControlStateValueOn : NSControlStateValueOff;
    [self activateControl:(uint32_t)sender.tag];
}

- (void)activateControl:(uint32_t)identity {
    if ([_snapshot control:identity] && ![_snapshot isCurrent:identity]) return;
    // Opening the palette submits nothing, so like the palette key it leaves
    // refused drafts and their error in place. Composition still blocks it.
    if (_commands && burin_ui_is_palette_button(identity)) {
        if ([self composing]) {
            [self feedback:@"Finish composing text first."];
            return;
        }
        if (!_showingEditError) [self feedback:nil];
        int result = burin_ui_activate(identity);
        if (result == 4) [_commands openedFrom:identity];
        else if (result < 0) [self feedback:@"Invalid action."];
        return;
    }
    for (NSSecureTextField *field in _secureFields) {
        if (![self saveSecure:field]) {
            if (((NSTextView *)field.currentEditor).hasMarkedText)
                [self feedback:@"Finish editing the secure field before continuing."];
            return;
        }
    }
    for (BurinEditor *field in _fields) {
        if (![self save:field]) {
            if (field.hasMarkedText) [self feedback:@"Finish composing text first."];
            return;
        }
    }
    if ([self submitUsesHiddenRefusal:identity]) {
        [self feedback:@"A hidden field has an edit that could not be saved. Widen the view to correct it."];
        _showingEditError = YES;
        return;
    }
    [self feedback:nil];
    // A link's page is measured at the width the view has now, which this
    // page may have refused, and installed together with that width.
    CGFloat width = [self usableWidth];
    int result = burin_ui_activate_at_width(identity, (float)width);
    if (result == 1) {
        if (width > 0 && burin_ui_viewport_width() == (float)width) {
            _viewportWidth = width;
            _refusedWidth = 0;
        }
        if ([_snapshot choice:identity] || [_snapshot disclosureState:identity]) {
            BurinSnapshot *mounted = _snapshot;
            NSResponder *first = self.window.firstResponder;
            BOOL keyboard = [first isKindOfClass:NSButton.class] && [(NSButton *)first tag] == identity &&
                [(NSButton *)first isDescendantOf:_root];
            [self reprojectKeepingHiddenFocus:NO];
            if (keyboard && (mounted.pagePath == _snapshot.pagePath || [mounted.pagePath isEqual:_snapshot.pagePath]) &&
                [[mounted control:identity][BurinOwnerIndex] isEqual:[_snapshot control:identity][BurinOwnerIndex]] &&
                ([mounted choice:identity] ? [_snapshot choice:identity].kind == BURIN_CHECKBOX :
                    [_snapshot disclosureState:identity] != nil)) {
                NSButton *button = (NSButton *)[_root viewWithTag:identity];
                if ([button isKindOfClass:NSButton.class] && button.enabled) [self.window makeFirstResponder:button];
            }
        } else {
            [self render];
            [self restoreDrafts];
        }
    } else if (result == 4) [_commands openedFrom:identity];
    else if ((result == 2 || result == 3) && self.effect)
        self.effect(result, String(burin_ui_path()), result == 3 ? String(burin_ui_body()) : @"");
    else if (result < 0)
        [self feedback:result == -2 ? @"Complete all required fields." :
                       result == -3 ? @"The content is too large." : @"Invalid action."];
}

- (void)render {
    [self renderProjection];
    [_commands refresh];
}

- (void)build:(NSRange)range items:(const BurinElement *)items snapshot:(BurinSnapshot *)next
      parents:(NSMutableArray *)parents index:(NSUInteger)pageIndex offsets:(NSDictionary *)offsets {
    const BurinLayout *layouts = burin_ui_layouts();
    CGFloat limit = burin_ui_max_width();
    for (uint32_t i = (uint32_t)range.location; i < NSMaxRange(range); ++i) {
        BurinElement e = items[i];
        BurinLayout layout = layouts[i];
        id container = parents.lastObject;
        BurinFlow *group = [container isKindOfClass:BurinFlow.class] ? container : nil;
        BurinStack *parent = group ? nil : container;
        if (BurinUsesFlow(e, layout, limit, group.row)) {
            BurinFlow *flow = [[BurinFlow alloc] initWithElement:e layout:layout viewport:_scroll
                                                                index:i offsets:offsets];
            BurinApplyStyle(flow, e);
            if (group) [group addSlot:flow track:layout element:e];
            else Add(parent, flow, parent == _root ? limit : 0);
            [parents addObject:flow];
            continue;
        }
        if (group && e.role != BURIN_END) {
            parent = Stack((BurinElement){ .role = BURIN_COLUMN });
            [group addSlot:parent track:layout element:e];
        }
        // Only the app's own children are capped, never nested groups.
        CGFloat cap = parent == _root ? limit : 0;
        BurinChoiceSnapshot *choice = e.role == BURIN_SUBMIT ? [next choice:e.id] : nil;
        NSString *text = choice.label ?: String(e.text);
        switch (e.role) {
            case BURIN_END:
                [parents removeLastObject];
                break;
            case BURIN_APP: case BURIN_NAV: case BURIN_PAGE: case BURIN_PANEL:
            case BURIN_COLUMN: case BURIN_ROW: case BURIN_CARD: case BURIN_FORM: {
                NSStackView *stack = Stack(e);
                if (e.role == BURIN_APP) {
                    _root = stack;
                    if (limit) stack.alignment = NSLayoutAttributeCenterX;
                    self.layer.backgroundColor = Color(e.background).CGColor;
                    stack.layer.backgroundColor = NULL;
                } else if (pageIndex != NSNotFound && e.role == BURIN_PAGE && parent == _root) {
                    Insert(parent, stack, pageIndex, cap);
                } else Add(parent, stack, cap);
                if (e.role == BURIN_PAGE && parent == _root) _page = stack;
                [parents addObject:stack];
                break;
            }
            case BURIN_TEXTAREA: {
                Add(parent, Label(&items[i], text), cap);
                if (burin_ui_password(e.id)) {
                    NSSecureTextField *secure = [NSSecureTextField new];
                    secure.tag = e.id;
                    secure.stringValue = String(e.value);
                    secure.font = Font(&items[i]);
                    secure.textColor = Color(e.foreground);
                    secure.alignment = Alignment(e);
                    [secure setAccessibilityLabel:text];
                    secure.delegate = self;
                    BurinApplyStyle(secure, e);
                    [_secureFields addObject:secure];
                    Add(parent, secure, cap);
                    break;
                }
                NSScrollView *box = [NSScrollView new];
                box.hasVerticalScroller = YES;
                box.autohidesScrollers = YES;
                box.drawsBackground = NO;
                BurinEditor *field = [[BurinEditor alloc] initWithFrame:box.contentView.bounds];
                field.elementID = e.id;
                [field setAccessibilityLabel:text];
                field.richText = NO;
                field.drawsBackground = NO;
                field.verticallyResizable = YES;
                field.horizontallyResizable = NO;
                field.autoresizingMask = NSViewWidthSizable;
                field.textContainer.widthTracksTextView = YES;
                field.textContainer.lineFragmentPadding = 0;
                field.textContainerInset = NSMakeSize(e.padding, e.padding);
                field.string = String(e.value);
                field.font = Font(&items[i]);
                field.textColor = Color(e.foreground);
                field.insertionPointColor = field.textColor;
                field.alignment = Alignment(e);
                field.delegate = self;
                box.documentView = field;
                BurinApplyStyle(box, e);
                CGFloat line = [field.layoutManager defaultLineHeightForFont:field.font];
                [box.heightAnchor constraintEqualToConstant:MAX(e.min_height, line + 2*e.padding)].active = YES;
                [_fields addObject:field];
                Add(parent, box, cap);
                break;
            }
            case BURIN_LINK: case BURIN_SUBMIT: {
                if (choice) {
                    NSStackView *box = Stack(e);
                    NSButton *control;
                    if (choice.kind == BURIN_CHECKBOX) {
                        control = [NSButton checkboxWithTitle:text target:self action:@selector(activate:)];
                        control.state = choice.checked ? NSControlStateValueOn : NSControlStateValueOff;
                    } else {
                        Add(box, Label(&items[i], text), 0);
                        NSPopUpButton *picker = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
                        picker.autoenablesItems = NO;
                        // Adding by title can remove an earlier item with the same label.
                        for (NSString *title in choice.options)
                            [picker.menu addItemWithTitle:title action:NULL keyEquivalent:@""];
                        [picker selectItemAtIndex:choice.selected == UINT32_MAX ? -1 : (NSInteger)choice.selected];
                        picker.enabled = choice.options.count > 0;
                        picker.target = self;
                        picker.action = @selector(pick:);
                        control = picker;
                    }
                    control.tag = e.id;
                    control.font = Font(&items[i]);
                    [control setAccessibilityLabel:text];
                    Add(box, control, 0);
                    Add(parent, box, cap);
                    break;
                }
                NSButton *button = [NSButton buttonWithTitle:text target:self action:@selector(activate:)];
                button.bordered = NO;
                button.font = Font(&items[i]);
                SetTitle(button, e, text);
                button.tag = e.id;
                [button setAccessibilityLabel:text];
                if (e.role == BURIN_LINK) [button setAccessibilityRole:NSAccessibilityLinkRole];
                else {
                    NSNumber *state = [next disclosureState:e.id];
                    if (state) {
                        [button setAccessibilityRole:NSAccessibilityDisclosureTriangleRole];
                        [button setAccessibilityValue:state];
                        [button setAccessibilityExpanded:state.boolValue];
                    } else {
                        [button setAccessibilityRole:NSAccessibilityButtonRole];
                    }
                }
                BurinApplyStyle(button, e);
                // A long title may wrap. It must not enlarge a capped window.
                if (limit) [button setContentCompressionResistancePriority:NSLayoutPriorityDragThatCannotResizeWindow - 1
                                                            forOrientation:NSLayoutConstraintOrientationHorizontal];
                NSSize size = button.intrinsicContentSize;
                NSLayoutConstraint *height = [button.heightAnchor constraintGreaterThanOrEqualToConstant:
                    size.height + 2 * e.padding];
                height.identifier = @"BurinTitleHeight";
                height.active = YES;
                if (parent.orientation == NSUserInterfaceLayoutOrientationHorizontal) {
                    NSLayoutConstraint *width = [button.widthAnchor constraintGreaterThanOrEqualToConstant:
                        TitleWidth(button, e, text)];
                    width.identifier = @"BurinTitleWidth";
                    width.priority = NSLayoutPriorityDefaultHigh;
                    width.active = YES;
                }
                Add(parent, button, cap);
                break;
            }
            default: {
                NSStackView *box = Stack(e);
                Add(box, Label(&items[i], text), 0);
                Add(parent, box, cap);
                break;
            }
        }
    }
}

- (BOOL)reusePage:(BurinSnapshot *)next items:(const BurinElement *)items {
    if (_commands || burin_ui_command_get(0, 0) || _refusedWidth || _viewportPending ||
        _composed.count || _rejectedFields.count || _dormant.count || _scroll.sizingPass ||
        _secureFields.count || [self composing] || _page.superview != _root) return NO;
    NSResponder *first = self.window.firstResponder;
    NSView *focus = [first isKindOfClass:NSView.class] ? (NSView *)first : nil;
    BOOL reused = BurinReuseStack(_snapshot, next, items, _page, self, _fields, focus,
                                  ^(NSRange range, BurinStack *parent) {
        [self build:range items:items snapshot:next parents:[NSMutableArray arrayWithObject:parent]
              index:NSNotFound offsets:nil];
    });
    if (!reused) return NO;
    _snapshot = next;
    _keyLoopPending = YES;
    self.needsLayout = YES;
    return YES;
}

- (void)renderProjection {
    uint32_t count = 0;
    const BurinElement *items = burin_ui_elements(&count);
    if (!items || !count) {
        [self feedback:@"Unable to display content."];
        _showingDisplayError = YES;
        return;
    }
    if (_showingDisplayError) [self feedback:nil];
    BurinSnapshot *next = [[BurinSnapshot alloc] initWithItems:items count:count];
    [next pruneDrafts:_dormant];
    if (_focusRecord && ![next keepsEditor:_focusRecord]) _focusRecord = nil;
    BOOL sameShell = [_snapshot matchesShell:next];
    if (sameShell && [_snapshot matchesPage:next]) return;
    NSUInteger pageIndex = NSNotFound;
    if (sameShell && _root && _page && _snapshot.pageRange.length && next.pageRange.length)
        pageIndex = [_root.arrangedSubviews indexOfObjectIdenticalTo:_page];
    BOOL pageOnly = pageIndex != NSNotFound;
    if (pageOnly && [_snapshot.pagePath isEqual:next.pagePath] && [self reusePage:next items:items]) return;
    // Structural indices and explicit scroll IDs are scoped to the current page.
    NSDictionary *offsets = [_snapshot.pagePath isEqualToString:next.pagePath]
        ? [BurinFlow offsetsIn:_scroll] : nil;
    _snapshot = next;
    // Refused drafts belong to the page that showed them.
    NSString *path = nil;
    for (uint32_t i = 0; i < count && !path; ++i)
        if (items[i].role == BURIN_PAGE) path = String(items[i].value);
    if (path != _pagePath && ![path isEqual:_pagePath]) {
        [_dormant removeAllObjects];
        _focusRecord = nil;
    }
    _pagePath = path;
    // Another projection can fit a width the previous one overflowed.
    [self retryRefusedWidth];
    NSMutableArray *parents = [NSMutableArray array];
    // Clear outgoing delegates before detaching controls can end editing.
    for (NSSecureTextField *field in [_secureFields copy]) {
        if (pageOnly && ![field isDescendantOf:_page]) continue;
        field.delegate = nil;
        [_secureFields removeObject:field];
        [_rejectedSecure removeObject:field];
    }
    for (BurinEditor *field in [_fields copy]) {
        if (pageOnly && ![field isDescendantOf:_page]) continue;
        field.delegate = nil;
        [_fields removeObject:field];
        [_rejectedFields removeObject:field];
    }
    // Weak entries can outlive a resize until the next autorelease pool drains.
    for (NSView *group in _scroll.groups.allObjects) {
        if (!pageOnly || [group isDescendantOf:_page]) [_scroll.groups removeObject:group];
    }
    if (pageOnly) {
        [_root removeArrangedSubview:_page];
        [_page removeFromSuperview];
        [parents addObject:_root];
    } else {
        _root = nil;
        _scroll.documentView = nil;
        _fields = [NSMutableArray array];
        _secureFields = [NSMutableArray array];
        _rejectedSecure = [NSMutableSet set];
        _rejectedFields = [NSMutableSet set];
    }
    _page = nil;
    uint32_t start = pageOnly ? (uint32_t)next.pageRange.location : 0;
    uint32_t end = pageOnly ? (uint32_t)NSMaxRange(next.pageRange) : count;
    [self build:NSMakeRange(start, end - start) items:items snapshot:next parents:parents
          index:pageIndex offsets:offsets];
    if (pageOnly) return;
    _root.translatesAutoresizingMaskIntoConstraints = NO;
    _scroll.documentView = _root;
    NSClipView *clip = _scroll.contentView;
    [NSLayoutConstraint activateConstraints:@[
        [_root.topAnchor constraintEqualToAnchor:clip.topAnchor],
        [_root.leadingAnchor constraintEqualToAnchor:clip.leadingAnchor],
        [_root.widthAnchor constraintEqualToAnchor:clip.widthAnchor],
    ]];
    [clip scrollToPoint:NSZeroPoint];
}
@end

NSView *BurinCreateComponentView(BurinEffect effect) {
    BurinComponentView *view = [BurinComponentView new];
    view.effect = effect;
    return view;
}
