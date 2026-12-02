/*
 * Burin Android Native Host Shim (C11 / JNI / SurfaceView / Choreographer / WindowInsets / InputConnection)
 *
 * Bridges Android SurfaceView + Choreographer frame ticks, multi-touch MotionEvent pointers,
 * ScaleGestureDetector pinch-zoom, WindowInsetsCompat (display cutouts + system gesture bars + IME),
 * InputConnection UTF-8 composing/commit/delete text, and Activity/Fragment lifecycle transitions
 * directly to libburin.a (`include/burin.h` and `include/burin_mobile.h`).
 */

#include "burin_android_host.h"
#include <stdlib.h>
#include <string.h>

#if defined(__ANDROID__) || (defined(__has_include) && __has_include(<jni.h>))
#include <jni.h>
#define BURIN_ANDROID_HAS_JNI 1
#endif

#define BURIN_ANDROID_MAX_DIM 8192U

static BurinMobileRuntime   g_and_rt;
static BurinMobileConfig    g_and_cfg;
static BurinMobileCallbacks g_and_cb;
static uint8_t              g_and_initialized = 0;
static uint8_t              g_and_low_memory = 0;

static BurinHandle         *g_and_kernel = NULL;
static EtchHandle          *g_and_etch   = NULL;
static BurinAtlasHandle    *g_and_atlas  = NULL;
static BurinMobileHandle   *g_and_mobile = NULL;
static uint8_t             *g_and_rgba   = NULL;
static size_t               g_and_rgba_cap = 0;
static const BurinInstance *g_and_last_instances = NULL;
static uint32_t             g_and_last_instance_count = 0;

static int burin_android_is_finite(float v) {
    return (v == v) && ((v - v) == 0.0f);
}

static uint32_t burin_android_crc32c_frame(const uint8_t *bytes) {
    uint32_t hash = 2166136261U;
    for (size_t i = 0; i < 128U; ++i) {
        if (i >= 12U && i < 16U) continue;
        hash ^= (uint32_t)bytes[i];
        hash *= 16777619U;
    }
    return hash;
}

static void burin_android_drain_etch(void) {
    if (!g_and_etch) return;
    uint8_t resp[128];
    while (burin_etch_pop_response(g_and_etch, resp) == 1) {
    }
}

static int burin_android_send_viewport(uint32_t w, uint32_t h, float scale_factor) {
    if (!g_and_kernel || w == 0 || h == 0 || w > BURIN_ANDROID_MAX_DIM || h > BURIN_ANDROID_MAX_DIM) {
        return -1;
    }
    float safe_scale = (burin_android_is_finite(scale_factor) && scale_factor >= 0.5f && scale_factor <= 4.0f)
                           ? scale_factor
                           : 1.0f;
    BurinFrame frame;
    memset(&frame, 0, sizeof(frame));
    frame.header.magic   = BURIN_ETCH_MAGIC;
    frame.header.version = (uint16_t)BURIN_ETCH_VERSION;
    frame.header.opcode  = (uint16_t)BURIN_OP_SET_VIEWPORT;
    frame.header.seq     = 1U;
    memcpy(&frame.payload[0], &w, sizeof(uint32_t));
    memcpy(&frame.payload[4], &h, sizeof(uint32_t));
    memcpy(&frame.payload[8], &safe_scale, sizeof(float));
    frame.header.checksum = burin_android_crc32c_frame((const uint8_t *)&frame);
    return burin_kernel_ingest(g_and_kernel, (const uint8_t *)&frame);
}

