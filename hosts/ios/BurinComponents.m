// xcrun --sdk iphonesimulator clang -fobjc-arc -mios-simulator-version-min=15.0 -Iinclude -c hosts/ios/BurinComponents.m
// Link UIKit and the Zig ABI. Install BurinCreateComponentView(effect) on the main thread.
#import <UIKit/UIKit.h>
#import "../apple_component_snapshot.h"
#import "../apple_component_commands.h"

typedef void (^BurinEffect)(int, NSString *, NSString *);

static UIColor *Color(uint32_t rgba) {
    return [UIColor colorWithRed:(rgba >> 24) / 255.0 green:((rgba >> 16) & 255) / 255.0
                           blue:((rgba >> 8) & 255) / 255.0 alpha:(rgba & 255) / 255.0];
}

static UIFont *Font(const BurinElement *element) {
    BurinElement e = *element;
    const UIFontWeight weights[] = { UIFontWeightRegular, UIFontWeightUltraLight, UIFontWeightThin,
        UIFontWeightLight, UIFontWeightRegular, UIFontWeightMedium, UIFontWeightSemibold,
        UIFontWeightBold, UIFontWeightHeavy, UIFontWeightBlack };
    CGFloat size = e.font_size ?: UIFont.systemFontSize;
    UIFontWeight weight = weights[MIN(9, (e.weight + 50) / 100)];
    NSString *family = String(burin_ui_font_family(element));
    if (family.length) {
        UIFontDescriptor *descriptor = [UIFontDescriptor fontDescriptorWithFontAttributes:@{
            UIFontDescriptorFamilyAttribute: family, UIFontDescriptorTraitsAttribute: @{UIFontWeightTrait: @(weight)}
        }];
        UIFont *font = [UIFont fontWithDescriptor:descriptor size:size];
        if (font && [font.familyName caseInsensitiveCompare:family] == NSOrderedSame) return font;
    }
    return [UIFont systemFontOfSize:size weight:weight];
}

static NSTextAlignment Alignment(BurinElement e) {
    return e.align == 1 ? NSTextAlignmentCenter : e.align == 2 ? NSTextAlignmentRight : NSTextAlignmentLeft;
}

static UIButtonConfiguration *ButtonConfiguration(const BurinElement *element, NSString *text) {
    BurinElement e = *element;
    UIButtonConfiguration *config = UIButtonConfiguration.plainButtonConfiguration;
    config.cornerStyle = UIButtonConfigurationCornerStyleFixed;
    config.background.cornerRadius = e.radius;
    config.baseForegroundColor = Color(e.foreground);
    config.attributedTitle = [[NSAttributedString alloc] initWithString:text
        attributes:@{NSFontAttributeName: Font(element)}];
    CGFloat p = e.padding;
    config.contentInsets = NSDirectionalEdgeInsetsMake(p, p, p, p);
    return config;
}

static void BurinRefreshTitle(BurinStackChild *child, const BurinElement *element) {
    UIButton *button = (UIButton *)child.views.firstObject;
    NSString *text = String(element->text);
    button.configuration = ButtonConfiguration(element, text);
    button.accessibilityLabel = text;
    button.backgroundColor = Color(element->background);
}

static void BurinApplyStyle(UIView *view, BurinElement e) {
    view.backgroundColor = Color(e.background);
    view.layer.borderColor = Color(e.border).CGColor;
    view.layer.borderWidth = e.border_width;
    view.layer.cornerRadius = e.radius;
    view.layer.masksToBounds = e.radius > 0;
    if (e.min_height) [view.heightAnchor constraintGreaterThanOrEqualToConstant:e.min_height].active = YES;
}

