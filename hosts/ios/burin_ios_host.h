#ifndef BURIN_IOS_HOST_H
#define BURIN_IOS_HOST_H

#include "../../include/burin_mobile.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct BurinIOSSession BurinIOSSession;

/* Per-view session lifecycle API (allows multiple independent BurinIOSMetalView instances). */
/* Framebuffer allocation caps for iOS / iPadOS surfaces. */
#define BURIN_IOS_MAX_PHYSICAL_DIM      8192U
#define BURIN_IOS_MAX_FRAMEBUFFER_BYTES (64U * 1024U * 1024U)

/* Validates scaled physical dimensions and total RGBA8 byte cost against iOS caps.
 * Returns 0 on success and populates non-NULL output pointers, or -1 if out of budget. */
int burin_ios_validate_framebuffer_budget(
    uint32_t  logical_w,
    uint32_t  logical_h,
    float     scale_factor,
    uint32_t *out_pw,
    uint32_t *out_ph,
    size_t   *out_bytes
);

BurinIOSSession *burin_ios_session_create(
    const BurinMobileConfig    *cfg,
    const BurinMobileCallbacks *cb
);
void burin_ios_session_destroy(BurinIOSSession *session);
void burin_ios_session_set_callbacks(
    BurinIOSSession            *session,
    const BurinMobileCallbacks *cb,
    void                       *user_data
);
int  burin_ios_session_resize(
    BurinIOSSession *session,
    uint32_t         width,
    uint32_t         height,
    float            scale_factor,
    uint8_t          orientation
);
int  burin_ios_session_step_frame(BurinIOSSession *session, uint64_t dt_ns);
int  burin_ios_session_inject_touch(BurinIOSSession *session, const BurinTouchPoint *touch);
int  burin_ios_session_inject_pinch(BurinIOSSession *session, const BurinPinchGesture *pinch);
int  burin_ios_session_inject_pan(BurinIOSSession *session, const BurinPanGesture *pan);
void burin_ios_session_set_safe_area_insets(
    BurinIOSSession *session,
    float            top,
    float            right,
    float            bottom,
    float            left,
    uint8_t          orientation,
    float            scale_factor
);
void burin_ios_session_set_keyboard_inset(
    BurinIOSSession *session,
    float            bottom_inset_pt,
    uint8_t          visible
);
void burin_ios_session_set_ime_preedit(
    BurinIOSSession *session,
    const uint8_t   *utf8,
    uint32_t         len,
    uint32_t         cursor_offset
);
void burin_ios_session_set_ime_commit(
    BurinIOSSession *session,
    const uint8_t   *utf8,
    uint32_t         len
);
void burin_ios_session_delete_committed_ime(
    BurinIOSSession *session,
    uint32_t         before_count,
    uint8_t          is_code_points
);
void burin_ios_session_set_lifecycle(BurinIOSSession *session, uint8_t lifecycle_state);
void burin_ios_session_set_ime_caret(BurinIOSSession *session, float x, float y, float w, float h);
void burin_ios_session_get_usable_viewport(
    const BurinIOSSession *session,
    float                 *out_x,
    float                 *out_y,
    float                 *out_w,
    float                 *out_h
);
const uint8_t *burin_ios_session_framebuffer_bgra(
    const BurinIOSSession *session,
    uint32_t              *out_w,
    uint32_t              *out_h,
    size_t                *out_cap
);
const BurinMobileRuntime *burin_ios_session_runtime_state(const BurinIOSSession *session);
int  burin_ios_session_set_gpu_mode(BurinIOSSession *session, uint8_t enabled);
uint8_t burin_ios_session_is_gpu_mode(const BurinIOSSession *session);
const BurinInstance *burin_ios_session_instances(
    const BurinIOSSession *session,
    uint32_t              *out_count
);
BurinAtlasHandle  *burin_ios_session_atlas(BurinIOSSession *session);
BurinMobileHandle *burin_ios_session_mobile(BurinIOSSession *session);
int  burin_ios_session_load_ttf(
    BurinIOSSession *session,
    uint8_t          weight,
    const uint8_t   *ttf_bytes,
    uint32_t         ttf_len
);
/* Loads available iOS system proportional TTF faces into the supplied GlyphAtlas.
 * Returns 0 if at least one weight loaded, -1 on null atlas, -2 if no compatible TTF found. */
int  burin_ios_load_system_fonts(BurinAtlasHandle *atlas);

/* Default single-host C shim API (backed by a default BurinIOSSession). */
int      burin_ios_host_init(const BurinMobileConfig *cfg, const BurinMobileCallbacks *cb);
void     burin_ios_host_set_default_callbacks(const BurinMobileCallbacks *cb, void *user_data);
void     burin_ios_host_shutdown(void);
int      burin_ios_host_resize(uint32_t width, uint32_t height, float scale_factor, uint8_t orientation);
int      burin_ios_host_step_frame(uint64_t dt_ns);
int      burin_ios_host_inject_touch(const BurinTouchPoint *touch);
int      burin_ios_host_inject_pinch(const BurinPinchGesture *pinch);
int      burin_ios_host_inject_pan(const BurinPanGesture *pan);
void     burin_ios_host_set_safe_area_insets(float top, float right, float bottom, float left, uint8_t orientation, float scale_factor);
void     burin_ios_host_set_keyboard_inset(float bottom_inset_pt, uint8_t visible);
void     burin_ios_host_set_ime_preedit(const uint8_t *utf8, uint32_t len, uint32_t cursor_offset);
void     burin_ios_host_set_ime_commit(const uint8_t *utf8, uint32_t len);
void     burin_ios_host_delete_committed_ime(uint32_t before_count, uint8_t is_code_points);
void     burin_ios_host_set_lifecycle(uint8_t lifecycle_state);
void     burin_ios_host_set_ime_caret(float x, float y, float w, float h);
int      burin_ios_host_set_clipboard_utf8(const uint8_t *utf8, uint32_t len);
uint32_t burin_ios_host_get_clipboard_utf8(uint8_t *out_buf, uint32_t cap);
void     burin_ios_host_get_usable_viewport(float *out_x, float *out_y, float *out_w, float *out_h);
const BurinMobileRuntime *burin_ios_host_runtime_state(void);
int      burin_ios_host_set_gpu_mode(uint8_t enabled);
const BurinInstance *burin_ios_host_instances(uint32_t *out_count);
BurinAtlasHandle    *burin_ios_host_atlas(void);
int      burin_ios_host_load_ttf(uint8_t weight, const uint8_t *ttf_bytes, uint32_t ttf_len);
int      burin_ios_host_load_system_fonts(void);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_IOS_HOST_H */