static void burin_android_send_pointer(uint8_t kind, float x, float y) {
    if (!g_and_kernel || !burin_android_is_finite(x) || !burin_android_is_finite(y)) return;
    BurinFrame frame;
    memset(&frame, 0, sizeof(frame));
    frame.header.magic   = BURIN_ETCH_MAGIC;
    frame.header.version = (uint16_t)BURIN_ETCH_VERSION;
    frame.header.opcode  = (uint16_t)BURIN_OP_POINTER_EVENT;
    frame.header.seq     = 2U;
    /* Protocol PointerPayload: offset 0 = kind, offset 1 = button, offset 4 = x, offset 8 = y. */
    frame.payload[0]     = kind;
    frame.payload[1]     = 0U;
    memcpy(&frame.payload[4], &x, sizeof(float));
    memcpy(&frame.payload[8], &y, sizeof(float));
    frame.header.checksum = burin_android_crc32c_frame((const uint8_t *)&frame);
    (void)burin_kernel_ingest(g_and_kernel, (const uint8_t *)&frame);
}

int burin_android_host_init(const BurinMobileConfig *cfg, const BurinMobileCallbacks *cb) {
    if (g_and_initialized) {
        burin_android_host_shutdown();
    }

    memset(&g_and_rt, 0, sizeof(g_and_rt));
    memset(&g_and_cfg, 0, sizeof(g_and_cfg));
    memset(&g_and_cb, 0, sizeof(g_and_cb));
    g_and_low_memory = 0;

    if (cfg) g_and_cfg = *cfg;
    if (cb)  g_and_cb  = *cb;

    uint32_t width  = g_and_cfg.width ? g_and_cfg.width : 412U;
    uint32_t height = g_and_cfg.height ? g_and_cfg.height : 915U;
    if (width > BURIN_ANDROID_MAX_DIM || height > BURIN_ANDROID_MAX_DIM) {
        return -1;
    }

    float scale = (burin_android_is_finite(g_and_cfg.scale_factor) &&
                   g_and_cfg.scale_factor >= 0.5f && g_and_cfg.scale_factor <= 4.0f)
                      ? g_and_cfg.scale_factor
                      : 2.75f;

    g_and_rt.surface_id      = 1U;
    g_and_rt.width           = width;
    g_and_rt.height          = height;
    g_and_rt.scale_factor    = scale;
    g_and_rt.orientation     = g_and_cfg.orientation;
    g_and_rt.lifecycle_state = (uint8_t)BURIN_MOBILE_LIFECYCLE_FOREGROUND;
    g_and_rt.safe_area.top =
        (burin_android_is_finite(g_and_cfg.safe_area.top) && g_and_cfg.safe_area.top >= 0.0f)
            ? g_and_cfg.safe_area.top
            : 0.0f;
    g_and_rt.safe_area.right =
        (burin_android_is_finite(g_and_cfg.safe_area.right) && g_and_cfg.safe_area.right >= 0.0f)
            ? g_and_cfg.safe_area.right
            : 0.0f;
    g_and_rt.safe_area.bottom =
        (burin_android_is_finite(g_and_cfg.safe_area.bottom) && g_and_cfg.safe_area.bottom >= 0.0f)
            ? g_and_cfg.safe_area.bottom
            : 0.0f;
    g_and_rt.safe_area.left =
        (burin_android_is_finite(g_and_cfg.safe_area.left) && g_and_cfg.safe_area.left >= 0.0f)
            ? g_and_cfg.safe_area.left
            : 0.0f;

    g_and_kernel = burin_kernel_create(g_and_rt.width, g_and_rt.height);
    g_and_etch   = burin_etch_create(g_and_rt.width, g_and_rt.height);
    g_and_atlas  = burin_atlas_create();
    g_and_mobile = burin_mobile_create(g_and_rt.width, g_and_rt.height, g_and_rt.scale_factor);
    if (!g_and_kernel || !g_and_etch || !g_and_atlas || !g_and_mobile) {
        burin_android_host_shutdown();
        return -1;
    }
    (void)burin_atlas_set_scale_factor(g_and_atlas, g_and_rt.scale_factor);
    (void)burin_mobile_set_safe_area_insets(
        g_and_mobile,
        &g_and_rt.safe_area,
        g_and_rt.orientation,
        g_and_rt.scale_factor
    );
    (void)burin_android_send_viewport(g_and_rt.width, g_and_rt.height, g_and_rt.scale_factor);

    g_and_rgba_cap = (size_t)g_and_rt.width * (size_t)g_and_rt.height * 4U;
    g_and_rgba     = (uint8_t *)calloc(1U, g_and_rgba_cap);
    if (!g_and_rgba) {
        burin_android_host_shutdown();
        return -2;
    }

    g_and_initialized = 1U;
    if (g_and_cb.on_init) {
        g_and_cb.on_init(g_and_cfg.user_data);
    }
    return 0;
}