static UIStackView *Stack(BurinElement e) {
    UIStackView *stack = [UIStackView new];
    stack.spacing = e.gap;
    stack.axis = (e.role == BURIN_ROW || e.role == BURIN_NAV) ? UILayoutConstraintAxisHorizontal : UILayoutConstraintAxisVertical;
    if (e.role == BURIN_ROW || e.role == BURIN_NAV)
        stack.alignment = e.align == 1 ? UIStackViewAlignmentCenter :
            e.align == 2 ? UIStackViewAlignmentBottom : UIStackViewAlignmentTop;
    CGFloat p = e.padding;
    stack.insetsLayoutMarginsFromSafeArea = NO;
    stack.layoutMarginsRelativeArrangement = YES;
    stack.layoutMargins = UIEdgeInsetsMake(p, p, p, p);
    BurinApplyStyle(stack, e);
    return stack;
}

// Below the app's maximum width, the root centres a child inside its padding.
static void Cap(UIStackView *root, UIView *view, uint16_t limit) {
    NSLayoutConstraint *fill = [view.widthAnchor constraintEqualToAnchor:root.layoutMarginsGuide.widthAnchor];
    fill.priority = UILayoutPriorityRequired - 1;
    [NSLayoutConstraint activateConstraints:@[fill, [view.widthAnchor constraintLessThanOrEqualToConstant:limit]]];
}

static UILabel *Label(const BurinElement *element, NSString *text) {
    BurinElement e = *element;
    UILabel *label = [UILabel new];
    label.text = text;
    label.numberOfLines = 0;
    label.font = Font(element);
    label.textColor = Color(e.foreground);
    label.textAlignment = Alignment(e);
    if (e.role == BURIN_HEADING || e.role == BURIN_TITLE)
        label.accessibilityTraits |= UIAccessibilityTraitHeader;
    return label;
}

@interface BurinComponentView : UIView <UITextViewDelegate, UIPickerViewDataSource, UIPickerViewDelegate>
@property(nonatomic, copy) BurinEffect effect;
- (void)activateControl:(uint32_t)identity;
@end

@implementation BurinComponentView {
    BurinViewport *_scroll;
    BurinCommandSurface *_commands;
    UILabel *_error;
    UIStackView *_root;
    NSMutableArray<UITextView *> *_fields;
    NSMutableSet<UITextView *> *_rejectedFields;
    // Refused drafts of hidden editors by field ID, until they return, the
    // user corrects them or the page changes.
    NSMutableDictionary<NSNumber *, BurinDraft *> *_dormant;
    NSString *_pagePath;
    BOOL _showingEditError;
    // The message shown says the last projection could not be displayed.
    BOOL _showingDisplayError;
    BurinSnapshot *_snapshot;
    UIStackView *_page;
    CGFloat _viewportWidth;
    CGFloat _refusedWidth;
    BOOL _viewportPending;
    NSHashTable *_composed;
    NSArray *_focusRecord;
    NSRange _focusSelection;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _dormant = [NSMutableDictionary dictionary];
    _composed = [NSHashTable weakObjectsHashTable];
    _error = [UILabel new];
    _error.numberOfLines = 0;
    _error.hidden = YES;
    _error.textColor = UIColor.systemRedColor;
    _scroll = [[BurinViewport alloc] initWithFrame:CGRectZero];
    _scroll.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    UIStackView *layout = [[UIStackView alloc] initWithArrangedSubviews:@[_error, _scroll]];
    layout.spacing = 0;
    layout.axis = UILayoutConstraintAxisVertical;
    layout.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:layout];
    UILayoutGuide *safe = self.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [layout.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [layout.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [layout.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [layout.bottomAnchor constraintEqualToAnchor:self.keyboardLayoutGuide.topAnchor],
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
    UIEdgeInsets insets = self.safeAreaInsets;
    return CGRectGetWidth(self.bounds) - insets.left - insets.right;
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
        for (UITextView *field in _fields) if (field.markedTextRange) [_composed addObject:field];
        [self awaitComposition];
        return NO;
    }
    // A composition can end on the characters it showed, which reports no
    // edit. Save them before the new bounds can hide their editor.
    for (UITextView *field in _fields) if ([_composed containsObject:field]) [self save:field];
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

- (BOOL)composing {
    for (UITextView *field in _fields) if (field.markedTextRange) return YES;
    return NO;
}

// Composition can end without changing its characters, so no edit reports
// it. Look again until the deferred bounds can be installed.
- (void)awaitComposition {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:_cmd object:nil];
    if (!_viewportPending || !self.window) return;
    if (![self composing]) [self setNeedsLayout];
    else [self performSelector:_cmd withObject:nil afterDelay:0.1 inModes:@[NSRunLoopCommonModes]];
}

- (void)layoutSubviews {
    if ([self adoptViewportWidth]) [self reprojectKeepingHiddenFocus:YES];
    [super layoutSubviews];
}

- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    [self setNeedsLayout];
}

