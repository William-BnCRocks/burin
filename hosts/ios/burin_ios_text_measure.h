#ifndef BURIN_IOS_TEXT_MEASURE_H
#define BURIN_IOS_TEXT_MEASURE_H

#include "../../include/burin_mobile.h"
#include "burin_ios_host.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Reference iOS CoreText text measurement callback (CTFramesetterSuggestFrameSizeWithConstraints).
 * Compatible with BurinMeasureTextFn; returns 0 on iOS/ObjC and -2 on non-Apple C11 host tests
 * so callers transparently fall back to Burin's deterministic default metrics. */
int32_t burin_ios_measure_text_coretext(
    void          *user_data,
    const uint8_t *text_ptr,
    uint32_t       text_len,
    float          max_width_pt,
    float          font_size_pt,
    uint8_t        weight,
    float         *out_width_pt,
    float         *out_height_pt
);

/* Registers burin_ios_measure_text_coretext on a BurinMobileHandle. */
int32_t burin_ios_register_coretext_measurer(BurinMobileHandle *mobile);

/* Registers burin_ios_measure_text_coretext on a BurinIOSSession's owned BurinMobileHandle. */
int32_t burin_ios_session_register_coretext_measurer(BurinIOSSession *session);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_IOS_TEXT_MEASURE_H */