void burin_android_host_shutdown(void) {
    if (g_and_rgba) {
        free(g_and_rgba);
        g_and_rgba = NULL;
    }
    g_and_rgba_cap = 0;
    g_and_last_instances = NULL;
    g_and_last_instance_count = 0;
    if (g_and_mobile) {
        burin_mobile_destroy(g_and_mobile);
        g_and_mobile = NULL;
    }
    if (g_and_atlas) {
        burin_atlas_destroy(g_and_atlas);
        g_and_atlas = NULL;
    }
    if (g_and_etch) {
        burin_etch_destroy(g_and_etch);
        g_and_etch = NULL;
    }
    if (g_and_kernel) {
        burin_kernel_destroy(g_and_kernel);
        g_and_kernel = NULL;
    }
    g_and_low_memory = 0;
    g_and_initialized = 0;
}

int burin_android_host_resize(uint32_t width, uint32_t height, float scale_factor, uint8_t orientation) {
    if (!g_and_initialized || width == 0 || height == 0 ||
        width > BURIN_ANDROID_MAX_DIM || height > BURIN_ANDROID_MAX_DIM) {
        return -1;
    }
    if (!burin_android_is_finite(scale_factor) || orientation > (uint8_t)BURIN_ORIENTATION_PORTRAIT_UPSIDE_DN) {
        return -1;
    }
    size_t needed = (size_t)width * (size_t)height * 4U;
    if (needed > g_and_rgba_cap) {
        uint8_t *next_buf = (uint8_t *)realloc(g_and_rgba, needed);
        if (!next_buf) return -2;
        g_and_rgba     = next_buf;
        g_and_rgba_cap = needed;
    }
    float next_scale = (scale_factor >= 0.5f && scale_factor <= 4.0f)
                           ? scale_factor
                           : g_and_rt.scale_factor;
    if (burin_android_send_viewport(width, height, next_scale) != 0) {
        return -3;
    }
    g_and_rt.width        = width;
    g_and_rt.height       = height;
    g_and_rt.orientation  = orientation;
    g_and_rt.scale_factor = next_scale;
    if (g_and_atlas) {
        (void)burin_atlas_set_scale_factor(g_and_atlas, next_scale);
    }
    if (g_and_mobile) {
        (void)burin_mobile_resize(
            g_and_mobile,
            g_and_rt.width,
            g_and_rt.height,
            g_and_rt.scale_factor,
            g_and_rt.orientation
        );
        (void)burin_mobile_set_safe_area_insets(
            g_and_mobile,
            &g_and_rt.safe_area,
            g_and_rt.orientation,
            g_and_rt.scale_factor
        );
    }
    return 0;
}

int burin_android_host_step_frame(uint64_t dt_ns) {
    if (!g_and_initialized) return -1;
    if (g_and_rt.lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND ||
        g_and_rt.lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) {
        return 0;
    }

    const BurinInstance *instances = NULL;
    uint32_t instance_count = 0;
    if (g_and_cb.on_frame) {
        g_and_cb.on_frame(
            g_and_cfg.user_data,
            g_and_rt.surface_id,
            g_and_rt.width,
            g_and_rt.height,
            g_and_rt.scale_factor,
            dt_ns,
            g_and_rgba,
            &instances,
            &instance_count
        );
    } else if (g_and_kernel) {
        instance_count = burin_kernel_step(g_and_kernel, dt_ns);
        instances      = burin_kernel_draw_list_ptr(g_and_kernel);
        if (g_and_rgba) {
            (void)burin_kernel_rasterize_rgba(
                g_and_kernel,
                g_and_rgba,
                g_and_rt.width,
                g_and_rt.height
            );
        }
    }
    g_and_last_instances      = instances;
    g_and_last_instance_count = instance_count;
    burin_android_drain_etch();
    return (int)instance_count;
}