// Resizing can temporarily hide an editor. Closing a disclosure should
// release it, while leaving a visible sibling's selection intact.
- (void)reprojectKeepingHiddenFocus:(BOOL)keepHidden {
    UIView *focused = CommandResponder(self);
    BOOL editing = [_fields containsObject:(UITextView *)focused];
    if (editing) {
        _focusRecord = [_snapshot control:(uint32_t)focused.tag];
        _focusSelection = ((UITextView *)focused).selectedRange;
    } else if (focused && focused != self) {
        _focusRecord = nil;
    }
    // Committed values stay in the model while their controls are hidden.
    // Each accepted edit was saved while its control was available; saving
    // now would target the new bounds. Capture the mounted owner with each draft.
    for (UITextView *field in _rejectedFields)
        _dormant[@(field.tag)] = [_snapshot draft:field.text forField:(uint32_t)field.tag];
    CGPoint offset = _scroll.contentOffset;
    [self render];
    if (!CGPointEqualToPoint(offset, _scroll.contentOffset)) _scroll.contentOffset = offset;
    [self restoreDrafts];
    if (!keepHidden && !editing) return;
    uint32_t focusTarget = [_focusRecord[BurinIDIndex] unsignedIntValue];
    UITextView *target = nil;
    for (UITextView *field in _fields)
        if (focusTarget && (uint32_t)field.tag == focusTarget) target = field;
    if (!target) {
        if (!keepHidden) _focusRecord = nil;
        if (_commands && self.window && !CommandResponder(self)) [self becomeFirstResponder];
        return;
    }
    if (target.isFirstResponder) {
        _focusRecord = nil;
        return;
    }
    if (![target becomeFirstResponder]) return;
    NSUInteger length = target.text.length;
    NSUInteger location = MIN(_focusSelection.location, length);
    target.selectedRange = NSMakeRange(location, MIN(_focusSelection.length, length - location));
    _focusRecord = nil;
}

// A projection that shows an editor again, after a resize or a link on the
// same page, gives it back its refused draft.
- (void)restoreDrafts {
    BOOL returned = NO;
    for (UITextView *field in _fields) {
        NSString *draft = _dormant[@(field.tag)].text;
        if (!draft) continue;
        if (![field.text isEqual:draft]) field.text = draft;
        [_rejectedFields addObject:field];
        returned = YES;
        [_dormant removeObjectForKey:@(field.tag)];
    }
    // A returning draft replaces any message about it being hidden.
    if (returned || (_rejectedFields.count && !_showingEditError)) [self showRefusal:NO];
    else if (_showingEditError && !_rejectedFields.count && !_dormant.count) [self feedback:nil];
}

- (BOOL)canBecomeFirstResponder { return _commands != nil; }

- (void)didMoveToWindow {
    [super didMoveToWindow];
    if (_commands && self.window && !CommandResponder(self.window)) [self becomeFirstResponder];
}

- (NSArray<UIKeyCommand *> *)keyCommands {
    if (!_commands || !burin_ui_command_get(1, 0)) return [super keyCommands];
    UIView *field = CommandResponder(self);
    if ([field conformsToProtocol:@protocol(UITextInput)] && [(id<UITextInput>)field markedTextRange])
        return [super keyCommands];
    NSMutableArray *commands = [NSMutableArray array];
    for (NSString *input in @[UIKeyInputUpArrow, UIKeyInputDownArrow, UIKeyInputEscape]) {
        UIKeyCommand *key = [UIKeyCommand keyCommandWithInput:input modifierFlags:0 action:@selector(overlayKey:)];
        key.wantsPriorityOverSystemBehavior = YES;
        [commands addObject:key];
    }
    return commands;
}

