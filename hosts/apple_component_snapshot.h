// ABI strings expire at the next projection. Own the semantic values and split
// out the single top-level page so navigation need not detach sibling controls.
#import <Foundation/Foundation.h>
#include "burin_components.h"

static NSString *String(const char *s) {
    return s ? [NSString stringWithUTF8String:s] : @"";
}

static NSString *ChoiceString(const char *bytes, size_t length) {
    return [[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding] ?: @"";
}

@interface BurinChoiceSnapshot : NSObject
@property(nonatomic, readonly) uint32_t kind, selected;
@property(nonatomic, readonly) BOOL checked;
@property(nonatomic, readonly, copy) NSString *label;
@property(nonatomic, readonly, copy) NSArray<NSString *> *options;
- (instancetype)initWithID:(uint32_t)identity;
- (BOOL)selectIndex:(NSInteger)index;
@end

@implementation BurinChoiceSnapshot {
    uint32_t _identity;
}

- (instancetype)initWithID:(uint32_t)identity {
    if (!(self = [super init])) return nil;
    BurinChoice choice;
    if (!burin_ui_choice(identity, &choice)) return nil;
    _identity = identity;
    _kind = choice.kind;
    _checked = choice.checked != 0;
    _selected = choice.selected;
    _label = ChoiceString(choice.label, choice.label_len);
    NSMutableArray *options = [NSMutableArray arrayWithCapacity:choice.count];
    for (uint32_t i = 0; i < choice.count; ++i) {
        size_t length = 0;
        const char *bytes = burin_ui_option_label(identity, i, &length);
        [options addObject:bytes ? ChoiceString(bytes, length) : @""];
    }
    _options = [options copy];
    return self;
}

// Commit in place so a picker action can leave the active editor mounted.
- (BOOL)selectIndex:(NSInteger)index {
    if (index < 0 || (NSUInteger)index >= _options.count) return NO;
    if (_selected == (uint32_t)index) return YES;
    if (!burin_ui_select(_identity, (uint32_t)index)) return NO;
    _selected = (uint32_t)index;
    return YES;
}

- (NSUInteger)hash { return _identity; }

- (BOOL)isEqual:(id)object {
    if (![object isKindOfClass:BurinChoiceSnapshot.class]) return NO;
    BurinChoiceSnapshot *other = object;
    return _identity == other->_identity && _kind == other.kind && _checked == other.checked &&
        _selected == other.selected && [_label isEqual:other.label] && [_options isEqual:other.options];
}
@end

@interface BurinSnapshot : NSObject
@property(nonatomic, readonly) NSRange pageRange;
@property(nonatomic, readonly, copy) NSString *pagePath;
- (instancetype)initWithItems:(const BurinElement *)items count:(uint32_t)count;
- (BurinChoiceSnapshot *)choice:(uint32_t)identity;
- (NSNumber *)disclosureState:(uint32_t)identity;
- (NSString *)commit:(NSString *)text forField:(uint32_t)field;
- (BOOL)matchesShell:(BurinSnapshot *)other;
- (BOOL)matchesPage:(BurinSnapshot *)other;
@end

@implementation BurinSnapshot {
    NSArray *_shell, *_page;
    NSMutableDictionary<NSNumber *, BurinChoiceSnapshot *> *_choices;
    NSMutableDictionary<NSNumber *, NSNumber *> *_disclosures;
    NSMutableDictionary<NSNumber *, NSString *> *_shellValues, *_pageValues;
}

- (instancetype)initWithItems:(const BurinElement *)items count:(uint32_t)count {
    if (!(self = [super init])) return nil;
    _shellValues = [NSMutableDictionary dictionary];
    _pageValues = [NSMutableDictionary dictionary];
    NSMutableArray *shell = [NSMutableArray array];
    NSMutableArray *page = [NSMutableArray array];
    NSMutableArray *target = shell;
    const BurinLayout *layouts = burin_ui_layouts();
    unsigned depth = 0, pages = 0;
    for (uint32_t i = 0; i < count; ++i) {
        BurinElement e = items[i];
        if (e.role == BURIN_PAGE) ++pages;
        if (e.role == BURIN_PAGE && depth == 1) {
            _pageRange.location = i;
            _pagePath = [String(e.value) copy];
            [shell addObject:NSNull.null];
            target = page;
        }
        NSString *value = String(e.value);
        if (e.role == BURIN_TEXTAREA) {
            NSMutableDictionary *values = target == page ? _pageValues : _shellValues;
            values[@(e.id)] = value;
            value = @"";
        }
        BurinChoiceSnapshot *choice = e.role == BURIN_SUBMIT ?
            [[BurinChoiceSnapshot alloc] initWithID:e.id] : nil;
        if (choice) {
            if (!_choices) _choices = [NSMutableDictionary dictionary];
            _choices[@(e.id)] = choice;
        }
        // A disclosure can change state without changing its title or children.
        int state = e.role == BURIN_SUBMIT && e.id && !choice ? burin_ui_disclosure_state(e.id) : -1;
        if (state >= 0) {
            if (!_disclosures) _disclosures = [NSMutableDictionary dictionary];
            _disclosures[@(e.id)] = @(state);
        }
        [target addObject:@[@(state), @(e.role), @(e.id), choice ?: (id)String(e.text), value,
            @(e.foreground), @(e.background), @(e.border), @(e.font_size), @(e.weight), String(burin_ui_font_family(&items[i])),
            @(e.padding), @(e.gap), @(e.radius), @(e.border_width), @(e.min_height), @(e.align)]];
        [target addObject:[NSData dataWithBytes:&layouts[i] length:sizeof(BurinLayout)]];
        switch (e.role) {
            case BURIN_APP: case BURIN_NAV: case BURIN_PAGE: case BURIN_PANEL:
            case BURIN_COLUMN: case BURIN_ROW: case BURIN_CARD: case BURIN_FORM:
                ++depth;
                break;
            case BURIN_END:
                if (--depth == 1 && target == page) {
                    _pageRange.length = i + 1 - _pageRange.location;
                    target = shell;
                }
                break;
        }
    }
    // Only one direct page can be replaced independently. Siblings or
    // nested pages still participate in equality, but refresh as a full tree.
    if (pages != 1) {
        _pageRange = NSMakeRange(0, 0);
        _pagePath = nil;
    }
    _shell = shell;
    _page = page;
    return self;
}

- (BurinChoiceSnapshot *)choice:(uint32_t)identity {
    return _choices[@(identity)];
}

- (NSNumber *)disclosureState:(uint32_t)identity {
    return _disclosures[@(identity)];
}

// Never compare marked text or rejected drafts with committed model text.
// Returns the value this commit replaces.
- (NSString *)commit:(NSString *)text forField:(uint32_t)field {
    NSMutableDictionary *values = _pageValues[@(field)] ? _pageValues : _shellValues;
    NSString *previous = values[@(field)];
    values[@(field)] = [text copy];
    return previous;
}

- (BOOL)matchesShell:(BurinSnapshot *)other {
    return [_shell isEqual:other->_shell] && [_shellValues isEqual:other->_shellValues];
}

- (BOOL)matchesPage:(BurinSnapshot *)other {
    return [_page isEqual:other->_page] && [_pageValues isEqual:other->_pageValues];
}
@end

// Ordinary groups keep their platform stack. Only an explicitly arranged group
// owns frames. A slot is a native stack so a label + editor is still one track.
#if TARGET_OS_IOS
typedef UIView BurinView;
typedef UIScrollView BurinScroll;
typedef UIStackView BurinStack;
#else
typedef NSView BurinView;
typedef NSScrollView BurinScroll;
typedef NSStackView BurinStack;
@interface BurinDocument : NSView
@end
@implementation BurinDocument
- (BOOL)isFlipped { return YES; }
@end
#endif

// A keyboard or window resize can change only the viewport height while a
// document-sized child retains its old frame. Notify those groups explicitly.
@interface BurinViewport : BurinScroll
@property(nonatomic, readonly) NSHashTable<BurinView *> *groups;
@property(nonatomic, strong) NSObject *sizingPass;
@end
@implementation BurinViewport
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    _groups = [NSHashTable weakObjectsHashTable];
    return self;
}
#if TARGET_OS_IOS
- (void)setBounds:(CGRect)bounds {
    CGSize previous = self.bounds.size;
    [super setBounds:bounds];
    if (!CGSizeEqualToSize(previous, self.bounds.size))
        for (BurinView *group in _groups) [group setNeedsLayout];
}
#else
- (void)setFrameSize:(NSSize)size {
    CGSize previous = self.frame.size;
    [super setFrameSize:size];
    if (!CGSizeEqualToSize(previous, self.frame.size))
        for (BurinView *group in _groups) group.needsLayout = YES;
}
#endif
@end