int burin_android_host_on_touch(
    uint32_t touch_id,
    uint8_t  phase,
    uint8_t  is_primary,
    float    logical_x,
    float    logical_y,
    float    pressure,
    float    radius_px
) {
    if (!g_and_initialized || phase > (uint8_t)BURIN_TOUCH_PHASE_CANCELLED) return -1;
    if (!burin_android_is_finite(logical_x) || !burin_android_is_finite(logical_y) ||
        !burin_android_is_finite(pressure) || !burin_android_is_finite(radius_px)) {
        return -1;
    }
    if (pressure < 0.0f || pressure > 1.0f || radius_px < 0.0f) return -1;

    BurinTouchPoint pt;
    memset(&pt, 0, sizeof(pt));
    pt.touch_id   = touch_id;
    pt.surface_id = g_and_rt.surface_id;
    pt.phase      = phase;
    pt.is_primary = is_primary;
    pt.logical_x  = logical_x;
    pt.logical_y  = logical_y;
    pt.pressure   = pressure;
    pt.radius_px  = radius_px;

    int slot_idx = -1;
    for (uint32_t i = 0; i < BURIN_MOBILE_MAX_TOUCH_POINTS; ++i) {
        if (g_and_rt.touches[i].touch_id == touch_id && g_and_rt.touches[i].surface_id != 0) {
            slot_idx = (int)i;
            break;
        }
    }
    if (slot_idx < 0 && (phase == (uint8_t)BURIN_TOUCH_PHASE_BEGAN || phase == (uint8_t)BURIN_TOUCH_PHASE_MOVED)) {
        for (uint32_t i = 0; i < BURIN_MOBILE_MAX_TOUCH_POINTS; ++i) {
            if (g_and_rt.touches[i].surface_id == 0) {
                slot_idx = (int)i;
                break;
            }
        }
    }

    if (slot_idx >= 0) {
        if (phase == (uint8_t)BURIN_TOUCH_PHASE_ENDED || phase == (uint8_t)BURIN_TOUCH_PHASE_CANCELLED) {
            memset(&g_and_rt.touches[slot_idx], 0, sizeof(BurinTouchPoint));
        } else {
            g_and_rt.touches[slot_idx] = pt;
        }
    }

    uint8_t active = 0;
    for (uint32_t i = 0; i < BURIN_MOBILE_MAX_TOUCH_POINTS; ++i) {
        if (g_and_rt.touches[i].surface_id != 0) active += 1U;
    }
    g_and_rt.active_touch_count = active;

    if (g_and_mobile) {
        (void)burin_mobile_inject_touch(g_and_mobile, &pt);
    }

    if (is_primary) {
        uint8_t pkind = (uint8_t)BURIN_POINTER_MOVE;
        if (phase == (uint8_t)BURIN_TOUCH_PHASE_BEGAN) pkind = (uint8_t)BURIN_POINTER_DOWN;
        else if (phase == (uint8_t)BURIN_TOUCH_PHASE_ENDED || phase == (uint8_t)BURIN_TOUCH_PHASE_CANCELLED) pkind = (uint8_t)BURIN_POINTER_UP;
        burin_android_send_pointer(pkind, logical_x, logical_y);
    }

    if (g_and_cb.on_touch) {
        g_and_cb.on_touch(g_and_cfg.user_data, &pt);
    }
    return 0;
}