- (void)overlayKey:(UIKeyCommand *)key {
    uint32_t code = [key.input isEqual:UIKeyInputUpArrow] ? 38 :
        [key.input isEqual:UIKeyInputDownArrow] ? 40 : 27;
    [_commands send:5 argument:code];
}

- (void)pressesBegan:(NSSet<UIPress *> *)presses withEvent:(UIPressesEvent *)event {
    if (_commands && presses.count == 1) {
        UIPress *press = presses.anyObject;
        UIKey *key = press.key;
        UIView *editor = CommandResponder(self);
        BOOL editing = [editor conformsToProtocol:@protocol(UITextInput)];
        BOOL marked = editing && [(id<UITextInput>)editor markedTextRange] != nil;
        if (key && press.phase == UIPressPhaseBegan && !marked) {
            UIKeyModifierFlags flags = key.modifierFlags;
            uint32_t modifiers = ((flags & UIKeyModifierShift) ? 256 : 0) |
                ((flags & UIKeyModifierControl) ? 512 : 0) | ((flags & UIKeyModifierAlternate) ? 1024 : 0) |
                ((flags & UIKeyModifierCommand) ? 2048 : 0);
            uint32_t code = key.keyCode == UIKeyboardHIDUsageKeyboardUpArrow ? 38 :
                key.keyCode == UIKeyboardHIDUsageKeyboardDownArrow ? 40 :
                key.keyCode == UIKeyboardHIDUsageKeyboardEscape ? 27 :
                key.keyCode == UIKeyboardHIDUsageKeyboardReturnOrEnter ? 13 : 0;
            // UIKey's platform mapping excludes Shift as well as other modifiers.
            if ([_commands handleKey:code text:key.charactersIgnoringModifiers
                           modifiers:modifiers editing:editing]) return;
        }
    }
    [super pressesBegan:presses withEvent:event];
}

- (void)feedback:(NSString *)message {
    _showingEditError = NO;
    _showingDisplayError = NO;
    _error.text = message;
    _error.hidden = !message.length;
    if (message.length) UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, message);
}

// A refusal that returns with its editor is shown again, not announced.
- (void)showRefusal:(BOOL)announce {
    NSString *message = @"Could not save this edit.";
    if (announce) {
        [self feedback:message];
    } else {
        _error.text = message;
        _error.hidden = NO;
    }
    _showingEditError = YES;
    _showingDisplayError = NO;
}

// A hidden refused draft blocks only a submit whose form serializes that
// editor, which would send its accepted value. Other actions stay available.
- (BOOL)submitUsesHiddenRefusal:(uint32_t)identity {
    for (NSNumber *field in _dormant)
        if ([_snapshot keepsEditor:_dormant[field].record] &&
            burin_ui_submits_editor(identity, field.unsignedIntValue)) return YES;
    return NO;
}

- (BOOL)save:(UITextView *)field {
    if (![_fields containsObject:field] || ![field isDescendantOfView:_root]) return NO;
    if (field.markedTextRange || ![_snapshot isCurrent:(uint32_t)field.tag]) return NO;
    NSData *bytes = [field.text dataUsingEncoding:NSUTF8StringEncoding];
    BOOL saved = bytes.length <= UINT32_MAX && burin_ui_edit((uint32_t)field.tag, bytes.bytes, (uint32_t)bytes.length);
    if (!saved) {
        [_rejectedFields addObject:field];
        [self showRefusal:YES];
    } else {
        [self committed:bytes.length replacing:[_snapshot commit:field.text forField:(uint32_t)field.tag]];
        [_rejectedFields removeObject:field];
        if (_showingEditError && !_rejectedFields.count) [self feedback:nil];
    }
    return saved;
}