// A capped plain row can run out of room even without explicit tracks.
// Use the same wrapping layout as arranged rows, keeping each field and
// its label in one slot. Uncapped stacks retain native sizing.
static BOOL BurinUsesFlow(BurinElement element, BurinLayout layout, uint16_t limit, BOOL inRow) {
    if (layout.arranged) return element.role == BURIN_ROW || element.role == BURIN_COLUMN;
    // In a row, the group fills the track height. Its controls keep
    // their measured heights even beside a taller neighbor.
    if (layout.tracked && inRow &&
        (element.role == BURIN_COLUMN || element.role == BURIN_CARD || element.role == BURIN_FORM)) return YES;
    return limit && (element.role == BURIN_ROW || element.role == BURIN_NAV);
}

@interface BurinFlow : BurinView
@property(nonatomic, readonly, getter=isRow) BOOL row;
+ (NSDictionary *)offsetsIn:(BurinViewport *)viewport;
- (instancetype)initWithElement:(BurinElement)e layout:(BurinLayout)layout viewport:(BurinViewport *)viewport
                         index:(uint32_t)index offsets:(NSDictionary *)offsets;
- (void)addSlot:(BurinView *)slot track:(BurinLayout)track element:(BurinElement)element;
@end

@implementation BurinFlow {
    BurinLayout _layout;
    CGFloat _padding, _gap, _minHeight;
    NSNumber *_key;
    NSValue *_restore;
    __weak BurinViewport *_viewport;
    BurinScroll *_scroll;
    BurinView *_document;
    NSMutableArray<BurinView *> *_slots, *_suppressed;
    NSMutableData *_tracks;
    NSMutableDictionary<NSNumber *, NSNumber *> *_fieldInsets;
    uint16_t _lineAlignment;
    BOOL _measuring;
    CGSize _lastBounds;
    CGSize _natural, _fit;
    __weak NSObject *_naturalPass, *_fitPass;
    CGFloat _lastWidth;
    NSLayoutConstraint *_height;
}

