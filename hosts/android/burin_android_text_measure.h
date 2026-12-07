#ifndef BURIN_ANDROID_TEXT_MEASURE_H
#define BURIN_ANDROID_TEXT_MEASURE_H

#include "../../include/burin_mobile.h"
#include "burin_android_host.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Registers/invokes a BurinMeasureTextFn on a BurinMobileHandle. */
int32_t burin_android_register_text_measurer(
    BurinMobileHandle *mobile,
    BurinMeasureTextFn callback,
    void              *user_data
);

int32_t burin_android_measure_text(
    const BurinMobileHandle *mobile,
    const uint8_t           *text_ptr,
    uint32_t                 text_len,
    float                    max_width_pt,
    float                    font_size_pt,
    uint8_t                  weight,
    float                   *out_width_pt,
    float                   *out_height_pt
);

/* Session-typed wrappers forwarding safely to burin_android_session_mobile(session). */
int32_t burin_android_session_register_text_measurer(
    BurinAndroidSession *session,
    BurinMeasureTextFn   callback,
    void                *user_data
);

int32_t burin_android_session_measure_text(
    BurinAndroidSession *session,
    const uint8_t       *text_ptr,
    uint32_t             text_len,
    float                max_width_pt,
    float                font_size_pt,
    uint8_t              weight,
    float               *out_width_pt,
    float               *out_height_pt
);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_ANDROID_TEXT_MEASURE_H */