// A commit can free projection space. Leave the controls mounted until layout.
- (void)retryRefusedWidth {
    if (_refusedWidth) {
        _refusedWidth = 0;
        [self setNeedsLayout];
    }
}

- (void)committed:(NSUInteger)length replacing:(NSString *)previous {
    if (_refusedWidth && length < [previous lengthOfBytesUsingEncoding:NSUTF8StringEncoding])
        [self retryRefusedWidth];
}

- (void)textViewDidChange:(UITextView *)field {
    [self save:field];
    if (_viewportPending) [self setNeedsLayout];
}

- (NSInteger)numberOfComponentsInPickerView:(UIPickerView *)picker {
    (void)picker;
    return 1;
}

- (NSInteger)pickerView:(UIPickerView *)picker numberOfRowsInComponent:(NSInteger)component {
    (void)component;
    return [_snapshot choice:(uint32_t)picker.tag].options.count;
}

- (NSString *)pickerView:(UIPickerView *)picker titleForRow:(NSInteger)row forComponent:(NSInteger)component {
    (void)component;
    NSArray *options = [_snapshot choice:(uint32_t)picker.tag].options;
    return (NSUInteger)row < options.count ? options[row] : nil;
}

- (void)pickerView:(UIPickerView *)picker didSelectRow:(NSInteger)row inComponent:(NSInteger)component {
    if (!_root || ![picker isDescendantOfView:_root]) return;
    if (![_snapshot isCurrent:(uint32_t)picker.tag]) return;
    BurinChoiceSnapshot *choice = [_snapshot choice:(uint32_t)picker.tag];
    uint32_t previous = choice.selected;
    if (![choice selectIndex:row]) {
        if (choice.selected < choice.options.count)
            [picker selectRow:choice.selected inComponent:component animated:NO];
        [self showRefusal:YES];
    } else {
        if (previous != choice.selected) [self retryRefusedWidth];
        if (_showingEditError && !_rejectedFields.count) [self feedback:nil];
    }
    if (choice.selected < choice.options.count) picker.accessibilityValue = choice.options[choice.selected];
}

- (void)toggle:(UISwitch *)sender {
    if (!_root || ![sender isDescendantOfView:_root]) return;
    // Restore the committed state if activation is blocked by an editor.
    [self activateControl:(uint32_t)sender.tag];
    if ([sender isDescendantOfView:_root]) sender.on = [_snapshot choice:(uint32_t)sender.tag].checked;
}

- (void)activate:(UIButton *)sender {
    if (!_root || ![sender isDescendantOfView:_root]) return;
    [self activateControl:(uint32_t)sender.tag];
}

