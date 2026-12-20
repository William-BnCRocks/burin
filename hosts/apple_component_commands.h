// Shared UIKit/AppKit adapter. Zig owns matching, shortcuts, selection and
// activation. This view owns only presentation, focus and the toast deadline.
#if TARGET_OS_IOS
typedef UIButton BurinCommandButton;
typedef UITextField BurinCommandSearch;
typedef UILabel BurinCommandLabel;
#define BURIN_SEARCH_DELEGATE UITextFieldDelegate
#else
typedef NSButton BurinCommandButton;
typedef NSSearchField BurinCommandSearch;
typedef NSTextField BurinCommandLabel;
#define BURIN_SEARCH_DELEGATE NSSearchFieldDelegate
#endif

static NSString *CommandString(uint32_t kind, uint32_t index) {
    return String(burin_ui_command_text(kind, index)) ?: @"";
}

static BurinView *CommandControl(BurinView *view, uint32_t identity) {
    if (!identity) return nil;
#if TARGET_OS_IOS
    if (view.hidden || view.alpha <= 0) return nil;
    if (view.tag == identity && ([view isKindOfClass:UISwitch.class] ||
        [view isKindOfClass:UIPickerView.class])) return view;
#endif
    if ([view isKindOfClass:[BurinCommandButton class]] && view.tag == identity) return view;
#if TARGET_OS_IOS
    if ([view isKindOfClass:UITextView.class] && view.tag == identity) return view;
#else
    if ([view isKindOfClass:NSSecureTextField.class] && view.tag == identity) return view;
    if ([view isKindOfClass:NSTextView.class] && view.tag == identity) return view;
#endif
    for (BurinView *child in view.subviews) {
        BurinView *found = CommandControl(child, identity);
        if (found) return found;
    }
    return nil;
}

#if TARGET_OS_IOS
static UIView *CommandResponder(UIView *view) {
    if (view.isFirstResponder) return view;
    for (UIView *child in view.subviews) {
        UIView *found = CommandResponder(child);
        if (found) return found;
    }
    return nil;
}
#endif

@interface BurinCommandSurface : BurinView <BURIN_SEARCH_DELEGATE>
@property(nonatomic, weak) BurinView *controls;
@property(nonatomic, copy) void (^activate)(uint32_t);
- (void)refresh;
- (void)openedFrom:(uint32_t)identity;
- (BOOL)handleKey:(uint32_t)code text:(NSString *)text modifiers:(uint32_t)modifiers editing:(BOOL)editing;
- (BOOL)send:(uint32_t)event argument:(uint32_t)arg;
@end

@implementation BurinCommandSurface {
    BurinScroll *_panel;
    BurinView *_content;
    BurinCommandSearch *_search;
    BurinCommandButton *_dismiss, *_closeToast;
    BurinCommandLabel *_title, *_body, *_toast;
    NSMutableArray<BurinCommandButton *> *_items;
    __weak BurinView *_previous;
    uint32_t _opener, _mode, _sequence, _selected, _announcement, _anchor;
    NSTimer *_expiry;
    uint64_t _lastTick;
    BOOL _reveal;
}

- (BurinCommandButton *)button:(NSString *)title action:(SEL)action {
#if TARGET_OS_IOS
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:title forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    button.titleLabel.adjustsFontForContentSizeCategory = YES;
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active = YES;
#else
    NSButton *button = [NSButton buttonWithTitle:title target:self action:action];
#endif
    return button;
}

