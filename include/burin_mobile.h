#ifndef BURIN_MOBILE_H
#define BURIN_MOBILE_H

#include <stddef.h>
#include <stdint.h>
#include "burin.h"

#ifdef __cplusplus
extern "C" {
#endif

/* =========================================================================
 * Native Mobile C-ABI Contract (iOS UIKit/Metal & Android Kotlin/JNI/GLES3)
 * ========================================================================= */

#define BURIN_MOBILE_MAX_TOUCH_POINTS 10U
#define BURIN_MOBILE_MAX_IME_BYTES    512U

typedef enum BurinTouchPhase {
    BURIN_TOUCH_PHASE_BEGAN     = 0,
    BURIN_TOUCH_PHASE_MOVED     = 1,
    BURIN_TOUCH_PHASE_ENDED     = 2,
    BURIN_TOUCH_PHASE_CANCELLED = 3
} BurinTouchPhase;

typedef enum BurinGesturePhase {
    BURIN_GESTURE_PHASE_BEGAN     = 0,
    BURIN_GESTURE_PHASE_CHANGED   = 1,
    BURIN_GESTURE_PHASE_ENDED     = 2,
    BURIN_GESTURE_PHASE_CANCELLED = 3
} BurinGesturePhase;

typedef enum BurinScreenOrientation {
    BURIN_ORIENTATION_PORTRAIT           = 0,
    BURIN_ORIENTATION_LANDSCAPE_LEFT     = 1,
    BURIN_ORIENTATION_LANDSCAPE_RIGHT    = 2,
    BURIN_ORIENTATION_PORTRAIT_UPSIDE_DN = 3
} BurinScreenOrientation;

typedef enum BurinMobileLifecycleState {
    BURIN_MOBILE_LIFECYCLE_FOREGROUND = 0,
    BURIN_MOBILE_LIFECYCLE_BACKGROUND = 1,
    BURIN_MOBILE_LIFECYCLE_LOW_MEMORY = 2,
    BURIN_MOBILE_LIFECYCLE_TERMINATED = 3
} BurinMobileLifecycleState;

typedef struct BurinTouchPoint {
    uint32_t touch_id;
    uint32_t surface_id;
    uint8_t  phase;      /* BurinTouchPhase */
    uint8_t  is_primary; /* 1 for primary pointer, 0 for secondary fingers */
    uint16_t _pad;
    float    logical_x;
    float    logical_y;
    float    pressure;   /* Normalized [0.0, 1.0] */
    float    radius_px;  /* Contact radius in logical points/dp */
} BurinTouchPoint;

typedef struct BurinPinchGesture {
    uint32_t surface_id;
    uint8_t  phase;      /* BurinGesturePhase */
    uint8_t  _pad[3];
    float    focal_x;
    float    focal_y;
    float    scale;      /* Cumulative scale factor (1.0 = neutral) */
    float    velocity;   /* Scale velocity per second */
} BurinPinchGesture;

typedef struct BurinPanGesture {
    uint32_t surface_id;
    uint8_t  phase;      /* BurinGesturePhase */
    uint8_t  finger_count;
    uint16_t _pad;
    float    translation_x;
    float    translation_y;
    float    velocity_x;
    float    velocity_y;
} BurinPanGesture;

typedef struct BurinSafeAreaInsets {
    float top;
    float right;
    float bottom;
    float left;
} BurinSafeAreaInsets;

typedef struct BurinTextMetrics {
    float width_pt;
    float height_pt;
} BurinTextMetrics;

/* Optional zero-allocation native text measurement callback (CoreText / StaticLayout)
 * for Tier 1 multi-line layout parity.
 * - max_width_pt == 0.0 disables automatic line wrapping (explicit '\n' breaks still apply);
 *   positive finite max_width_pt wraps lines within that width in logical points.
 * - Return 0 on success and write finite non-negative logical point dimensions to both
 *   out_width_pt and out_height_pt. Any non-zero return or invalid/unwritten output falls
 *   back transparently to Burin's deterministic default metrics. */
typedef int32_t (*BurinMeasureTextFn)(
    void          *user_data,
    const uint8_t *text_ptr,
    uint32_t       text_len,
    float          max_width_pt,
    float          font_size_pt,
    uint8_t        weight,
    float         *out_width_pt,
    float         *out_height_pt
);

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(BurinTouchPoint) == 28, "BurinTouchPoint must be 28 bytes");
_Static_assert(sizeof(BurinPinchGesture) == 24, "BurinPinchGesture must be 24 bytes");
_Static_assert(sizeof(BurinPanGesture) == 24, "BurinPanGesture must be 24 bytes");
_Static_assert(sizeof(BurinSafeAreaInsets) == 16, "BurinSafeAreaInsets must be 16 bytes");
_Static_assert(sizeof(BurinTextMetrics) == 8, "BurinTextMetrics must be 8 bytes");
#elif defined(__cplusplus) && __cplusplus >= 201103L
static_assert(sizeof(BurinTouchPoint) == 28, "BurinTouchPoint must be 28 bytes");
static_assert(sizeof(BurinPinchGesture) == 24, "BurinPinchGesture must be 24 bytes");
static_assert(sizeof(BurinPanGesture) == 24, "BurinPanGesture must be 24 bytes");
static_assert(sizeof(BurinSafeAreaInsets) == 16, "BurinSafeAreaInsets must be 16 bytes");
static_assert(sizeof(BurinTextMetrics) == 8, "BurinTextMetrics must be 8 bytes");
#endif