int burin_android_host_on_pinch(uint8_t phase, float focal_x, float focal_y, float scale, float velocity) {
    if (!g_and_initialized || phase > (uint8_t)BURIN_GESTURE_PHASE_CANCELLED) return -1;
    if (!burin_android_is_finite(focal_x) || !burin_android_is_finite(focal_y) ||
        !burin_android_is_finite(scale) || !burin_android_is_finite(velocity)) {
        return -1;
    }
    if (scale <= 0.0f) return -1;
    BurinPinchGesture pinch;
    memset(&pinch, 0, sizeof(pinch));
    pinch.surface_id = g_and_rt.surface_id;
    pinch.phase      = phase;
    pinch.focal_x    = focal_x;
    pinch.focal_y    = focal_y;
    pinch.scale      = scale;
    pinch.velocity   = velocity;
    if (g_and_mobile) {
        (void)burin_mobile_inject_pinch(g_and_mobile, &pinch);
    }
    if (g_and_cb.on_pinch) {
        g_and_cb.on_pinch(g_and_cfg.user_data, &pinch);
    }
    return 0;
}

int burin_android_host_on_pan(
    uint8_t phase,
    uint8_t finger_count,
    float   tx,
    float   ty,
    float   vx,
    float   vy
) {
    if (!g_and_initialized || phase > (uint8_t)BURIN_GESTURE_PHASE_CANCELLED) return -1;
    if (!burin_android_is_finite(tx) || !burin_android_is_finite(ty) ||
        !burin_android_is_finite(vx) || !burin_android_is_finite(vy)) {
        return -1;
    }
    BurinPanGesture pan;
    memset(&pan, 0, sizeof(pan));
    pan.surface_id    = g_and_rt.surface_id;
    pan.phase         = phase;
    pan.finger_count  = finger_count;
    pan.translation_x = tx;
    pan.translation_y = ty;
    pan.velocity_x    = vx;
    pan.velocity_y    = vy;
    if (g_and_mobile) {
        (void)burin_mobile_inject_pan(g_and_mobile, &pan);
    }
    if (g_and_cb.on_pan) {
        g_and_cb.on_pan(g_and_cfg.user_data, &pan);
    }
    return 0;
}

void burin_android_host_set_window_insets(
    float   safe_top,
    float   safe_right,
    float   safe_bottom,
    float   safe_left,
    float   ime_bottom,
    uint8_t ime_visible
) {
    g_and_rt.safe_area.top =
        (burin_android_is_finite(safe_top) && safe_top >= 0.0f) ? safe_top : 0.0f;
    g_and_rt.safe_area.right =
        (burin_android_is_finite(safe_right) && safe_right >= 0.0f) ? safe_right : 0.0f;
    g_and_rt.safe_area.bottom =
        (burin_android_is_finite(safe_bottom) && safe_bottom >= 0.0f) ? safe_bottom : 0.0f;
    g_and_rt.safe_area.left =
        (burin_android_is_finite(safe_left) && safe_left >= 0.0f) ? safe_left : 0.0f;
    g_and_rt.keyboard_inset_bottom =
        (burin_android_is_finite(ime_bottom) && ime_bottom >= 0.0f) ? ime_bottom : 0.0f;
    g_and_rt.keyboard_visible = ime_visible ? 1U : 0U;

    if (g_and_mobile) {
        (void)burin_mobile_set_safe_area_insets(
            g_and_mobile,
            &g_and_rt.safe_area,
            g_and_rt.orientation,
            g_and_rt.scale_factor
        );
        (void)burin_mobile_set_keyboard_inset(
            g_and_mobile,
            g_and_rt.keyboard_inset_bottom,
            g_and_rt.keyboard_visible
        );
    }

    if (g_and_cb.on_safe_area_changed) {
        g_and_cb.on_safe_area_changed(
            g_and_cfg.user_data,
            &g_and_rt.safe_area,
            g_and_rt.orientation,
            g_and_rt.scale_factor
        );
    }
    if (g_and_cb.on_keyboard_inset) {
        g_and_cb.on_keyboard_inset(
            g_and_cfg.user_data,
            g_and_rt.keyboard_inset_bottom,
            g_and_rt.keyboard_visible
        );
    }
}

