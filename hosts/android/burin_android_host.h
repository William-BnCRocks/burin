#ifndef BURIN_ANDROID_HOST_H
#define BURIN_ANDROID_HOST_H

#include "../../include/burin_mobile.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct BurinAndroidSession BurinAndroidSession;

/* Per-view session lifecycle API (survives SurfaceView surface recreation). */
BurinAndroidSession *burin_android_session_create(
    const BurinMobileConfig    *cfg,
    const BurinMobileCallbacks *cb
);
void burin_android_session_destroy(BurinAndroidSession *session);
void burin_android_session_set_callbacks(
    BurinAndroidSession        *session,
    const BurinMobileCallbacks *cb,
    void                       *user_data
);
int  burin_android_session_attach_surface(
    BurinAndroidSession *session,
    uint32_t             width,
    uint32_t             height,
    float                scale_factor
);
void burin_android_session_detach_surface(BurinAndroidSession *session);
int  burin_android_session_resize(
    BurinAndroidSession *session,
    uint32_t             width,
    uint32_t             height,
    float                scale_factor,
    uint8_t              orientation
);
int  burin_android_session_step_frame(BurinAndroidSession *session, uint64_t dt_ns);
int  burin_android_session_on_touch(
    BurinAndroidSession *session,
    uint32_t             touch_id,
    uint8_t              phase,
    uint8_t              is_primary,
    float                logical_x,
    float                logical_y,
    float                pressure,
    float                radius_px
);
int  burin_android_session_on_pinch(
    BurinAndroidSession *session,
    uint8_t              phase,
    float                focal_x,
    float                focal_y,
    float                scale,
    float                velocity
);
int  burin_android_session_on_pan(
    BurinAndroidSession *session,
    uint8_t              phase,
    uint8_t              finger_count,
    float                tx,
    float                ty,
    float                vx,
    float                vy
);
void burin_android_session_set_window_insets(
    BurinAndroidSession *session,
    float                safe_top,
    float                safe_right,
    float                safe_bottom,
    float                safe_left,
    float                ime_bottom,
    uint8_t              ime_visible
);
int  burin_android_session_on_ime_preedit(
    BurinAndroidSession *session,
    const uint8_t       *utf8,
    uint32_t             len,
    uint32_t             cursor_offset
);
int  burin_android_session_on_ime_commit(
    BurinAndroidSession *session,
    const uint8_t       *utf8,
    uint32_t             len
);
void burin_android_session_on_ime_delete(
    BurinAndroidSession *session,
    uint32_t             before_count,
    uint32_t             after_count,
    uint8_t              is_code_points
);
void burin_android_session_on_lifecycle(BurinAndroidSession *session, uint8_t lifecycle_state);
void burin_android_session_get_usable_viewport(
    const BurinAndroidSession *session,
    float                     *out_x,
    float                     *out_y,
    float                     *out_w,
    float                     *out_h
);
int  burin_android_session_copy_argb8888(
    const BurinAndroidSession *session,
    uint32_t                  *out_argb,
    uint32_t                   max_pixels,
    uint32_t                  *out_w,
    uint32_t                  *out_h
);
const uint8_t *burin_android_session_framebuffer_rgba(
    const BurinAndroidSession *session,
    uint32_t                  *out_byte_len
);
const BurinInstance *burin_android_session_instances(
    const BurinAndroidSession *session,
    uint32_t                  *out_count
);
const BurinMobileRuntime *burin_android_session_runtime_state(const BurinAndroidSession *session);
int     burin_android_session_set_gpu_mode(BurinAndroidSession *session, uint8_t enabled);
uint8_t burin_android_session_is_gpu_mode(const BurinAndroidSession *session);
BurinAtlasHandle  *burin_android_session_atlas(BurinAndroidSession *session);
BurinMobileHandle *burin_android_session_mobile(BurinAndroidSession *session);
int     burin_android_session_load_ttf(
    BurinAndroidSession *session,
    uint8_t              weight,
    const uint8_t       *ttf_bytes,
    uint32_t             ttf_len
);
/* Loads available Android system proportional TTF faces (Roboto / Noto / DroidSans) into atlas.
 * Returns 0 if at least one weight loaded, -1 on null atlas, -2 if no compatible TTF found. */
int     burin_android_load_system_fonts(BurinAtlasHandle *atlas);

/* Default single-host C shim API (backed by a default BurinAndroidSession). */
int      burin_android_host_init(const BurinMobileConfig *cfg, const BurinMobileCallbacks *cb);
void     burin_android_host_set_default_callbacks(const BurinMobileCallbacks *cb, void *user_data);
void     burin_android_host_shutdown(void);
int      burin_android_host_resize(uint32_t width, uint32_t height, float scale_factor, uint8_t orientation);
int      burin_android_host_step_frame(uint64_t dt_ns);
int      burin_android_host_on_touch(
    uint32_t touch_id,
    uint8_t  phase,
    uint8_t  is_primary,
    float    logical_x,
    float    logical_y,
    float    pressure,
    float    radius_px
);
int      burin_android_host_on_pinch(uint8_t phase, float focal_x, float focal_y, float scale, float velocity);
int      burin_android_host_on_pan(
    uint8_t phase,
    uint8_t finger_count,
    float   tx,
    float   ty,
    float   vx,
    float   vy
);
void     burin_android_host_set_window_insets(
    float   safe_top,
    float   safe_right,
    float   safe_bottom,
    float   safe_left,
    float   ime_bottom,
    uint8_t ime_visible
);
int      burin_android_host_on_ime_preedit(const uint8_t *utf8, uint32_t len, uint32_t cursor_offset);
int      burin_android_host_on_ime_commit(const uint8_t *utf8, uint32_t len);
void     burin_android_host_on_ime_delete(uint32_t before_count, uint32_t after_count, uint8_t is_code_points);
void     burin_android_host_on_lifecycle(uint8_t lifecycle_state);
void     burin_android_host_get_usable_viewport(float *out_x, float *out_y, float *out_w, float *out_h);
int      burin_android_host_copy_argb8888(uint32_t *out_argb, uint32_t max_pixels, uint32_t *out_w, uint32_t *out_h);
const uint8_t            *burin_android_host_framebuffer_rgba(uint32_t *out_byte_len);
const BurinInstance      *burin_android_host_instances(uint32_t *out_count);
const BurinMobileRuntime *burin_android_host_runtime_state(void);
int               burin_android_host_set_gpu_mode(uint8_t enabled);
BurinAtlasHandle *burin_android_host_atlas(void);
int               burin_android_host_load_ttf(uint8_t weight, const uint8_t *ttf_bytes, uint32_t ttf_len);
int               burin_android_host_load_system_fonts(void);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_ANDROID_HOST_H */