typedef enum BurinMobileRenderMode {
    BURIN_MOBILE_RENDER_CPU_FB        = 0, /* Software BGRA/RGBA framebuffer blit (backwards-compatible default) */
    BURIN_MOBILE_RENDER_GPU_INSTANCED = 1  /* Zero-CPU-framebuffer GPU instanced Metal/GLES3 submission */
} BurinMobileRenderMode;

typedef struct BurinMobileConfig {
    uint32_t            width;
    uint32_t            height;
    float               scale_factor;
    uint8_t             orientation; /* BurinScreenOrientation */
    uint8_t             dark_mode;
    uint8_t             preferred_fps; /* 60 or 120 (ProMotion / high-refresh) */
    uint8_t             render_mode;   /* BurinMobileRenderMode (1 = GPU instanced; any other value defaults to CPU FB) */
    BurinSafeAreaInsets safe_area;
    void               *user_data;
} BurinMobileConfig;

typedef struct BurinMobileCallbacks {
    void (*on_init)(void *user_data);
    void (*on_frame)(
        void            *user_data,
        uint32_t         surface_id,
        uint32_t         width,
        uint32_t         height,
        float            scale_factor,
        uint64_t         dt_ns,
        uint8_t         *out_rgba_or_bgra,
        const BurinInstance **out_instances,
        uint32_t        *out_instance_count
    );
    void (*on_touch)(void *user_data, const BurinTouchPoint *touch);
    void (*on_pinch)(void *user_data, const BurinPinchGesture *pinch);
    void (*on_pan)(void *user_data, const BurinPanGesture *pan);
    void (*on_safe_area_changed)(
        void                      *user_data,
        const BurinSafeAreaInsets *insets,
        uint8_t                    orientation,
        float                      scale_factor
    );
    void (*on_keyboard_inset)(
        void   *user_data,
        float   keyboard_inset_bottom,
        uint8_t visible
    );
    void (*on_ime_preedit)(
        void          *user_data,
        const uint8_t *utf8_bytes,
        uint32_t       utf8_len,
        uint32_t       cursor_byte_offset
    );
    void (*on_ime_commit)(
        void          *user_data,
        const uint8_t *utf8_bytes,
        uint32_t       utf8_len
    );
    void (*on_lifecycle)(
        void   *user_data,
        uint8_t lifecycle_state /* BurinMobileLifecycleState */
    );
    void (*on_ime_delete)(
        void    *user_data,
        uint32_t before_count,
        uint32_t after_count,
        uint8_t  is_code_points
    );
} BurinMobileCallbacks;