void burin_android_host_on_ime_preedit(const uint8_t *utf8, uint32_t len, uint32_t cursor_offset) {
    if (!utf8 && len > 0) return;
    if (g_and_mobile) {
        (void)burin_mobile_set_ime_preedit(g_and_mobile, utf8, len, cursor_offset);
    }
    if (g_and_cb.on_ime_preedit) {
        g_and_cb.on_ime_preedit(g_and_cfg.user_data, utf8, len, cursor_offset);
    }
}

int burin_android_host_on_ime_commit(const uint8_t *utf8, uint32_t len) {
    if (!g_and_initialized || !utf8 || len == 0) return -1;
    if (g_and_mobile) {
        int32_t rc = burin_mobile_commit_ime(g_and_mobile, utf8, len);
        if (rc < 0) {
            /* Release previously accepted committed capacity and retry once. */
            (void)burin_mobile_consume_committed_ime(g_and_mobile, NULL, 0U);
            rc = burin_mobile_commit_ime(g_and_mobile, utf8, len);
            if (rc < 0) return (int)rc;
        }
    }
    if (g_and_cb.on_ime_commit) {
        g_and_cb.on_ime_commit(g_and_cfg.user_data, utf8, len);
        if (g_and_mobile) {
            (void)burin_mobile_consume_committed_ime(g_and_mobile, NULL, 0U);
        }
    }
    return 0;
}

void burin_android_host_on_ime_delete(uint32_t before_count, uint32_t after_count, uint8_t is_code_points) {
    if (before_count == 0 && after_count == 0) return;
    /* Delete trailing committed text without clearing active composing preedit. */
    if (g_and_mobile && before_count > 0) {
        (void)burin_mobile_delete_committed_ime(g_and_mobile, before_count, is_code_points ? 1U : 0U);
    }
    if (g_and_cb.on_ime_commit) {
        uint8_t bs = 0x08U;
        for (uint32_t i = 0; i < before_count; ++i) {
            g_and_cb.on_ime_commit(g_and_cfg.user_data, &bs, 1U);
        }
        uint8_t del = 0x7FU;
        for (uint32_t i = 0; i < after_count; ++i) {
            g_and_cb.on_ime_commit(g_and_cfg.user_data, &del, 1U);
        }
    }
}