- (BurinCommandLabel *)label {
#if TARGET_OS_IOS
    UILabel *label = [UILabel new];
    label.numberOfLines = 0;
    label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    label.adjustsFontForContentSizeCategory = YES;
#else
    NSTextField *label = [NSTextField wrappingLabelWithString:@""];
#endif
    return label;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _lastTick = (uint64_t)(NSProcessInfo.processInfo.systemUptime * 1000);
    _dismiss = [self button:NSLocalizedString(@"Close", nil) action:@selector(dismiss:)];
    _closeToast = [self button:NSLocalizedString(@"Dismiss", nil) action:@selector(dismissToast:)];
    _items = [NSMutableArray array];
    _panel = [[BurinScroll alloc] initWithFrame:CGRectZero];
    _search = [BurinCommandSearch new];
    _search.delegate = self;
    _title = [self label];
    _body = [self label];
    _toast = [self label];
#if TARGET_OS_IOS
    _content = [UIView new];
    [_panel addSubview:_content];
    _panel.backgroundColor = UIColor.secondarySystemBackgroundColor;
    _panel.layer.cornerRadius = 12;
    _title.accessibilityTraits |= UIAccessibilityTraitHeader;
    _search.borderStyle = UITextBorderStyleRoundedRect;
    _search.returnKeyType = UIReturnKeySearch;
    [_search addTarget:self action:@selector(query:) forControlEvents:UIControlEventEditingChanged];
    _toast.backgroundColor = UIColor.secondarySystemBackgroundColor;
    _closeToast.backgroundColor = _toast.backgroundColor;
#else
    _content = [BurinDocument new];
    _panel.documentView = _content;
    _panel.hasVerticalScroller = YES;
    _panel.autohidesScrollers = YES;
    _panel.borderType = NSBezelBorder;
    _title.accessibilityRole = @"AXHeading";
    _toast.drawsBackground = YES;
    _toast.backgroundColor = NSColor.controlBackgroundColor;
#endif
    [_content addSubview:_title];
    [_content addSubview:_dismiss];
    [_content addSubview:_search];
    [_content addSubview:_body];
    [self addSubview:_panel];
    [self addSubview:_toast];
    [self addSubview:_closeToast];
    return self;
}

- (void)dealloc {
    [_expiry invalidate];
}

// Zig already opened the UI for this authored control. Restore focus to it.
- (void)openedFrom:(uint32_t)identity {
    _opener = identity;
    [self refresh];
    _opener = 0;
}

- (void)advanceNotices {
    uint64_t now = (uint64_t)(NSProcessInfo.processInfo.systemUptime * 1000);
    uint32_t elapsed = (uint32_t)MIN(now - _lastTick, UINT32_MAX);
    _lastTick = now;
    if (burin_ui_command_get(5, 0)) burin_ui_command_event(6, elapsed, NULL, 0);
}

- (BOOL)send:(uint32_t)event argument:(uint32_t)arg {
    if (event == 3 || event == 5 || event == 7) {
        uint32_t clicked = _sequence;
        [self advanceNotices];
        if (clicked != burin_ui_command_get(5, 0)) {
            [self refresh];
            if (event == 7) return YES;
        }
    }
    int result = burin_ui_command_event(event, arg, NULL, 0);
    if (!result) return NO;
    if (result == 2 && self.activate) self.activate(burin_ui_command_get(10, 0));
    [self refresh];
    return YES;
}

- (BurinView *)nativeFocus {
#if TARGET_OS_IOS
    return CommandResponder(self.controls);
#else
    NSResponder *first = self.window.firstResponder;
    if ([first isKindOfClass:NSTextView.class] && [(NSTextView *)first isFieldEditor])
        first = (NSResponder *)[(NSTextView *)first delegate];
    return [first isKindOfClass:NSView.class] && [(NSView *)first isDescendantOf:self.controls] ?
        (NSView *)first : nil;
#endif
}

- (BOOL)handleKey:(uint32_t)code text:(NSString *)text modifiers:(uint32_t)modifiers editing:(BOOL)editing {
    if (!code) {
        if (editing || text.length != 1 || !(modifiers & (512 | 1024 | 2048))) return NO;
        unichar letter = [text.lowercaseString characterAtIndex:0];
        if (!(letter >= 'a' && letter <= 'z') && !(letter >= '0' && letter <= '9')) return NO;
        code = letter;
    } else if (!_mode) return NO;
    if (!_mode) {
        BurinView *focus = [self nativeFocus];
        burin_ui_command_event(9, focus.tag > 0 ? (uint32_t)focus.tag : 0, NULL, 0);
    }
    return [self send:5 argument:code | modifiers | (editing ? 4096 : 0)];
}

- (void)dismiss:(id)sender { (void)sender; [self send:4 argument:0]; }
- (void)dismissToast:(id)sender { if (sender == _closeToast) [self send:7 argument:0]; }
- (void)choose:(BurinCommandButton *)button {
    if (!_mode || !button.enabled) return;
    NSUInteger index = [_items indexOfObjectIdenticalTo:button];
    if (index == NSNotFound || button.tag != burin_ui_command_get(15, (uint32_t)index)) return;
    [self send:3 argument:(uint32_t)index];
}

- (void)query:(id)sender {
    (void)sender;
#if TARGET_OS_IOS
    if (_search.markedTextRange) return;
    NSString *query = _search.text ?: @"";
#else
    if ([(NSTextView *)_search.currentEditor hasMarkedText]) return;
    NSString *query = _search.stringValue;
#endif
    NSData *data = [query dataUsingEncoding:NSUTF8StringEncoding];
    if (data && data.length <= UINT32_MAX)
        burin_ui_command_event(2, 0, query.UTF8String, (uint32_t)data.length);
    // Restore the last accepted query if the application rejected this edit.
    [self refresh];
}