/* Bounded zero-allocation mobile state container shared by iOS and Android host shims. */
typedef struct BurinMobileRuntime {
    uint32_t            surface_id;
    uint32_t            width;
    uint32_t            height;
    float               scale_factor;
    uint8_t             orientation;
    uint8_t             lifecycle_state;
    uint8_t             keyboard_visible;
    uint8_t             active_touch_count;
    float               keyboard_inset_bottom;
    BurinSafeAreaInsets safe_area;
    BurinTouchPoint     touches[BURIN_MOBILE_MAX_TOUCH_POINTS];
    float               ime_caret_rect[4];
} BurinMobileRuntime;

/* =========================================================================
 * Exported Zig Core Mobile State C-ABI (`libburin.a`)
 * ========================================================================= */

typedef struct BurinMobileHandle BurinMobileHandle;

BurinMobileHandle *burin_mobile_create(uint32_t width, uint32_t height, float scale_factor);
void               burin_mobile_destroy(BurinMobileHandle *handle);

int32_t burin_mobile_resize(
    BurinMobileHandle *handle,
    uint32_t           width,
    uint32_t           height,
    float              scale_factor,
    uint8_t            orientation
);
int32_t burin_mobile_set_safe_area_insets(
    BurinMobileHandle         *handle,
    const BurinSafeAreaInsets *insets,
    uint8_t                    orientation,
    float                      scale_factor
);
int32_t burin_mobile_set_keyboard_inset(
    BurinMobileHandle *handle,
    float              bottom_pt,
    uint8_t            visible
);
int32_t burin_mobile_inject_touch(
    BurinMobileHandle     *handle,
    const BurinTouchPoint *touch
);
int32_t burin_mobile_inject_pinch(
    BurinMobileHandle       *handle,
    const BurinPinchGesture *pinch
);
int32_t burin_mobile_inject_pan(
    BurinMobileHandle     *handle,
    const BurinPanGesture *pan
);
int32_t burin_mobile_set_ime_preedit(
    BurinMobileHandle *handle,
    const uint8_t     *utf8_bytes,
    uint32_t           utf8_len,
    uint32_t           cursor_byte_offset
);
int32_t burin_mobile_commit_ime(
    BurinMobileHandle *handle,
    const uint8_t     *utf8_bytes,
    uint32_t           utf8_len
);
/* Drains committed UTF-8 text from the 512-byte ring queue.
 * Calling with out_utf8 == NULL and out_cap == 0 discards all pending text and returns
 * the discarded byte count (it is not a size query). With a non-null out_utf8 buffer,
 * a return value of 0 can also indicate that the next UTF-8 code point does not fit in out_cap. */
int32_t burin_mobile_consume_committed_ime(
    BurinMobileHandle *handle,
    uint8_t           *out_utf8,
    uint32_t           out_cap
);
int32_t burin_mobile_delete_committed_ime(
    BurinMobileHandle *handle,
    uint32_t           before_count,
    uint8_t            is_code_points
);
int32_t burin_mobile_set_lifecycle(
    BurinMobileHandle *handle,
    uint8_t            lifecycle_state
);
int32_t burin_mobile_get_usable_viewport(
    const BurinMobileHandle *handle,
    float                   *out_x,
    float                   *out_y,
    float                   *out_w,
    float                   *out_h
);
int32_t burin_mobile_set_text_measurer(
    BurinMobileHandle *handle,
    BurinMeasureTextFn callback,
    void              *user_data
);
/* Measures UTF-8 text in logical points using the registered native callback or deterministic
 * default metrics. Performs strict C input validation (no silent clamping on invalid inputs):
 * - max_width_pt: finite and >= 0.0 (0.0 disables automatic wrapping; '\n' still breaks lines).
 * - font_size_pt: finite and > 0.0.
 * - weight: 0 (regular), 1 (medium), 2 (semibold), or 3 (bold).
 * Returns:
 * -  0 on success (writes only non-NULL out_width_pt / out_height_pt pointers),
 * - -1 if handle is NULL or (text_len > 0 && text_ptr == NULL),
 * - -2 if font_size_pt, max_width_pt, or weight is out of range / non-finite. */