void burin_android_host_on_lifecycle(uint8_t lifecycle_state) {
    if (lifecycle_state > (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) return;
    if (lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_LOW_MEMORY) {
        g_and_low_memory = 1U;
        /* Preserve BACKGROUND state so ticks do not resume while backgrounded. */
        if (g_and_rt.lifecycle_state != (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND &&
            g_and_rt.lifecycle_state != (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) {
            g_and_rt.lifecycle_state = lifecycle_state;
        }
    } else {
        if (lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_FOREGROUND) {
            g_and_low_memory = 0U;
        }
        g_and_rt.lifecycle_state = lifecycle_state;
    }

    if (lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_LOW_MEMORY ||
        lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND ||
        lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) {
        memset(g_and_rt.touches, 0, sizeof(g_and_rt.touches));
        g_and_rt.active_touch_count = 0;
    }
    if (g_and_mobile) {
        (void)burin_mobile_set_lifecycle(g_and_mobile, g_and_rt.lifecycle_state);
    }
    if (g_and_cb.on_lifecycle) {
        g_and_cb.on_lifecycle(g_and_cfg.user_data, lifecycle_state);
    }
}

void burin_android_host_get_usable_viewport(float *out_x, float *out_y, float *out_w, float *out_h) {
    float top = g_and_rt.safe_area.top;
    float right = g_and_rt.safe_area.right;
    float bottom = g_and_rt.safe_area.bottom;
    if (g_and_rt.keyboard_visible && g_and_rt.keyboard_inset_bottom > bottom) {
        bottom = g_and_rt.keyboard_inset_bottom;
    }
    float left = g_and_rt.safe_area.left;
    float w = (float)g_and_rt.width - left - right;
    float h = (float)g_and_rt.height - top - bottom;
    if (out_x) *out_x = left;
    if (out_y) *out_y = top;
    if (out_w) *out_w = (w > 0.0f) ? w : 0.0f;
    if (out_h) *out_h = (h > 0.0f) ? h : 0.0f;
}

int burin_android_host_copy_argb8888(uint32_t *out_argb, uint32_t max_pixels, uint32_t *out_w, uint32_t *out_h) {
    if (!g_and_initialized || !g_and_rgba || !out_argb) return -1;
    uint32_t w = g_and_rt.width;
    uint32_t h = g_and_rt.height;
    size_t pixel_count = (size_t)w * (size_t)h;
    if (pixel_count == 0 || pixel_count > (size_t)max_pixels || pixel_count * 4U > g_and_rgba_cap) {
        return -2;
    }
    for (size_t i = 0; i < pixel_count; ++i) {
        uint32_t r = (uint32_t)g_and_rgba[i * 4U + 0U];
        uint32_t g = (uint32_t)g_and_rgba[i * 4U + 1U];
        uint32_t b = (uint32_t)g_and_rgba[i * 4U + 2U];
        uint32_t a = (uint32_t)g_and_rgba[i * 4U + 3U];
        out_argb[i] = (a << 24U) | (r << 16U) | (g << 8U) | b;
    }
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
    return (int)pixel_count;
}

const uint8_t *burin_android_host_framebuffer_rgba(uint32_t *out_byte_len) {
    if (out_byte_len) *out_byte_len = (uint32_t)g_and_rgba_cap;
    return g_and_rgba;
}

const BurinInstance *burin_android_host_instances(uint32_t *out_count) {
    if (out_count) *out_count = g_and_last_instance_count;
    return g_and_last_instances;
}

const BurinMobileRuntime *burin_android_host_runtime_state(void) {
    return &g_and_rt;
}

#ifdef BURIN_ANDROID_HAS_JNI

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeInit(
    JNIEnv *env,
    jobject thiz,
    jint width,
    jint height,
    jfloat scale_factor
) {
    (void)env;
    (void)thiz;
    if (width <= 0 || height <= 0) return -1;
    BurinMobileConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.width        = (uint32_t)width;
    cfg.height       = (uint32_t)height;
    cfg.scale_factor = (float)scale_factor;
    return (jint)burin_android_host_init(&cfg, NULL);
}

JNIEXPORT void JNICALL Java_dev_burin_host_BurinHostView_nativeShutdown(
    JNIEnv *env,
    jobject thiz
) {
    (void)env;
    (void)thiz;
    burin_android_host_shutdown();
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeResize(
    JNIEnv *env,
    jobject thiz,
    jint width,
    jint height,
    jfloat scale_factor,
    jint orientation
) {
    (void)env;
    (void)thiz;
    if (width <= 0 || height <= 0 || orientation < 0 || orientation > 3) return -1;
    return (jint)burin_android_host_resize(
        (uint32_t)width,
        (uint32_t)height,
        (float)scale_factor,
        (uint8_t)orientation
    );
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeStepFrame(
    JNIEnv *env,
    jobject thiz,
    jlong dt_ns
) {
    (void)env;
    (void)thiz;
    uint64_t safe_dt = (dt_ns > 0) ? (uint64_t)dt_ns : 0U;
    return (jint)burin_android_host_step_frame(safe_dt);
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeCopyFramebufferArgb(
    JNIEnv *env,
    jobject thiz,
    jintArray out_pixels,
    jintArray out_dims
) {
    (void)thiz;
    if (!env || !out_pixels) return -1;
    jsize cap = (*env)->GetArrayLength(env, out_pixels);
    if (cap <= 0) return -1;
    jint *dst = (*env)->GetIntArrayElements(env, out_pixels, NULL);
    if (!dst) return -1;
    uint32_t w = 0, h = 0;
    int copied = burin_android_host_copy_argb8888((uint32_t *)dst, (uint32_t)cap, &w, &h);
    (*env)->ReleaseIntArrayElements(env, out_pixels, dst, (copied > 0) ? 0 : JNI_ABORT);
    if (copied > 0 && out_dims && (*env)->GetArrayLength(env, out_dims) >= 2) {
        jint dims[2] = { (jint)w, (jint)h };
        (*env)->SetIntArrayRegion(env, out_dims, 0, 2, dims);
    }
    return (jint)copied;
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeOnTouch(
    JNIEnv *env,
    jobject thiz,
    jint touch_id,
    jint phase,
    jint is_primary,
    jfloat logical_x,
    jfloat logical_y,
    jfloat pressure,
    jfloat radius_px
) {
    (void)env;
    (void)thiz;
    if (phase < 0 || phase > 3) return -1;
    return (jint)burin_android_host_on_touch(
        (uint32_t)touch_id,
        (uint8_t)phase,
        is_primary ? 1U : 0U,
        (float)logical_x,
        (float)logical_y,
        (float)pressure,
        (float)radius_px
    );
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeOnPinch(
    JNIEnv *env,
    jobject thiz,
    jint phase,
    jfloat focal_x,
    jfloat focal_y,
    jfloat scale,
    jfloat velocity
) {
    (void)env;
    (void)thiz;
    if (phase < 0 || phase > 3) return -1;
    return (jint)burin_android_host_on_pinch(
        (uint8_t)phase,
        (float)focal_x,
        (float)focal_y,
        (float)scale,
        (float)velocity
    );
}

JNIEXPORT void JNICALL Java_dev_burin_host_BurinHostView_nativeSetWindowInsets(
    JNIEnv *env,
    jobject thiz,
    jfloat safe_top,
    jfloat safe_right,
    jfloat safe_bottom,
    jfloat safe_left,
    jfloat ime_bottom,
    jint ime_visible
) {
    (void)env;
    (void)thiz;
    burin_android_host_set_window_insets(
        (float)safe_top,
        (float)safe_right,
        (float)safe_bottom,
        (float)safe_left,
        (float)ime_bottom,
        ime_visible ? 1U : 0U
    );
}

JNIEXPORT void JNICALL Java_dev_burin_host_BurinHostView_nativeOnImePreedit(
    JNIEnv *env,
    jobject thiz,
    jbyteArray utf8,
    jint cursor_byte_offset
) {
    (void)thiz;
    if (!env || !utf8) return;
    jsize len = (*env)->GetArrayLength(env, utf8);
    if (len < 0) return;
    jbyte *bytes = (*env)->GetByteArrayElements(env, utf8, NULL);
    if (!bytes) return;
    uint32_t safe_cursor = (cursor_byte_offset > 0) ? (uint32_t)cursor_byte_offset : 0U;
    burin_android_host_on_ime_preedit((const uint8_t *)bytes, (uint32_t)len, safe_cursor);
    (*env)->ReleaseByteArrayElements(env, utf8, bytes, JNI_ABORT);
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeOnImeCommit(
    JNIEnv *env,
    jobject thiz,
    jbyteArray utf8
) {
    (void)thiz;
    if (!env || !utf8) return -1;
    jsize len = (*env)->GetArrayLength(env, utf8);
    if (len <= 0) return 0;
    jbyte *bytes = (*env)->GetByteArrayElements(env, utf8, NULL);
    if (!bytes) return -1;
    int rc = burin_android_host_on_ime_commit((const uint8_t *)bytes, (uint32_t)len);
    (*env)->ReleaseByteArrayElements(env, utf8, bytes, JNI_ABORT);
    return (jint)rc;
}

JNIEXPORT void JNICALL Java_dev_burin_host_BurinHostView_nativeOnImeDelete(
    JNIEnv *env,
    jobject thiz,
    jint before_count,
    jint after_count,
    jint is_code_points
) {
    (void)env;
    (void)thiz;
    uint32_t b = (before_count > 0) ? (uint32_t)before_count : 0U;
    uint32_t a = (after_count > 0) ? (uint32_t)after_count : 0U;
    burin_android_host_on_ime_delete(b, a, is_code_points ? 1U : 0U);
}

#endif /* BURIN_ANDROID_HAS_JNI */
