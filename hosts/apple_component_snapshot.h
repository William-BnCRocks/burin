// ABI strings expire at the next projection. Own the semantic values and split
// out the single top-level page so navigation need not detach sibling controls.
#import <Foundation/Foundation.h>
#include "burin_components.h"

static NSString *String(const char *s) {
    return s ? [NSString stringWithUTF8String:s] : @"";
}

@interface BurinSnapshot : NSObject
@property(nonatomic, readonly) NSRange pageRange;
- (instancetype)initWithItems:(const BurinElement *)items count:(uint32_t)count;
- (void)commit:(NSString *)text forField:(uint32_t)field;
- (BOOL)matchesShell:(BurinSnapshot *)other;
- (BOOL)matchesPage:(BurinSnapshot *)other;
@end

@implementation BurinSnapshot {
    NSArray *_shell, *_page;
    NSMutableDictionary<NSNumber *, NSString *> *_shellValues, *_pageValues;
}

- (instancetype)initWithItems:(const BurinElement *)items count:(uint32_t)count {
    if (!(self = [super init])) return nil;
    _shellValues = [NSMutableDictionary dictionary];
    _pageValues = [NSMutableDictionary dictionary];
    NSMutableArray *shell = [NSMutableArray array];
    NSMutableArray *page = [NSMutableArray array];
    NSMutableArray *target = shell;
    unsigned depth = 0, pages = 0;
    for (uint32_t i = 0; i < count; ++i) {
        BurinElement e = items[i];
        if (e.role == BURIN_PAGE) ++pages;
        if (e.role == BURIN_PAGE && depth == 1) {
            _pageRange.location = i;
            [shell addObject:NSNull.null];
            target = page;
        }
        NSString *value = String(e.value);
        if (e.role == BURIN_TEXTAREA) {
            NSMutableDictionary *values = target == page ? _pageValues : _shellValues;
            values[@(e.id)] = value;
            value = @"";
        }
        [target addObject:@[@(e.role), @(e.id), String(e.text), value,
            @(e.foreground), @(e.background), @(e.border), @(e.font_size), @(e.weight),
            @(e.padding), @(e.gap), @(e.radius), @(e.border_width), @(e.min_height), @(e.align)]];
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
    if (pages != 1) _pageRange = NSMakeRange(0, 0);
    _shell = shell;
    _page = page;
    return self;
}

// Never compare marked text or rejected drafts with committed model text.
- (void)commit:(NSString *)text forField:(uint32_t)field {
    NSMutableDictionary *values = _pageValues[@(field)] ? _pageValues : _shellValues;
    values[@(field)] = [text copy];
}

- (BOOL)matchesShell:(BurinSnapshot *)other {
    return [_shell isEqual:other->_shell] && [_shellValues isEqual:other->_shellValues];
}

- (BOOL)matchesPage:(BurinSnapshot *)other {
    return [_page isEqual:other->_page] && [_pageValues isEqual:other->_pageValues];
}
@end