int32_t burin_mobile_measure_text(
    const BurinMobileHandle *handle,
    const uint8_t           *text_ptr,
    uint32_t                 text_len,
    float                    max_width_pt,
    float                    font_size_pt,
    uint8_t                  weight,
    float                   *out_width_pt,
    float                   *out_height_pt
);
uint64_t burin_mobile_state_hash(const BurinMobileHandle *handle);

/* Harvested OS keyboard & safe-area reality fixture IDs for deterministic trace replay. */
typedef enum BurinMobileRealityFixture {
    BURIN_REALITY_IPHONE_SE_KEYBOARD_SPRING        = 0,
    BURIN_REALITY_IPHONE_PRO_DYNAMIC_ISLAND_ROTATE = 1,
    BURIN_REALITY_IPAD_SPLIT_VIEW_IME              = 2,
    BURIN_REALITY_ANDROID_GESTURE_NAV_FOLDABLE     = 3
} BurinMobileRealityFixture;

typedef enum BurinMobileTraceEventKind {
    BURIN_TRACE_EVENT_NONE        = 0,
    BURIN_TRACE_EVENT_RESIZE      = 1,
    BURIN_TRACE_EVENT_SAFE_AREA   = 2,
    BURIN_TRACE_EVENT_KEYBOARD    = 3,
    BURIN_TRACE_EVENT_TOUCH       = 4,
    BURIN_TRACE_EVENT_PINCH       = 5,
    BURIN_TRACE_EVENT_PAN         = 6,
    BURIN_TRACE_EVENT_IME_PREEDIT = 7,
    BURIN_TRACE_EVENT_IME_COMMIT  = 8,
    BURIN_TRACE_EVENT_LIFECYCLE   = 9,
    BURIN_TRACE_EVENT_TICK        = 10,
    BURIN_TRACE_EVENT_INVOKE      = 11
} BurinMobileTraceEventKind;

typedef struct BurinMobileTraceEvent {
    uint8_t             kind;
    uint8_t             orientation;
    uint8_t             keyboard_visible;
    uint8_t             lifecycle_state;
    uint32_t            width;
    uint32_t            height;
    /* RESIZE and SAFE_AREA frames require a finite scale in [0.5, 4].
     * To preserve density, encode the current scale explicitly. Zero is invalid. */
    float               scale_factor;
    float               keyboard_bottom_inset_pt;
    BurinSafeAreaInsets safe_area;
    BurinTouchPoint     touch;
    BurinPinchGesture   pinch;
    BurinPanGesture     pan;
    uint64_t            dt_ns;
    uint32_t            ime_cursor_offset;
    uint32_t            invoke_node_id;
    int32_t             invoke_value_i32;
    uint8_t             invoke_action;
    uint8_t             ime_len;
    uint8_t             ime_bytes[51];
    uint8_t             _pad[7];
} BurinMobileTraceEvent;

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(BurinMobileTraceEvent) == 192, "BurinMobileTraceEvent must be 192 bytes");
#endif

/* Resets a BurinMobileHandle to a clean deterministic baseline while preserving its current
 * width, height, scale_factor, surface_id, and registered text_measurer. Returns 0 or -1 on NULL. */
int32_t burin_mobile_reset_baseline(BurinMobileHandle *handle);