- (void)activateControl:(uint32_t)identity {
    if ([_snapshot control:identity] && ![_snapshot isCurrent:identity]) return;
    // Opening the palette submits nothing, so like the palette key it leaves
    // refused drafts and their error in place. Composition still blocks it.
    if (_commands && burin_ui_is_palette_button(identity)) {
        for (UITextView *field in _fields) {
            if (field.markedTextRange) {
                [self feedback:@"Finish composing text first."];
                return;
            }
        }
        if (!_showingEditError) [self feedback:nil];
        int result = burin_ui_activate(identity);
        if (result == 4) [_commands openedFrom:identity];
        else if (result < 0) [self feedback:@"Invalid action."];
        return;
    }
    for (UITextView *field in _fields) {
        if (![self save:field]) {
            if (field.markedTextRange) [self feedback:@"Finish composing text first."];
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
            [self reprojectKeepingHiddenFocus:NO];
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
    uint16_t limit = burin_ui_max_width();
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
            else [parent addArrangedSubview:flow];
            [parents addObject:flow];
            continue;
        }
        if (group && e.role != BURIN_END) {
            parent = Stack((BurinElement){ .role = BURIN_COLUMN });
            [group addSlot:parent track:layout element:e];
        }
        BurinChoiceSnapshot *choice = e.role == BURIN_SUBMIT ? [next choice:e.id] : nil;
        NSString *text = choice.label ?: String(e.text);
        switch (e.role) {
            case BURIN_END:
                [parents removeLastObject];
                break;
            case BURIN_APP: case BURIN_NAV: case BURIN_PAGE: case BURIN_PANEL:
            case BURIN_COLUMN: case BURIN_ROW: case BURIN_CARD: case BURIN_FORM: {
                UIStackView *stack = Stack(e);
                if (e.role == BURIN_APP) {
                    _root = stack;
                    if (burin_ui_max_width()) stack.alignment = UIStackViewAlignmentCenter;
                    self.backgroundColor = Color(e.background);
                    stack.backgroundColor = UIColor.clearColor;
                } else if (pageIndex != NSNotFound && e.role == BURIN_PAGE && parent == _root) {
                    [parent insertArrangedSubview:stack atIndex:pageIndex];
                } else [parent addArrangedSubview:stack];
                if (e.role == BURIN_PAGE && parent == _root) _page = stack;
                [parents addObject:stack];
                break;
            }
            case BURIN_TEXTAREA: {
                [parent addArrangedSubview:Label(&items[i], text)];
                UITextView *field = [UITextView new];
                field.tag = e.id;
                if (burin_ui_password(e.id)) {
                    field.secureTextEntry = YES;
                    field.textContentType = UITextContentTypePassword;
                    field.autocorrectionType = UITextAutocorrectionTypeNo;
                    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
                }
                field.accessibilityLabel = text;
                field.text = String(e.value);
                field.font = Font(&items[i]);
                field.textColor = Color(e.foreground);
                field.textAlignment = Alignment(e);
                field.tintColor = field.textColor;
                field.textContainer.lineFragmentPadding = 0;
                CGFloat p = e.padding;
                field.textContainerInset = UIEdgeInsetsMake(p, p, p, p);
                field.delegate = self;
                BurinApplyStyle(field, e);
                [field.heightAnchor constraintEqualToConstant:MAX(e.min_height, field.font.lineHeight + 2*p)].active = YES;
                [_fields addObject:field];
                [parent addArrangedSubview:field];
                break;
            }
            case BURIN_LINK: case BURIN_SUBMIT: {
                if (choice) {
                    UIStackView *box = Stack(e);
                    UILabel *label = Label(&items[i], text);
                    label.isAccessibilityElement = NO;
                    [box addArrangedSubview:label];
                    if (choice.kind == BURIN_CHECKBOX) {
                        box.axis = UILayoutConstraintAxisHorizontal;
                        box.alignment = UIStackViewAlignmentCenter;
                        UISwitch *toggle = [UISwitch new];
                        toggle.tag = e.id;
                        toggle.on = choice.checked;
                        toggle.accessibilityLabel = text;
                        [toggle addTarget:self action:@selector(toggle:) forControlEvents:UIControlEventValueChanged];
                        [box addArrangedSubview:toggle];
                    } else {
                        UIPickerView *picker = [UIPickerView new];
                        picker.tag = e.id;
                        picker.accessibilityLabel = text;
                        picker.dataSource = self;
                        picker.delegate = self;
                        picker.userInteractionEnabled = choice.options.count > 0;
                        if (!choice.options.count) picker.accessibilityTraits |= UIAccessibilityTraitNotEnabled;
                        if (choice.selected < choice.options.count) {
                            [picker selectRow:choice.selected inComponent:0 animated:NO];
                            picker.accessibilityValue = choice.options[choice.selected];
                        }
                        [box addArrangedSubview:picker];
                    }
                    [parent addArrangedSubview:box];
                    break;
                }
                UIButtonConfiguration *config = ButtonConfiguration(&items[i], text);
                UIButton *button = [UIButton buttonWithConfiguration:config primaryAction:nil];
                // An attributed configuration title is not always the accessible name.
                button.accessibilityLabel = text;
                button.contentHorizontalAlignment = e.align == 1 ? UIControlContentHorizontalAlignmentCenter :
                    e.align == 2 ? UIControlContentHorizontalAlignmentTrailing : UIControlContentHorizontalAlignmentLeading;
                BurinApplyStyle(button, e);
                if (e.role == BURIN_LINK) button.accessibilityTraits = UIAccessibilityTraitLink;
                else {
                    NSNumber *state = [next disclosureState:e.id];
                    if (state) {
                        button.accessibilityValue = state.boolValue ?
                            NSLocalizedString(@"Expanded", @"Disclosure state") :
                            NSLocalizedString(@"Collapsed", @"Disclosure state");
                    }
                }
                button.tag = e.id;
                [button addTarget:self action:@selector(activate:) forControlEvents:UIControlEventTouchUpInside];
                [parent addArrangedSubview:button];
                break;
            }
            default: {
                UIStackView *box = Stack(e);
                [box addArrangedSubview:Label(&items[i], text)];
                [parent addArrangedSubview:box];
                break;
            }
        }
    }
}

