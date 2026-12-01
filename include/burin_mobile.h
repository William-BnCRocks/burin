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

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(BurinTouchPoint) == 28, "BurinTouchPoint must be 28 bytes");
_Static_assert(sizeof(BurinPinchGesture) == 24, "BurinPinchGesture must be 24 bytes");
_Static_assert(sizeof(BurinPanGesture) == 24, "BurinPanGesture must be 24 bytes");
_Static_assert(sizeof(BurinSafeAreaInsets) == 16, "BurinSafeAreaInsets must be 16 bytes");
#elif defined(__cplusplus) && __cplusplus >= 201103L
static_assert(sizeof(BurinTouchPoint) == 28, "BurinTouchPoint must be 28 bytes");
static_assert(sizeof(BurinPinchGesture) == 24, "BurinPinchGesture must be 24 bytes");
static_assert(sizeof(BurinPanGesture) == 24, "BurinPanGesture must be 24 bytes");
static_assert(sizeof(BurinSafeAreaInsets) == 16, "BurinSafeAreaInsets must be 16 bytes");
#endif

typedef struct BurinMobileConfig {
    uint32_t            width;
    uint32_t            height;
    float               scale_factor;
    uint8_t             orientation; /* BurinScreenOrientation */
    uint8_t             dark_mode;
    uint8_t             preferred_fps; /* 60 or 120 (ProMotion / high-refresh) */
    uint8_t             _pad;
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

#ifdef __cplusplus
}
#endif

#endif /* BURIN_MOBILE_H */