/* State-only replay retains all committed text, rejecting overflow of the 512-byte queue.
 * Pre-validates a 128-byte-framed CommandLog wire buffer against a staged baseline of handle
 * without mutating handle. Returns 0 on success (writing frame count to out_frame_count if non-NULL),
 * -1 on NULL handle/wire_bytes or unaligned wire_len, or -2 on invalid/oversized payload. */
int32_t burin_mobile_trace_validate_bytes(
    const BurinMobileHandle *handle,
    const uint8_t           *wire_bytes,
    size_t                   wire_len,
    uint32_t                *out_frame_count
);

/* Same validation and return codes as burin_mobile_trace_validate_bytes, but models
 * host IME delivery. A nonzero has_ime_callback drains each commit. Otherwise the
 * host evicts queued text on overflow. No callbacks run and handle is unchanged. */
int32_t burin_mobile_trace_validate_host_bytes(
    const BurinMobileHandle *handle,
    const uint8_t           *wire_bytes,
    size_t                   wire_len,
    uint8_t                  has_ime_callback,
    uint32_t                *out_frame_count
);

/* Decodes a single 128-byte CommandLog wire frame into a typed BurinMobileTraceEvent.
 * Returns 0 on success, -1 on NULL pointers, or -2 on corrupt checksum or invalid payload. */
int32_t burin_mobile_trace_decode_frame(
    const uint8_t         *frame_128,
    BurinMobileTraceEvent *out_event
);

/* Replays a 128-byte-framed CommandLog wire buffer atomically into a BurinMobileHandle.
 * - Non-empty replay resets handle to a clean deterministic baseline (preserving surface_id and
 *   text_measurer) before applying all mobile-state frames; any error leaves handle untouched.
 * - Invoke frames require an ActionSurface (via host replay or replayWithActionSurface) and are
 *   skipped without incrementing out_commands_applied in this state-only entry point.
 * - Empty replay (wire_len == 0 with non-NULL wire_bytes) is a no-op that preserves current state.
 * - Returns 0 on success, -1 on NULL handle/wire_bytes or unaligned length, or -2 on invalid/oversized payload. */
int32_t burin_mobile_trace_replay_bytes(
    BurinMobileHandle *handle,
    const uint8_t     *wire_bytes,
    size_t             wire_len,
    uint32_t          *out_commands_applied,
    uint32_t          *out_frames_ticked,
    uint64_t          *out_state_hash
);

/* Encodes one of the harvested OS reality fixtures into 128-byte CommandLog wire frames.
 * Returns 0 on success, -1 on null buffer, -2 on invalid fixture_id, or -3 if out_cap is too small. */
int32_t burin_mobile_trace_encode_fixture(
    uint8_t  fixture_id,
    uint8_t *out_buf,
    size_t   out_cap,
    size_t  *out_written
);

/* Encodes individual mobile events into 128-byte CommandLog wire frames. */
int32_t burin_mobile_trace_encode_resize(
    uint32_t seq,
    uint32_t width,
    uint32_t height,
    float    scale_factor,
    uint8_t  orientation,
    uint8_t *out_128
);
int32_t burin_mobile_trace_encode_safe_area(
    uint32_t                   seq,
    const BurinSafeAreaInsets *insets,
    uint8_t                    orientation,
    float                      scale_factor,
    uint8_t                   *out_128
);
int32_t burin_mobile_trace_encode_keyboard(
    uint32_t seq,
    float    bottom_inset_pt,
    uint8_t  visible,
    uint8_t *out_128
);
int32_t burin_mobile_trace_encode_touch(
    uint32_t               seq,
    const BurinTouchPoint *touch,
    uint8_t               *out_128
);
int32_t burin_mobile_trace_encode_tick(
    uint32_t seq,
    uint64_t dt_ns,
    uint8_t *out_128
);
int32_t burin_mobile_trace_encode_invoke(
    uint32_t seq,
    uint32_t node_id,
    uint8_t  action_kind,
    int32_t  value_i32,
    uint8_t *out_128
);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_MOBILE_H */
