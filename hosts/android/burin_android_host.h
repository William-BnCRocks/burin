#ifndef BURIN_ANDROID_HOST_H
#define BURIN_ANDROID_HOST_H

#include "../../include/burin_mobile.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct BurinAndroidSession BurinAndroidSession;

/* CPU backing store only. Runtime dimensions, on_frame width/height and input
 * stay logical in both modes. By default on_frame rows are logical (width * 4
 * bytes). Opted-in callback rows and the copy_argb8888/framebuffer_rgba output
 * (in both modes) are physical: each logical dimension times scale, rounded to
 * the nearest pixel. Example: 40x20 at 2x passes 40x20 to on_frame and copies
 * 80x40; default rows are 40 pixels, opted-in rows 80. */
#define BURIN_ANDROID_MAX_PHYSICAL_DIM 8192U
#define BURIN_ANDROID_MAX_FRAMEBUFFER_BYTES (64U * 1024U * 1024U)

/* Per-view session lifecycle API (survives SurfaceView surface recreation). */
BurinAndroidSession *burin_android_session_create(
    const BurinMobileConfig    *cfg,
    const BurinMobileCallbacks *cb
);
void burin_android_session_destroy(BurinAndroidSession *session);
/* Replaces the callback table and user data together and resets physical
 * callback opt-in to the default logical layout, even when a new logical
 * writer cannot fit the current viewport. In that case input stays active and
 * step_frame returns -2 until resize, physical opt-in or a renderer change. */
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
/* Borrows a caller-owned image atlas sampled by BURIN_INSTANCE_KIND_IMAGE instances (NULL unbinds).
 * Keep it alive until unbound or the session is destroyed or re-initialized (both unbind), and
 * mutate it only on the session thread between frames; the next step repaints on any bind, unbind,
 * or generation change, even with unchanged instances. The host copies texels before GPU use and
 * never destroys it, so the caller may destroy it once unbound. Returns 0, or -1 on an invalid
 * session. */
int     burin_android_session_set_image_atlas(
    BurinAndroidSession         *session,
    const BurinImageAtlasHandle *images
);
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

/* Android AccessibilityNodeInfo action constants mirrored for portable C11 validation. */
#define BURIN_ANDROID_A11Y_ACTION_FOCUS               1
#define BURIN_ANDROID_A11Y_ACTION_CLEAR_FOCUS         2
#define BURIN_ANDROID_A11Y_ACTION_CLICK               16
#define BURIN_ANDROID_A11Y_ACTION_ACCESSIBILITY_FOCUS       64
#define BURIN_ANDROID_A11Y_ACTION_CLEAR_ACCESSIBILITY_FOCUS 128
#define BURIN_ANDROID_A11Y_ACTION_SET_TEXT                  0x200000

BurinActionSurfaceHandle *burin_android_session_action_surface(BurinAndroidSession *session);
int  burin_android_session_publish_actions(
    BurinAndroidSession   *session,
    const BurinActionDesc *actions,
    size_t                 action_count
);
int  burin_android_session_poll_action(
    BurinAndroidSession *session,
    BurinActionEvent    *out_event
);
/* Formats stable Android viewIdResourceName "burin.node.<action_id>" into out_buf.
 * Returns written length (>0) on success, or -1 if action_id == 0 or out_cap is too small. */
int  burin_android_a11y_format_id(uint32_t action_id, char *out_buf, size_t out_cap);
/* Projects a logical ActionSurface item rect into Android view-space pixel bounds clamped to [0..view_px_w, 0..view_px_h].
 * Returns 0 if the projected rect has positive area, or -1 if invalid or clipped off-screen. */
int  burin_android_a11y_project_rect(
    const BurinActionItem *item,
    uint32_t               logical_w,
    uint32_t               logical_h,
    int32_t                view_px_w,
    int32_t                view_px_h,
    int32_t               *out_left,
    int32_t               *out_top,
    int32_t               *out_right,
    int32_t               *out_bottom
);
/* Validates generation match and dispatches an Android AccessibilityNodeInfo action.
 * Returns 1 if handled, 0 if stale/disabled/not found/unsupported, or -1 on invalid session. */
int  burin_android_a11y_perform_action(
    BurinAndroidSession *session,
    uint32_t             action_id,
    int32_t              android_action,
    uint64_t             expected_generation,
    const uint8_t       *text_utf8,
    uint32_t             text_len
);
/* Deterministic 64-bit content hash over ActionSurface metadata, rects, labels, a11y focus, and logical dims. */
uint64_t burin_android_a11y_content_hash(const BurinAndroidSession *session);
/* Returns the currently accessibility-focused action_id (independent of input focus), or 0 if none. */
uint32_t burin_android_a11y_focused_action_id(const BurinAndroidSession *session);

/* A successful replay returns zero and writes the optional outputs. Wire validation
 * runs before dispatch. If a callback changes rendering mode, a later resize may
 * exceed the CPU framebuffer budget and fail during dispatch. Earlier callbacks
 * and state changes are not rolled back. */
/* Raw on_frame writers keep logical row stride by default. The host clears that
 * buffer before each callback and scales it to the physical display buffer.
 * Instance output is always rasterized at physical density.
 * Opt-in physical writers retain logical callback width/height, and obtain
 * their actual pixel row stride from framebuffer_dimensions. Every
 * burin_android_session_set_callbacks call clears opt-in, so callers must opt
 * in explicitly after installing the intended writer for it to persist.
 * Shared ABI unchanged. */
int burin_android_session_set_physical_callback_framebuffer(BurinAndroidSession *session, uint8_t enabled);
int burin_android_session_framebuffer_dimensions(const BurinAndroidSession *session, uint32_t *width, uint32_t *height);

int  burin_android_session_replay_command_log(
    BurinAndroidSession *s,
    const uint8_t       *wire_bytes,
    size_t               wire_len,
    uint32_t            *out_commands_applied,
    uint32_t            *out_frames_ticked,
    uint64_t            *out_state_hash
);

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
int               burin_android_host_set_image_atlas(const BurinImageAtlasHandle *images);
int               burin_android_host_load_ttf(uint8_t weight, const uint8_t *ttf_bytes, uint32_t ttf_len);
int               burin_android_host_load_system_fonts(void);
BurinActionSurfaceHandle *burin_android_host_action_surface(void);
int               burin_android_host_publish_actions(const BurinActionDesc *actions, size_t action_count);
int               burin_android_host_poll_action(BurinActionEvent *out_event);
int               burin_android_host_replay_command_log(
    const uint8_t *wire_bytes,
    size_t         wire_len,
    uint32_t      *out_commands_applied,
    uint32_t      *out_frames_ticked,
    uint64_t      *out_state_hash
);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_ANDROID_HOST_H */