#if TARGET_OS_IOS
- (BOOL)textFieldShouldReturn:(UITextField *)field {
    if (!field.markedTextRange) [self send:5 argument:13];
    return NO;
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self && !_mode ? nil : hit;
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)touches; (void)event;
    if (_mode) [self send:4 argument:0];
}
- (BOOL)accessibilityPerformEscape { return [self send:4 argument:0]; }
#else
- (BOOL)isFlipped { return YES; }
- (NSView *)hitTest:(NSPoint)point {
    NSView *hit = [super hitTest:point];
    return hit == self && !_mode ? nil : hit;
}
- (void)mouseDown:(NSEvent *)event {
    (void)event;
    if (_mode) [self send:4 argument:0];
}
- (void)controlTextDidChange:(NSNotification *)note { [self query:note.object]; }
- (BOOL)control:(NSControl *)control textView:(NSTextView *)editor doCommandBySelector:(SEL)selector {
    NSEvent *event = NSApp.currentEvent;
    if (control != _search || editor.hasMarkedText || (event.type == NSEventTypeKeyDown && event.isARepeat)) return NO;
    uint32_t key = selector == @selector(moveUp:) ? 38 : selector == @selector(moveDown:) ? 40 :
        selector == @selector(insertNewline:) ? 13 : selector == @selector(cancelOperation:) ? 27 : 0;
    return key && [self send:5 argument:key];
}
#endif

- (void)refreshToast {
    // Announcement identity records insertion, independently of the notice
    // currently displayed. Revealing an older queued notice stays silent.
    uint32_t announcement = burin_ui_command_get(11, 0);
    if (!announcement) _announcement = 0; // Navigation may restart insertion IDs.
    if (announcement && announcement != _announcement) {
        _announcement = announcement;
        NSString *message = CommandString(7, 0);
        BOOL urgent = burin_ui_command_get(12, 0) != 0;
#if TARGET_OS_IOS
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, [[NSAttributedString alloc]
            initWithString:message attributes:@{ UIAccessibilitySpeechAttributeQueueAnnouncement: @(!urgent) }]);
#else
        NSAccessibilityPostNotificationWithUserInfo(self, NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey: message,
              NSAccessibilityPriorityKey: @(urgent ? NSAccessibilityPriorityHigh : NSAccessibilityPriorityMedium)});
#endif
    }
    uint32_t sequence = burin_ui_command_get(5, 0);
    if (_sequence == sequence && sequence) {
        if (!_expiry) [self scheduleExpiry];
        return;
    }
    // Retire the previous action target even when a press is still in flight.
    if (_sequence) {
        [_closeToast removeFromSuperview];
        _closeToast = [self button:NSLocalizedString(@"Dismiss", nil) action:@selector(dismissToast:)];
#if TARGET_OS_IOS
        _closeToast.backgroundColor = _toast.backgroundColor;
#endif
        [self addSubview:_closeToast];
    }
    _sequence = sequence;
    [_expiry invalidate];
    _expiry = nil;
    _toast.hidden = _closeToast.hidden = !sequence;
    if (!sequence) return;
#if TARGET_OS_IOS
    _toast.text = CommandString(4, 0);
#else
    _toast.stringValue = CommandString(4, 0);
#endif
    [self scheduleExpiry];
}

- (void)scheduleExpiry {
    uint32_t remaining = burin_ui_command_get(8, 0);
    if (!remaining) return;
    __weak BurinCommandSurface *weakSelf = self;
    _expiry = [NSTimer scheduledTimerWithTimeInterval:remaining / 1000.0 repeats:NO block:^(NSTimer *timer) {
        BurinCommandSurface *surface = weakSelf;
        if (!surface || timer != surface->_expiry) return;
        surface->_expiry = nil;
        [surface advanceNotices];
        [surface refresh];
    }];
}