+ (NSDictionary *)offsetsIn:(BurinViewport *)viewport {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (BurinFlow *group in viewport.groups) {
        if (!group->_scroll) continue;
#if TARGET_OS_IOS
        if (![group isDescendantOfView:viewport]) continue;
        CGPoint offset = group->_scroll.contentOffset;
#else
        if (![group isDescendantOf:viewport]) continue;
        CGPoint offset = group->_scroll.contentView.bounds.origin;
#endif
        result[group->_key] = group->_restore ?: [NSValue valueWithBytes:&offset objCType:@encode(CGPoint)];
    }
    return result;
}

- (instancetype)initWithElement:(BurinElement)e layout:(BurinLayout)layout viewport:(BurinViewport *)viewport
                         index:(uint32_t)index offsets:(NSDictionary *)offsets {
    if (!(self = [super initWithFrame:CGRectZero])) return nil;
    _layout = layout;
    _row = e.role == BURIN_ROW || e.role == BURIN_NAV;
    if (!layout.arranged) _lineAlignment = e.align;
    _padding = e.padding;
    _gap = e.gap;
    _minHeight = e.min_height;
    _viewport = viewport;
    [viewport.groups addObject:self];
    _slots = [NSMutableArray array];
    _tracks = [NSMutableData data];
    if (layout.scroll) {
        // Negative projection indexes cannot collide with explicit unsigned keys.
        _key = layout.scroll_id ? @(layout.scroll_id) : @(-1LL - index);
        _restore = offsets[_key];
        _scroll = [BurinScroll new];
        [self addSubview:_scroll];
#if TARGET_OS_IOS
        _scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
        _document = [UIView new];
        [_scroll addSubview:_document];
#else
        _scroll.hasVerticalScroller = YES;
        _scroll.hasHorizontalScroller = _row;
        _scroll.autohidesScrollers = YES;
        _scroll.drawsBackground = NO;
        _document = [BurinDocument new];
        _scroll.documentView = _document;
#endif
    }
    return self;
}

- (void)addSlot:(BurinView *)slot track:(BurinLayout)track element:(BurinElement)element {
    _naturalPass = nil;
    _fitPass = nil;
    [_tracks appendBytes:&track length:sizeof(track)];
    if (!_layout.arranged && element.role == BURIN_TEXTAREA) {
        if (!_fieldInsets) _fieldInsets = [NSMutableDictionary dictionary];
        _fieldInsets[@(_slots.count)] = @(2 * element.padding);
    }
    [_slots addObject:slot];
    [(_document ?: self) addSubview:slot];
}