- (BOOL)reusePage:(BurinSnapshot *)next items:(const BurinElement *)items {
    if (_commands || burin_ui_command_get(0, 0) || _refusedWidth || _viewportPending ||
        _composed.count || _rejectedFields.count || _dormant.count || _scroll.sizingPass ||
        [self composing] || _page.superview != _root) return NO;
    UIView *focus = CommandResponder(self);
    BOOL reused = BurinReuseStack(_snapshot, next, items, _page, self, _fields, focus,
                                  ^(NSRange range, BurinStack *parent) {
        [self build:range items:items snapshot:next parents:[NSMutableArray arrayWithObject:parent]
              index:NSNotFound offsets:nil];
    });
    if (!reused) return NO;
    _snapshot = next;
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
    for (UITextView *field in [_fields copy]) {
        if (pageOnly && ![field isDescendantOfView:_page]) continue;
        field.delegate = nil;
        [_fields removeObject:field];
        [_rejectedFields removeObject:field];
    }
    // Weak entries can outlive a resize until the next autorelease pool drains.
    for (UIView *group in _scroll.groups.allObjects) {
        if (!pageOnly || [group isDescendantOfView:_page]) [_scroll.groups removeObject:group];
    }
    if (pageOnly) {
        [_root removeArrangedSubview:_page];
        [_page removeFromSuperview];
        [parents addObject:_root];
    } else {
        UIStackView *previous = _root;
        _root = nil;
        [previous removeFromSuperview];
        _fields = [NSMutableArray array];
        _rejectedFields = [NSMutableSet set];
    }
    _page = nil;
    uint32_t start = pageOnly ? (uint32_t)next.pageRange.location : 0;
    uint32_t end = pageOnly ? (uint32_t)NSMaxRange(next.pageRange) : count;
    [self build:NSMakeRange(start, end - start) items:items snapshot:next parents:parents
          index:pageIndex offsets:offsets];
    uint16_t limit = burin_ui_max_width();
    if (limit && _root.alignment == UIStackViewAlignmentCenter)
        for (UIView *view in pageOnly ? (_page ? @[_page] : @[]) : _root.arrangedSubviews) Cap(_root, view, limit);
    if (pageOnly) return;
    _root.translatesAutoresizingMaskIntoConstraints = NO;
    [_scroll addSubview:_root];
    UILayoutGuide *content = _scroll.contentLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [_root.topAnchor constraintEqualToAnchor:content.topAnchor],
        [_root.bottomAnchor constraintEqualToAnchor:content.bottomAnchor],
        [_root.leadingAnchor constraintEqualToAnchor:content.leadingAnchor],
        [_root.trailingAnchor constraintEqualToAnchor:content.trailingAnchor],
        [_root.widthAnchor constraintEqualToAnchor:_scroll.frameLayoutGuide.widthAnchor],
    ]];
    _scroll.contentOffset = CGPointZero;
}
@end

UIView *BurinCreateComponentView(BurinEffect effect) {
    BurinComponentView *view = [BurinComponentView new];
    view.effect = effect;
    return view;
}