- (void)refresh {
    uint32_t previous = _mode, previousSelection = _selected;
    _mode = burin_ui_command_get(1, 0);
    [self refreshToast];
    _panel.hidden = !_mode;
    self.hidden = !_mode && !_sequence;
#if TARGET_OS_IOS
    self.accessibilityViewIsModal = _mode != 0;
    [self setNeedsLayout];
#else
    self.needsLayout = YES;
#endif
    if (!_mode) {
        _reveal = NO;
        _anchor = 0;
        if (previous) {
            BurinView *restore = nil;
#if TARGET_OS_IOS
            [_search resignFirstResponder];
            if ([_previous isDescendantOfView:self.controls]) restore = _previous;
            if (!restore) restore = CommandControl(self.controls, burin_ui_command_get(9, 0));
            if (![restore becomeFirstResponder]) [self.superview becomeFirstResponder];
            UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, restore ?: self.controls);
#else
            if ([_previous isDescendantOf:self.controls]) restore = _previous;
            if (!restore) restore = CommandControl(self.controls, burin_ui_command_get(9, 0));
            // Without a live opener the window keeps key equivalents routed here.
            [self.window makeFirstResponder:restore];
            NSAccessibilityPostNotification(restore ?: self.controls, NSAccessibilityFocusedUIElementChangedNotification);
#endif
            _previous = nil;
        }
        return;
    }
    // An authored opener control takes focus back over the prior native focus.
    if (!previous) _previous = CommandControl(self.controls, _opener) ?: [self nativeFocus];
    NSString *title = CommandString(1, 0);
    NSString *body = CommandString(5, 0);
    NSString *query = CommandString(6, 0);
    uint32_t anchor = _mode == 2 ? burin_ui_command_get(7, 0) : 0;
    BOOL changed = previous != _mode || _anchor != anchor;
    _anchor = anchor;
    _search.hidden = _mode != 1;
    _body.hidden = !body.length;
#if TARGET_OS_IOS
    if (![_title.text isEqualToString:title] || ![_body.text isEqualToString:body]) changed = YES;
    _title.text = title;
    _body.text = body;
    _search.accessibilityLabel = title;
    if (!_search.markedTextRange && ![_search.text isEqualToString:query]) _search.text = query;
#else
    if (![_title.stringValue isEqualToString:title] || ![_body.stringValue isEqualToString:body]) changed = YES;
    _title.stringValue = title;
    _body.stringValue = body;
    _search.accessibilityLabel = title;
    if (![(NSTextView *)_search.currentEditor hasMarkedText] && ![_search.stringValue isEqualToString:query])
        _search.stringValue = query;
#endif
    uint32_t count = burin_ui_command_get(2, 0);
    _selected = burin_ui_command_get(3, 0);
    if (previousSelection != _selected || _items.count != count) changed = YES;
    while (_items.count > count) {
        [_items.lastObject removeFromSuperview];
        [_items removeLastObject];
    }
    for (uint32_t i = 0; i < count; ++i) {
        NSString *name = CommandString(2, i);
        NSString *shortcut = CommandString(3, i);
        NSString *label = shortcut.length ? [NSString stringWithFormat:@"%@   %@", name, shortcut] : name;
        BOOL enabled = burin_ui_command_get(4, i) != 0;
        BurinCommandButton *stale = i < _items.count ? _items[i] : nil;
        // Titles and shortcuts need not be unique. A released press must still
        // target the same command even when a resize filters the result list.
        uint32_t command = burin_ui_command_get(15, i);
        if (!stale || stale.tag != command) {
            BurinCommandButton *button = [self button:label action:@selector(choose:)];
            button.tag = command;
            changed = YES;
            if (!stale) {
                [_content addSubview:button];
                [_items addObject:button];
            } else {
#if TARGET_OS_IOS
                [_content insertSubview:button aboveSubview:stale];
                [stale removeFromSuperview];
#else
                BOOL focused = self.window.firstResponder == stale;
                [_content replaceSubview:stale with:button];
                if (focused) [self.window makeFirstResponder:button];
#endif
                _items[i] = button;
            }
        }
        BurinCommandButton *button = _items[i];
        if (button.enabled != enabled) changed = YES;
        button.enabled = enabled;
#if TARGET_OS_IOS
        [button setTitle:label forState:UIControlStateNormal];
        button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
        button.selected = button.enabled && i == _selected;
        button.backgroundColor = button.selected ? UIColor.tertiarySystemFillColor : UIColor.clearColor;
#else
        button.title = label;
        button.alignment = NSTextAlignmentLeft;
        button.bezelColor = button.enabled && i == _selected ? NSColor.controlAccentColor : nil;
        [button setAccessibilitySelected:button.enabled && i == _selected];
#endif
    }
    // A notification refresh must neither force a scroll nor cancel a
    // pending reveal before the next layout pass.
    if (changed) _reveal = YES;
    if (previous == _mode && previousSelection != _selected && _selected < count && _items[_selected].enabled) {
        NSString *name = CommandString(2, _selected);
#if TARGET_OS_IOS
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, name);
#else
        if (_mode == 2) [self.window makeFirstResponder:_items[_selected]];
        NSAccessibilityPostNotificationWithUserInfo(self, NSAccessibilityAnnouncementRequestedNotification,
            @{NSAccessibilityAnnouncementKey: name, NSAccessibilityPriorityKey: @(NSAccessibilityPriorityMedium)});
