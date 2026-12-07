/*
 * Burin iOS CoreText Reference Text Measurer
 *
 * Implements BurinMeasureTextFn using CoreText CTFramesetterSuggestFrameSizeWithConstraints
 * and UIFont systemFontOfSize:weight: so Tier 1 multi-line UILabel cards match Burin's
 * LayoutArena rects with zero vertical clipping across 1x/2x/3x and compact/tablet widths.
 */

#include "burin_ios_text_measure.h"
#include <math.h>

#if defined(__APPLE__) && defined(__OBJC__)
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreText/CoreText.h>
#endif
#endif

static int burin_ios_tm_is_finite(float v) {
    return !isnan(v) && !isinf(v);
}

int32_t burin_ios_measure_text_coretext(
    void          *user_data,
    const uint8_t *text_ptr,
    uint32_t       text_len,
    float          max_width_pt,
    float          font_size_pt,
    uint8_t        weight,
    float         *out_width_pt,
    float         *out_height_pt
) {
    (void)user_data;
    if (!out_width_pt || !out_height_pt) return -1;
    if (text_len > 0U && !text_ptr) return -1;
    if (!burin_ios_tm_is_finite(font_size_pt) || font_size_pt <= 0.0f) return -2;
    if (!burin_ios_tm_is_finite(max_width_pt) || max_width_pt < 0.0f) return -2;
    if (text_len == 0U) {
        *out_width_pt  = 0.0f;
        *out_height_pt = 0.0f;
        return 0;
    }
#if defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE
    @autoreleasepool {
        NSString *str = [[NSString alloc] initWithBytes:text_ptr
                                                 length:(NSUInteger)text_len
                                               encoding:NSUTF8StringEncoding];
        if (!str) return -2;

        UIFontWeight uiWeight = UIFontWeightRegular;
        if (weight == 1U) {
            uiWeight = UIFontWeightMedium;
        } else if (weight == 2U) {
            uiWeight = UIFontWeightSemibold;
        } else if (weight >= 3U) {
            uiWeight = UIFontWeightBold;
        }
        UIFont *font = [UIFont systemFontOfSize:(CGFloat)font_size_pt weight:uiWeight];
        if (!font) return -2;

        NSDictionary *attrs = @{ NSFontAttributeName: font };
        NSAttributedString *attrStr = [[NSAttributedString alloc] initWithString:str attributes:attrs];
        CTFramesetterRef framesetter = CTFramesetterCreateWithAttributedString((CFAttributedStringRef)attrStr);
        if (!framesetter) return -2;

        CGFloat constraintW = (max_width_pt > 0.0f) ? (CGFloat)max_width_pt : (CGFloat)1e7;
        CGSize suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRangeMake(0, 0),
            NULL,
            CGSizeMake(constraintW, (CGFloat)1e7),
            NULL
        );
        CFRelease(framesetter);

        float w = ceilf((float)suggested.width);
        float h = ceilf((float)suggested.height);
        if (!burin_ios_tm_is_finite(w) || !burin_ios_tm_is_finite(h) || w < 0.0f || h < 0.0f) {
            return -2;
        }
        *out_width_pt  = w;
        *out_height_pt = h;
        return 0;
    }
#else
    (void)weight;
    return -2;
#endif
}

int32_t burin_ios_register_coretext_measurer(BurinMobileHandle *mobile) {
    if (!mobile) return -1;
    return burin_mobile_set_text_measurer(mobile, burin_ios_measure_text_coretext, NULL);
}

int32_t burin_ios_session_register_coretext_measurer(BurinIOSSession *session) {
    BurinMobileHandle *mobile = burin_ios_session_mobile(session);
    if (!mobile) return -1;
    return burin_ios_register_coretext_measurer(mobile);
}
