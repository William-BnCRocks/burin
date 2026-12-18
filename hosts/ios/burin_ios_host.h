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
/* Continuous by default. Opt in only when the producer can identify changes.
 * Call on the session's owning thread (main thread for an attached Metal view).
 * Host input, viewport and lifecycle changes invalidate automatically. Request a
 * frame after external mutations (including direct kernel/atlas access), or from
 * on_frame while animating until the final settled frame. Requests coalesce.
 * An idle step returns zero without discarding the last framebuffer/draw list.
 * needs_frame distinguishes idle from a new frame with zero instances. */
void burin_ios_session_set_render_on_demand(BurinIOSSession *session, uint8_t enabled);
void burin_ios_session_request_frame(BurinIOSSession *session);
int  burin_ios_session_needs_frame(const BurinIOSSession *session);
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
/* Borrows a caller-owned image atlas sampled by BURIN_INSTANCE_KIND_IMAGE instances (NULL unbinds).
 * Keep it alive until unbound or the session is destroyed or re-initialized (both unbind), and
 * mutate it only on the session (main) thread between frames. Binding requests a frame; in
 * render-on-demand mode call burin_ios_session_request_frame after mutating a bound atlas. The host
 * copies it per frame-ring slot into RGBA8Unorm textures and never destroys it, so the caller may
 * destroy it once unbound. Returns 0, or -1 on an invalid session. */
int  burin_ios_session_set_image_atlas(BurinIOSSession *session, const BurinImageAtlasHandle *images);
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

/* Portable iOS accessibility trait flags mapped to UIAccessibilityTraits on UIKit. */
#define BURIN_IOS_A11Y_TRAIT_BUTTON      (1U << 0)
#define BURIN_IOS_A11Y_TRAIT_SELECTED    (1U << 1)
#define BURIN_IOS_A11Y_TRAIT_NOT_ENABLED (1U << 2)

BurinActionSurfaceHandle *burin_ios_session_action_surface(BurinIOSSession *session);
int  burin_ios_session_publish_actions(
    BurinIOSSession       *session,
    const BurinActionDesc *actions,
    size_t                 action_count
);
int  burin_ios_session_poll_action(
    BurinIOSSession  *session,
    BurinActionEvent *out_event
);
/* Formats stable accessibility identifier "burin.node.<action_id>" into out_buf.
 * Returns written length (>0) on success, or -1 if action_id == 0 or out_cap is too small. */
int  burin_ios_a11y_format_identifier(uint32_t action_id, char *out_buf, size_t out_cap);
/* Projects a logical ActionSurface item rect into iOS view-space points clamped to [0..view_w, 0..view_h].
 * Returns 0 if the projected rect has positive area, or -1 if invalid or clipped off-screen. */
int  burin_ios_a11y_project_rect(
    const BurinActionItem *item,
    uint32_t               logical_w,
    uint32_t               logical_h,
    float                  view_w,
    float                  view_h,
    float                 *out_x,
    float                 *out_y,
    float                 *out_w,
    float                 *out_h
);
/* Computes portable BURIN_IOS_A11Y_TRAIT_* bitmask for a projected ActionSurface item. */
uint32_t burin_ios_a11y_trait_flags(const BurinActionItem *item);
/* Deterministic 64-bit content hash over ActionSurface metadata, rects, labels, and logical dims. */
uint64_t burin_ios_a11y_content_hash(const BurinIOSSession *session);
/* Validates generation match and invokes action_id via assistive source (2).
 * Returns 1 if invoked, 0 if stale/disabled/not found, or -1 on invalid session/argument. */
int  burin_ios_a11y_activate(
    BurinIOSSession *session,
    uint32_t         action_id,
    uint64_t         expected_generation
);
/* Validates generation match and focuses action_id (0 clears focus).
 * Returns 1 if focused, 0 if stale/disabled/not found/cleared, or -1 on invalid session. */
int  burin_ios_a11y_focus(
    BurinIOSSession *session,
    uint32_t         action_id,
    uint64_t         expected_generation
);

int  burin_ios_session_replay_command_log(
    BurinIOSSession *s,
    const uint8_t   *wire_bytes,
    size_t           wire_len,
    uint32_t        *out_commands_applied,
    uint32_t        *out_frames_ticked,
    uint64_t        *out_state_hash
);

/* Default single-host C shim API (backed by a default BurinIOSSession). */
int      burin_ios_host_init(const BurinMobileConfig *cfg, const BurinMobileCallbacks *cb);
void     burin_ios_host_set_default_callbacks(const BurinMobileCallbacks *cb, void *user_data);
void     burin_ios_host_shutdown(void);
int      burin_ios_host_resize(uint32_t width, uint32_t height, float scale_factor, uint8_t orientation);
void     burin_ios_host_set_render_on_demand(uint8_t enabled);
void     burin_ios_host_request_frame(void);
int      burin_ios_host_needs_frame(void);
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
int      burin_ios_host_set_image_atlas(const BurinImageAtlasHandle *images);
int      burin_ios_host_load_ttf(uint8_t weight, const uint8_t *ttf_bytes, uint32_t ttf_len);
int      burin_ios_host_load_system_fonts(void);
BurinActionSurfaceHandle *burin_ios_host_action_surface(void);
int      burin_ios_host_publish_actions(const BurinActionDesc *actions, size_t action_count);
int      burin_ios_host_poll_action(BurinActionEvent *out_event);
int      burin_ios_host_replay_command_log(
    const uint8_t *wire_bytes,
    size_t         wire_len,
    uint32_t      *out_commands_applied,
    uint32_t      *out_frames_ticked,
    uint64_t      *out_state_hash
);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_IOS_HOST_H */