#endif
    }
    if (previous != _mode) {
        BurinView *target = _mode == 1 ? (BurinView *)_search :
            _selected < count && _items[_selected].enabled ? (BurinView *)_items[_selected] : _dismiss;
#if TARGET_OS_IOS
        if (_mode != 1) [_search resignFirstResponder];
        [target becomeFirstResponder];
        UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, target);
#else
        [self.window makeFirstResponder:target];
        NSAccessibilityPostNotification(target, NSAccessibilityFocusedUIElementChangedNotification);
#endif
    }
}

static CGFloat CommandHeight(BurinCommandLabel *label, CGFloat width) {
#if TARGET_OS_IOS
    return ceil([label sizeThatFits:CGSizeMake(width, CGFLOAT_MAX)].height);
#else
    label.preferredMaxLayoutWidth = width;
    return ceil(label.intrinsicContentSize.height);
#endif
}

#if TARGET_OS_IOS
- (void)layoutSubviews {
    [super layoutSubviews];
#else
- (void)layout {
    [super layout];
#endif
    CGFloat width = self.bounds.size.width, height = self.bounds.size.height;
    if (width < 1 || height < 1) return;
    CGFloat margin = MIN(12, width / 12);
    if (_sequence) {
        CGFloat closeWidth = MIN(width * 0.45, _closeToast.intrinsicContentSize.width + 20);
        CGFloat textWidth = MAX(1, width - closeWidth - 2 * margin);
        CGFloat toastHeight = MIN(height, MAX(44, CommandHeight(_toast, textWidth) + 12));
        _toast.frame = CGRectMake(margin, height - toastHeight, textWidth, toastHeight);
        _closeToast.frame = CGRectMake(margin + textWidth, height - toastHeight, closeWidth, toastHeight);
        height -= toastHeight;
    }
    if (!_mode) return;
    CGFloat w = MIN(520, width - margin * 2);
    CGFloat x = (width - w) / 2;
    CGFloat inner = MAX(1, w - 2 * margin);
    CGFloat closeWidth = MIN(inner * 0.45, _dismiss.intrinsicContentSize.width + 20);
    CGFloat titleWidth = MAX(1, inner - closeWidth);
    CGFloat titleHeight = MAX(44, CommandHeight(_title, titleWidth));
    _title.frame = CGRectMake(margin, margin, titleWidth, titleHeight);
    _dismiss.frame = CGRectMake(margin + titleWidth, margin, closeWidth, titleHeight);
    CGFloat y = margin + titleHeight;
    if (!_search.hidden) {
        _search.frame = CGRectMake(margin, y, inner, 44);
        y += 48;
    }
    if (!_body.hidden) {
        CGFloat h = CommandHeight(_body, inner);
        _body.frame = CGRectMake(margin, y, inner, h);
        y += h + margin;
    }
    for (BurinCommandButton *button in _items) {
        CGFloat h = MAX(44, button.intrinsicContentSize.height);
        button.frame = CGRectMake(margin, y, inner, h);
        y += h + 2;
    }
    CGFloat h = MIN(y + margin, MAX(0, height - 2 * margin));
    CGFloat top = (height - h) / 2;
    if (_mode == 2) {
        BurinView *anchor = CommandControl(self.controls, burin_ui_command_get(7, 0)) ?: _previous ?: self.controls;
        CGRect bounds = [anchor convertRect:anchor.bounds toView:self];
        x = MAX(margin, MIN(CGRectGetMinX(bounds), width - w - margin));
        CGFloat below = CGRectGetMaxY(bounds);
        top = MIN(MAX(0, height - h), MAX(0, below + h <= height ? below : CGRectGetMinY(bounds) - h));
    }
    _panel.frame = CGRectMake(x, top, w, h);
    _content.frame = CGRectMake(0, 0, w, y + margin);
#if TARGET_OS_IOS
    _panel.contentSize = _content.frame.size;
    if (_reveal && _selected < _items.count) [_panel scrollRectToVisible:_items[_selected].frame animated:NO];
#else
    if (_reveal && _selected < _items.count) [_content scrollRectToVisible:_items[_selected].frame];
#endif
    _reveal = NO;
}
@end
#undef BURIN_SEARCH_DELEGATE