// A native stack cannot infer the width of a nested Burin flow from its
// height-only intrinsic size. Measure the unwrapped row even after a resize.
static CGFloat NaturalWidth(BurinView *view) {
    if ([view isKindOfClass:BurinFlow.class])
        return [(BurinFlow *)view measureWidth:0 height:0 place:NO].width;
    if (![view isKindOfClass:[BurinStack class]]) return MAX(0, view.intrinsicContentSize.width);
    BurinStack *stack = (BurinStack *)view;
#if TARGET_OS_IOS
    BOOL row = stack.axis == UILayoutConstraintAxisHorizontal;
    UIEdgeInsets insets = stack.layoutMargins;
#else
    BOOL row = stack.orientation == NSUserInterfaceLayoutOrientationHorizontal;
    NSEdgeInsets insets = stack.edgeInsets;
#endif
    CGFloat width = 0;
    for (BurinView *child in stack.arrangedSubviews) {
        CGFloat childWidth = NaturalWidth(child);
        width = row ? width + childWidth + (width ? stack.spacing : 0) : MAX(width, childWidth);
    }
    return width + insets.left + insets.right;
}

static CGSize Measure(BurinView *slot, CGFloat width, BOOL place) {
    if ([slot isKindOfClass:BurinFlow.class])
        return [(BurinFlow *)slot measureWidth:width height:0 place:NO];
    CGRect previous = slot.frame;
#if TARGET_OS_IOS
    // A native stack can contain a wrapping flow with its own height
    // constraint. Update it at this width before measuring the stack.
    if (width > 0) {
        if (slot.bounds.size.width != width) {
            CGRect frame = previous;
            frame.size.width = width;
            slot.frame = frame;
        } else {
            // A child can wrap and change the stack's required height
            // without changing the stack's own width.
            [slot setNeedsLayout];
        }
        [slot layoutIfNeeded];
    }
    CGSize size = [slot systemLayoutSizeFittingSize:CGSizeMake(MAX(0, width), 0)
            withHorizontalFittingPriority:width > 0 ? UILayoutPriorityRequired : UILayoutPriorityFittingSizeLevel
            verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
#else
    NSSize size = slot.fittingSize;
    // An AppKit wrapping label only knows its line count at a concrete width.
    if (width > 0 && slot.frame.size.width != width) {
        [slot setFrameSize:NSMakeSize(width, size.height)];
        [slot layoutSubtreeIfNeeded];
        size = slot.fittingSize;
    }
#endif
    // A parent with an unchanged frame may skip layout. Restore both
    // the stack and the controls it laid out at the temporary width.
    if (!place && width > 0 && !CGRectEqualToRect(slot.frame, previous)) {
        slot.frame = previous;
#if TARGET_OS_IOS
        [slot layoutIfNeeded];
#else
        [slot layoutSubtreeIfNeeded];
#endif
    }
    if (!width) size.width = MAX(size.width, NaturalWidth(slot));
    return size;
}

- (void)alignFrom:(NSUInteger)first to:(NSUInteger)end height:(CGFloat)height {
    for (NSUInteger i = first; i < end; ++i) {
        CGRect frame = _slots[i].frame;
        CGFloat slack = height - frame.size.height;
        frame.origin.y += _lineAlignment == 1 ? slack / 2 : slack;
        _slots[i].frame = frame;
    }
}

// A zero-width slot still paints its native content, and a nested flow
// keeps the frames it placed last. Hide slots while the group has no room,
// then show only those this group hid.
- (void)suppress:(BOOL)suppress {
    if (suppress == (_suppressed != nil)) return;
    if (!suppress) {
        for (BurinView *slot in _suppressed) slot.hidden = NO;
        _suppressed = nil;
        return;
    }
    _suppressed = [NSMutableArray array];
    for (BurinView *slot in _slots) {
        if (slot.hidden) continue;
        slot.hidden = YES;
        [_suppressed addObject:slot];
    }
}

- (CGSize)measureWidth:(CGFloat)width height:(CGFloat)height place:(BOOL)place {
    // Rows first ask for natural widths, then for heights at the chosen
    // widths. Share both results only within that walk of the subtree.
    // A control can change between queries even before layout runs.
    BurinViewport *viewport = _viewport;
    NSObject *pass = viewport.sizingPass;
    BOOL reuse = pass && !place && !height;
    if (reuse && !width && _naturalPass == pass) return _natural;
    if (reuse && width > 0 && _fitPass == pass && _fit.width == width) return _fit;
    if (!pass) viewport.sizingPass = [NSObject new];
    BOOL previous = _measuring;
    _measuring = YES;
    @try {
        CGSize size = [self fitWidth:width height:height place:place];
        if (reuse && !width) {
            _natural = size;
            _naturalPass = pass;
        } else if (reuse && width > 0) {
            _fit = size;
            _fitPass = pass;
        }
        return size;
    } @finally {
        _measuring = previous;
        if (!pass) viewport.sizingPass = nil;
    }
}

- (CGSize)fitWidth:(CGFloat)width height:(CGFloat)height place:(BOOL)place {
    NSUInteger count = _slots.count;
    CGFloat gap = count ? _gap * (count - 1) : 0;
    BOOL collapsed = _viewport.bounds.size.width < _layout.collapse_below;
    BOOL row = _row && !collapsed;
    if (!collapsed && !height) height = _layout.viewport ? _viewport.bounds.size.height : _layout.height;
    CGFloat inner = MAX(0, width - 2 * _padding);
    CGFloat main = row ? width : height;
    const BurinLayout *tracks = _tracks.bytes;
    BOOL tracked = count && tracks[0].tracked && !collapsed;
    BOOL wrap = row && !tracked && !_scroll;
    NSMutableData *scratch = [NSMutableData dataWithLength:sizeof(float) * count];
    float *sizes = scratch.mutableBytes;
    CGFloat naturalWidth = 0;
    for (NSUInteger i = 0; i < count; ++i) {
        if (tracked && main > 0 && (tracks[i].fixed || tracks[i].weight)) continue;
        CGSize size = Measure(_slots[i], row ? 0 : inner, place);
        // Do not let a fractional title width round down in the float
        // track buffer and force a nested line to wrap at its own width.
        if (wrap && !_layout.arranged) size.width = ceil(size.width);
        naturalWidth = row ? naturalWidth + size.width : MAX(naturalWidth, size.width);
        sizes[i] = row ? size.width : size.height;
    }
    if (tracked) {
        CGFloat available = main > 0 ? MAX(0, main - 2 * _padding - gap) : -1;
        burin_ui_distribute(tracks, sizes, (uint32_t)count, available);
    }
    // The editor itself has no intrinsic width. Account for its insets
    // as well as its label, then let fields share the room left by links.
    // On overflow a field gets its own line at the full available width.
    if (wrap && _fieldInsets.count) {
        for (NSNumber *key in _fieldInsets) {
            CGFloat inset = _fieldInsets[key].doubleValue;
            sizes[key.unsignedIntegerValue] += inset;
            naturalWidth += inset;
        }
        if (inner) {
            CGFloat spare = inner - naturalWidth - gap;
            for (NSNumber *key in _fieldInsets) {
                NSUInteger i = key.unsignedIntegerValue;
                sizes[i] = spare < 0 ? inner : sizes[i] + floor(spare / _fieldInsets.count);
            }
        }
    }
    // A zero width requests the natural size. A positive width can
    // leave no content space after padding. Stack those slots in bounds.
    BOOL empty = width > 0 && inner == 0;
    CGFloat leading = empty ? width / 2 : _padding;
    if (place) [self suppress:empty && (wrap || !row)];
#if TARGET_OS_IOS
    // Match the native stack's leading edge on every wrapped line.
    BOOL mirror = place && wrap && !_layout.arranged &&
        self.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
#else
    BOOL mirror = NO;
#endif
    NSUInteger first = 0;
    CGFloat lineWidth = 0, lineHeight = 0, lineTop = _padding;
    CGFloat cross = 0, extent = gap + 2 * _padding;
    for (NSUInteger i = 0; i < count; ++i) {
        extent += sizes[i];
        if (wrap) {
            CGFloat itemWidth = width > 0 ? MIN(inner, sizes[i]) : sizes[i];
            if ((empty && i > first) || (inner && lineWidth && lineWidth + _gap + itemWidth > inner)) {
                if (place && _lineAlignment) [self alignFrom:first to:i height:lineHeight];
                first = i;
                lineTop += lineHeight + _gap;
                lineHeight = lineWidth = 0;
            }
            BurinView *slot = _slots[i];
            // Native labels need a positive width to reflow. Keep the
            // same line height as at the first point of available space.
            CGFloat itemHeight = Measure(slot, empty ? 1 : itemWidth, place).height;
            if (lineWidth) lineWidth += _gap;
            CGFloat x = leading + lineWidth;
            if (place) slot.frame = CGRectMake(mirror ? width - x - itemWidth : x, lineTop, itemWidth, itemHeight);
            lineWidth += itemWidth;
            lineHeight = MAX(lineHeight, itemHeight);
            cross = lineTop - _padding + lineHeight;
        } else if (row && (!height || _scroll)) {
            cross = MAX(cross, Measure(_slots[i], sizes[i], place).height);
        }
    }
    if (wrap && place && _lineAlignment) [self alignFrom:first to:count height:lineHeight];
    CGFloat content = row ? cross + 2 * _padding : extent;
    if (!height) height = MAX(_minHeight, content);
    if (!width) width = row ? extent : naturalWidth + 2 * _padding;
    if (place) {
        if (_scroll) {
            _scroll.frame = CGRectMake(0, 0, width, height);
            CGSize document = CGSizeMake(row ? MAX(width, extent) : width, MAX(height, content));
            _document.frame = (CGRect){ .size = document };
#if TARGET_OS_IOS
            _scroll.contentSize = document;
            CGSize visible = _scroll.bounds.size;
#else
            CGSize visible = _scroll.contentSize;
            inner = MAX(0, visible.width - 2 * _padding);
#endif
            if (_restore && visible.width > 0 && visible.height > 0) {
                CGPoint point;
                [_restore getValue:&point size:sizeof(point)];
                point.x = MIN(MAX(0, point.x), MAX(0, document.width - visible.width));
                point.y = MIN(MAX(0, point.y), MAX(0, document.height - visible.height));
#if TARGET_OS_IOS
                _scroll.contentOffset = point;
#else
                [_scroll.contentView scrollToPoint:point];
                [_scroll reflectScrolledClipView:_scroll.contentView];
#endif
                _restore = nil;
            }
        }
        CGFloat rowHeight = MAX(0, height - 2 * _padding);
        if (_scroll && row) rowHeight = MAX(rowHeight, cross);
        CGFloat cursor = _padding;
        for (NSUInteger i = 0; !wrap && i < count; ++i) {
            _slots[i].frame = row ? CGRectMake(cursor, _padding, sizes[i], rowHeight)
                                  : CGRectMake(_padding, cursor, inner, sizes[i]);
            cursor += sizes[i] + _gap;
        }
    }
    return CGSizeMake(width, height);
}

- (CGSize)intrinsicContentSize {
    // Fitting a native stack can ask for this flow's height again while
    // its slots have temporary frames. Let the outer query finish the fit.
    if (_measuring) return CGSizeMake(-1, self.bounds.size.height);
    CGFloat width = self.bounds.size.width;
    CGFloat height = [self measureWidth:width height:0 place:NO].height;
    // A stack holds the fitted height in a constraint. A text edit can
    // change that fit without resizing the viewport or the row. Refresh
    // the constraint in layout, never while answering a sizing query.
    if (_height && width > 0 && width == _lastWidth && height != _height.constant) {
        _lastWidth = 0;
#if TARGET_OS_IOS
        [self setNeedsLayout];
#else
        self.needsLayout = YES;
#endif
    }
    return CGSizeMake(-1, height);
}

#if TARGET_OS_IOS
// Setting an explicit reading direction on the row changes neither
// its bounds nor its inherited traits. Reposition its slots as well.
- (void)setSemanticContentAttribute:(UISemanticContentAttribute)attribute {
    [super setSemanticContentAttribute:attribute];
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
#else
- (BOOL)isFlipped { return YES; }
- (void)setFrameSize:(NSSize)size {
    BOOL changed = !NSEqualSizes(self.frame.size, size);
    [super setFrameSize:size];
    if (changed) self.needsLayout = YES;
}
- (void)layout {
    [super layout];
#endif
    CGSize size = self.bounds.size;
    if (!size.width) {
        [self suppress:YES];
        return;
    }
    CGSize key = _viewport.bounds.size;
    if (!CGSizeEqualToSize(key, _lastBounds) || _lastWidth != size.width) {
        _lastWidth = size.width;
        _lastBounds = key;
        if (![self.superview isKindOfClass:BurinFlow.class] && !self.translatesAutoresizingMaskIntoConstraints) {
            CGFloat natural = [self measureWidth:size.width height:0 place:NO].height;
            if (!_height) {
                _height = [self.heightAnchor constraintEqualToConstant:natural];
                _height.priority = 999;
                _height.active = YES;
            } else _height.constant = natural;
        }
        [self invalidateIntrinsicContentSize];
    }
    [self measureWidth:size.width height:size.height place:YES];
}
@end
