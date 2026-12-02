/*
 * Burin iOS Native Host Shim (UIKit + Metal MTKView + CADisplayLink + UITextInput)
 *
 * Mirrors the embeddable Win32 and macOS host architecture for iOS / iPadOS:
 *   - Metal drawable presentation consuming rendered BGRA frames / BurinInstance[]
 *   - Multi-touch UITouch tracking (up to 10 simultaneous fingers) + UIPinch/UIPan gesture recognizers
 *   - Dynamic Island / notch / home-indicator safeAreaInsets + windowScene orientation synchronization
 *   - Soft keyboard height/visibility tracking (docked bottom-edge intersection) + UTF-8 UITextInput IME bridge
 *   - Foreground / background / memory-warning lifecycle hooks pausing ticks when backgrounded
 *
 * Compiles both as an Objective-C/UIKit translation unit on iOS and as a portable C11 verification
 * unit on Linux/Windows CI (`zig cc -x c -std=c11 -Wall -Wextra -Werror`).
 */

#include "burin_ios_host.h"
#include <stdlib.h>
#include <string.h>

#if defined(__APPLE__) && defined(__OBJC__)
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>
#endif
#endif

#define BURIN_IOS_CLIPBOARD_CAP 16384U
#define BURIN_IOS_MAX_INSTANCES 16384U
#define BURIN_IOS_MAX_DIM       8192U

static BurinMobileRuntime   g_ios_rt;
static BurinMobileConfig    g_ios_cfg;
static BurinMobileCallbacks g_ios_cb;
static uint8_t              g_ios_initialized = 0;

static BurinHandle         *g_ios_kernel = NULL;
static EtchHandle          *g_ios_etch   = NULL;
static BurinAtlasHandle    *g_ios_atlas  = NULL;
static BurinMobileHandle   *g_ios_mobile = NULL;
static uint8_t             *g_ios_rgba   = NULL;
static size_t               g_ios_rgba_cap = 0;
static uint32_t             g_ios_fb_w   = 0;
static uint32_t             g_ios_fb_h   = 0;
static uint8_t              g_ios_used_instance_mode = 0;

#if !(defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE)
static uint8_t              g_ios_clipboard[BURIN_IOS_CLIPBOARD_CAP];
static uint32_t             g_ios_clipboard_len = 0;
#endif

static int burin_ios_is_finite(float v) {
    return (v == v) && ((v - v) == 0.0f);
}

static void burin_ios_physical_dims(
    uint32_t  logical_w,
    uint32_t  logical_h,
    float     scale_factor,
    uint32_t *out_pw,
    uint32_t *out_ph
) {
    float s = (burin_ios_is_finite(scale_factor) && scale_factor >= 0.5f && scale_factor <= 4.0f)
                  ? scale_factor
                  : 1.0f;
    uint32_t pw = (uint32_t)((float)logical_w * s + 0.5f);
    uint32_t ph = (uint32_t)((float)logical_h * s + 0.5f);
    if (pw == 0U) pw = 1U;
    if (ph == 0U) ph = 1U;
    *out_pw = pw;
    *out_ph = ph;
}

static uint32_t burin_ios_crc32c_frame(const uint8_t *bytes) {
    uint32_t hash = 2166136261U;
    for (size_t i = 0; i < 128U; ++i) {
        if (i >= 12U && i < 16U) continue;
        hash ^= (uint32_t)bytes[i];
        hash *= 16777619U;
    }
    return hash;
}

static void burin_ios_drain_etch(void) {
    if (!g_ios_etch) return;
    uint8_t resp[128];
    while (burin_etch_pop_response(g_ios_etch, resp) == 1) {
    }
}

static int burin_ios_send_viewport(uint32_t w, uint32_t h, float scale_factor) {
    if (!g_ios_kernel || w == 0 || h == 0 || w > BURIN_IOS_MAX_DIM || h > BURIN_IOS_MAX_DIM) {
        return -1;
    }
    float safe_scale = (burin_ios_is_finite(scale_factor) && scale_factor >= 0.5f && scale_factor <= 4.0f)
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
    frame.header.checksum = burin_ios_crc32c_frame((const uint8_t *)&frame);
    return burin_kernel_ingest(g_ios_kernel, (const uint8_t *)&frame);
}

static void burin_ios_send_pointer(uint8_t kind, float x, float y) {
    if (!g_ios_kernel || !burin_ios_is_finite(x) || !burin_ios_is_finite(y)) return;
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
    frame.header.checksum = burin_ios_crc32c_frame((const uint8_t *)&frame);
    (void)burin_kernel_ingest(g_ios_kernel, (const uint8_t *)&frame);
}

int burin_ios_host_init(const BurinMobileConfig *cfg, const BurinMobileCallbacks *cb) {
    if (g_ios_initialized) {
        burin_ios_host_shutdown();
    }

    memset(&g_ios_rt, 0, sizeof(g_ios_rt));
    memset(&g_ios_cfg, 0, sizeof(g_ios_cfg));
    memset(&g_ios_cb, 0, sizeof(g_ios_cb));

    if (cfg) g_ios_cfg = *cfg;
    if (cb)  g_ios_cb  = *cb;

    uint32_t width  = g_ios_cfg.width ? g_ios_cfg.width : 393U;
    uint32_t height = g_ios_cfg.height ? g_ios_cfg.height : 852U;
    if (width > BURIN_IOS_MAX_DIM || height > BURIN_IOS_MAX_DIM) {
        burin_ios_host_shutdown();
        return -1;
    }

    float scale = (burin_ios_is_finite(g_ios_cfg.scale_factor) &&
                   g_ios_cfg.scale_factor >= 0.5f && g_ios_cfg.scale_factor <= 4.0f)
                      ? g_ios_cfg.scale_factor
                      : 3.0f;

    g_ios_rt.surface_id      = 1U;
    g_ios_rt.width           = width;
    g_ios_rt.height          = height;
    g_ios_rt.scale_factor    = scale;
    g_ios_rt.orientation     = (g_ios_cfg.orientation <= (uint8_t)BURIN_ORIENTATION_PORTRAIT_UPSIDE_DN)
                                   ? g_ios_cfg.orientation
                                   : (uint8_t)BURIN_ORIENTATION_PORTRAIT;
    g_ios_rt.lifecycle_state = (uint8_t)BURIN_MOBILE_LIFECYCLE_FOREGROUND;
    g_ios_rt.safe_area.top =
        (burin_ios_is_finite(g_ios_cfg.safe_area.top) && g_ios_cfg.safe_area.top >= 0.0f)
            ? g_ios_cfg.safe_area.top
            : 0.0f;
    g_ios_rt.safe_area.right =
        (burin_ios_is_finite(g_ios_cfg.safe_area.right) && g_ios_cfg.safe_area.right >= 0.0f)
            ? g_ios_cfg.safe_area.right
            : 0.0f;
    g_ios_rt.safe_area.bottom =
        (burin_ios_is_finite(g_ios_cfg.safe_area.bottom) && g_ios_cfg.safe_area.bottom >= 0.0f)
            ? g_ios_cfg.safe_area.bottom
            : 0.0f;
    g_ios_rt.safe_area.left =
        (burin_ios_is_finite(g_ios_cfg.safe_area.left) && g_ios_cfg.safe_area.left >= 0.0f)
            ? g_ios_cfg.safe_area.left
            : 0.0f;

    g_ios_kernel = burin_kernel_create(g_ios_rt.width, g_ios_rt.height);
    g_ios_etch   = burin_etch_create(g_ios_rt.width, g_ios_rt.height);
    g_ios_atlas  = burin_atlas_create();
    g_ios_mobile = burin_mobile_create(g_ios_rt.width, g_ios_rt.height, g_ios_rt.scale_factor);
    if (!g_ios_kernel || !g_ios_etch || !g_ios_atlas || !g_ios_mobile) {
        burin_ios_host_shutdown();
        return -1;
    }
    (void)burin_atlas_set_scale_factor(g_ios_atlas, g_ios_rt.scale_factor);
    (void)burin_mobile_set_safe_area_insets(
        g_ios_mobile,
        &g_ios_rt.safe_area,
        g_ios_rt.orientation,
        g_ios_rt.scale_factor
    );
    (void)burin_ios_send_viewport(g_ios_rt.width, g_ios_rt.height, g_ios_rt.scale_factor);

    uint32_t pw = 0, ph = 0;
    burin_ios_physical_dims(g_ios_rt.width, g_ios_rt.height, g_ios_rt.scale_factor, &pw, &ph);
    g_ios_fb_w     = pw;
    g_ios_fb_h     = ph;
    g_ios_rgba_cap = (size_t)pw * (size_t)ph * 4U;
    g_ios_rgba     = (uint8_t *)calloc(1U, g_ios_rgba_cap);
    if (!g_ios_rgba) {
        burin_ios_host_shutdown();
        return -2;
    }

    g_ios_used_instance_mode = 0;
    g_ios_initialized = 1U;
    if (g_ios_cb.on_init) {
        g_ios_cb.on_init(g_ios_cfg.user_data);
    }
    return 0;
}

void burin_ios_host_shutdown(void) {
    if (g_ios_rgba) {
        free(g_ios_rgba);
        g_ios_rgba = NULL;
    }
    g_ios_rgba_cap = 0;
    g_ios_fb_w = 0;
    g_ios_fb_h = 0;
    g_ios_used_instance_mode = 0;
    if (g_ios_mobile) {
        burin_mobile_destroy(g_ios_mobile);
        g_ios_mobile = NULL;
    }
    if (g_ios_atlas) {
        burin_atlas_destroy(g_ios_atlas);
        g_ios_atlas = NULL;
    }
    if (g_ios_etch) {
        burin_etch_destroy(g_ios_etch);
        g_ios_etch = NULL;
    }
    if (g_ios_kernel) {
        burin_kernel_destroy(g_ios_kernel);
        g_ios_kernel = NULL;
    }
    memset(&g_ios_rt, 0, sizeof(g_ios_rt));
    memset(&g_ios_cfg, 0, sizeof(g_ios_cfg));
    memset(&g_ios_cb, 0, sizeof(g_ios_cb));
    g_ios_initialized = 0;
}

int burin_ios_host_resize(uint32_t width, uint32_t height, float scale_factor, uint8_t orientation) {
    if (!g_ios_initialized || width == 0 || height == 0 ||
        width > BURIN_IOS_MAX_DIM || height > BURIN_IOS_MAX_DIM) {
        return -1;
    }
    if (!burin_ios_is_finite(scale_factor) || orientation > (uint8_t)BURIN_ORIENTATION_PORTRAIT_UPSIDE_DN) {
        return -1;
    }
    float next_scale = (scale_factor >= 0.5f && scale_factor <= 4.0f)
                           ? scale_factor
                           : g_ios_rt.scale_factor;
    uint32_t pw = 0, ph = 0;
    burin_ios_physical_dims(width, height, next_scale, &pw, &ph);
    size_t needed = (size_t)pw * (size_t)ph * 4U;
    if (needed > g_ios_rgba_cap) {
        uint8_t *next_buf = (uint8_t *)realloc(g_ios_rgba, needed);
        if (!next_buf) return -2;
        g_ios_rgba     = next_buf;
        g_ios_rgba_cap = needed;
    }
    if (burin_ios_send_viewport(width, height, next_scale) != 0) {
        return -3;
    }
    g_ios_rt.width        = width;
    g_ios_rt.height       = height;
    g_ios_rt.orientation  = orientation;
    g_ios_rt.scale_factor = next_scale;
    g_ios_fb_w            = pw;
    g_ios_fb_h            = ph;
    if (g_ios_atlas) {
        (void)burin_atlas_set_scale_factor(g_ios_atlas, next_scale);
    }
    if (g_ios_mobile) {
        (void)burin_mobile_resize(
            g_ios_mobile,
            g_ios_rt.width,
            g_ios_rt.height,
            g_ios_rt.scale_factor,
            g_ios_rt.orientation
        );
        (void)burin_mobile_set_safe_area_insets(
            g_ios_mobile,
            &g_ios_rt.safe_area,
            g_ios_rt.orientation,
            g_ios_rt.scale_factor
        );
    }
    return 0;
}

int burin_ios_host_step_frame(uint64_t dt_ns) {
    if (!g_ios_initialized) return -1;
    /* Pause rendering ticks while backgrounded or terminated. */
    if (g_ios_rt.lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND ||
        g_ios_rt.lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) {
        return 0;
    }

    uint32_t fb_w = g_ios_fb_w ? g_ios_fb_w : g_ios_rt.width;
    uint32_t fb_h = g_ios_fb_h ? g_ios_fb_h : g_ios_rt.height;
    const BurinInstance *instances = NULL;
    uint32_t instance_count = 0;
    if (g_ios_cb.on_frame) {
        g_ios_cb.on_frame(
            g_ios_cfg.user_data,
            g_ios_rt.surface_id,
            g_ios_rt.width,
            g_ios_rt.height,
            g_ios_rt.scale_factor,
            dt_ns,
            g_ios_rgba,
            &instances,
            &instance_count
        );
        if (g_ios_rgba) {
            if (instances && instance_count > 0) {
                g_ios_used_instance_mode = 1U;
                (void)burin_rasterize_instances_bgra_premul(
                    instances,
                    instance_count,
                    g_ios_atlas,
                    g_ios_rgba,
                    fb_w,
                    fb_h,
                    g_ios_rt.scale_factor,
                    0.067f, 0.075f, 0.090f, 1.0f
                );
            } else if (instance_count == 0 && (instances != NULL || g_ios_used_instance_mode != 0U)) {
                (void)burin_rasterize_instances_bgra_premul(
                    NULL,
                    0U,
                    g_ios_atlas,
                    g_ios_rgba,
                    fb_w,
                    fb_h,
                    g_ios_rt.scale_factor,
                    0.067f, 0.075f, 0.090f, 1.0f
                );
            }
        }
    } else if (g_ios_kernel) {
        instance_count = burin_kernel_step(g_ios_kernel, dt_ns);
        if (g_ios_rgba) {
            (void)burin_kernel_rasterize_bgra_premul_with_atlas(
                g_ios_kernel,
                g_ios_atlas,
                g_ios_rgba,
                fb_w,
                fb_h,
                g_ios_rt.scale_factor,
                1.0f
            );
        }
    }
    burin_ios_drain_etch();
    return (int)instance_count;
}

int burin_ios_host_inject_touch(const BurinTouchPoint *touch) {
    if (!g_ios_initialized || !touch) return -1;
    if (touch->phase > (uint8_t)BURIN_TOUCH_PHASE_CANCELLED) return -1;
    if (!burin_ios_is_finite(touch->logical_x) || !burin_ios_is_finite(touch->logical_y) ||
        !burin_ios_is_finite(touch->pressure) || !burin_ios_is_finite(touch->radius_px)) {
        return -1;
    }
    if (touch->pressure < 0.0f || touch->pressure > 1.0f || touch->radius_px < 0.0f) {
        return -1;
    }

    /* Update bounded 10-point multi-touch table. */
    int slot_idx = -1;
    for (uint32_t i = 0; i < BURIN_MOBILE_MAX_TOUCH_POINTS; ++i) {
        if (g_ios_rt.touches[i].touch_id == touch->touch_id && g_ios_rt.touches[i].surface_id != 0) {
            slot_idx = (int)i;
            break;
        }
    }
    if (slot_idx < 0 && (touch->phase == (uint8_t)BURIN_TOUCH_PHASE_BEGAN || touch->phase == (uint8_t)BURIN_TOUCH_PHASE_MOVED)) {
        for (uint32_t i = 0; i < BURIN_MOBILE_MAX_TOUCH_POINTS; ++i) {
            if (g_ios_rt.touches[i].surface_id == 0) {
                slot_idx = (int)i;
                break;
            }
        }
    }

    if (slot_idx >= 0) {
        if (touch->phase == (uint8_t)BURIN_TOUCH_PHASE_ENDED ||
            touch->phase == (uint8_t)BURIN_TOUCH_PHASE_CANCELLED) {
            memset(&g_ios_rt.touches[slot_idx], 0, sizeof(BurinTouchPoint));
        } else {
            g_ios_rt.touches[slot_idx] = *touch;
            if (g_ios_rt.touches[slot_idx].surface_id == 0) {
                g_ios_rt.touches[slot_idx].surface_id = g_ios_rt.surface_id;
            }
        }
    }

    uint8_t active = 0;
    for (uint32_t i = 0; i < BURIN_MOBILE_MAX_TOUCH_POINTS; ++i) {
        if (g_ios_rt.touches[i].surface_id != 0) active += 1U;
    }
    g_ios_rt.active_touch_count = active;

    if (g_ios_mobile) {
        (void)burin_mobile_inject_touch(g_ios_mobile, touch);
    }

    if (touch->is_primary) {
        uint8_t pkind = (uint8_t)BURIN_POINTER_MOVE;
        if (touch->phase == (uint8_t)BURIN_TOUCH_PHASE_BEGAN) pkind = (uint8_t)BURIN_POINTER_DOWN;
        else if (touch->phase == (uint8_t)BURIN_TOUCH_PHASE_ENDED || touch->phase == (uint8_t)BURIN_TOUCH_PHASE_CANCELLED) pkind = (uint8_t)BURIN_POINTER_UP;
        burin_ios_send_pointer(pkind, touch->logical_x, touch->logical_y);
    }

    if (g_ios_cb.on_touch) {
        g_ios_cb.on_touch(g_ios_cfg.user_data, touch);
    }
    return 0;
}

int burin_ios_host_inject_pinch(const BurinPinchGesture *pinch) {
    if (!g_ios_initialized || !pinch) return -1;
    if (pinch->phase > (uint8_t)BURIN_GESTURE_PHASE_CANCELLED) return -1;
    if (!burin_ios_is_finite(pinch->focal_x) || !burin_ios_is_finite(pinch->focal_y) ||
        !burin_ios_is_finite(pinch->scale) || !burin_ios_is_finite(pinch->velocity)) {
        return -2;
    }
    if (pinch->scale <= 0.0f) return -2;
    if (g_ios_mobile) {
        (void)burin_mobile_inject_pinch(g_ios_mobile, pinch);
    }
    if (g_ios_cb.on_pinch) {
        g_ios_cb.on_pinch(g_ios_cfg.user_data, pinch);
    }
    return 0;
}

int burin_ios_host_inject_pan(const BurinPanGesture *pan) {
    if (!g_ios_initialized || !pan) return -1;
    if (pan->phase > (uint8_t)BURIN_GESTURE_PHASE_CANCELLED) return -1;
    if (!burin_ios_is_finite(pan->translation_x) || !burin_ios_is_finite(pan->translation_y) ||
        !burin_ios_is_finite(pan->velocity_x) || !burin_ios_is_finite(pan->velocity_y)) {
        return -2;
    }
    if (g_ios_mobile) {
        (void)burin_mobile_inject_pan(g_ios_mobile, pan);
    }
    if (g_ios_cb.on_pan) {
        g_ios_cb.on_pan(g_ios_cfg.user_data, pan);
    }
    return 0;
}

void burin_ios_host_set_safe_area_insets(
    float   top,
    float   right,
    float   bottom,
    float   left,
    uint8_t orientation,
    float   scale_factor
) {
    if (!g_ios_initialized) return;
    g_ios_rt.safe_area.top =
        (burin_ios_is_finite(top) && top >= 0.0f) ? top : 0.0f;
    g_ios_rt.safe_area.right =
        (burin_ios_is_finite(right) && right >= 0.0f) ? right : 0.0f;
    g_ios_rt.safe_area.bottom =
        (burin_ios_is_finite(bottom) && bottom >= 0.0f) ? bottom : 0.0f;
    g_ios_rt.safe_area.left =
        (burin_ios_is_finite(left) && left >= 0.0f) ? left : 0.0f;
    if (orientation <= (uint8_t)BURIN_ORIENTATION_PORTRAIT_UPSIDE_DN) {
        g_ios_rt.orientation = orientation;
    }
    if (burin_ios_is_finite(scale_factor) && scale_factor >= 0.5f && scale_factor <= 4.0f) {
        uint32_t pw = 0, ph = 0;
        burin_ios_physical_dims(g_ios_rt.width, g_ios_rt.height, scale_factor, &pw, &ph);
        size_t needed = (size_t)pw * (size_t)ph * 4U;
        int buf_ok = 1;
        if (needed > g_ios_rgba_cap) {
            uint8_t *next_buf = (uint8_t *)realloc(g_ios_rgba, needed);
            if (next_buf) {
                g_ios_rgba     = next_buf;
                g_ios_rgba_cap = needed;
            } else {
                buf_ok = 0;
            }
        }
        if (buf_ok) {
            g_ios_rt.scale_factor = scale_factor;
            g_ios_fb_w            = pw;
            g_ios_fb_h            = ph;
            if (g_ios_atlas) {
                (void)burin_atlas_set_scale_factor(g_ios_atlas, scale_factor);
            }
        }
    }
    if (g_ios_mobile) {
        (void)burin_mobile_set_safe_area_insets(
            g_ios_mobile,
            &g_ios_rt.safe_area,
            g_ios_rt.orientation,
            g_ios_rt.scale_factor
        );
    }
    (void)burin_ios_send_viewport(g_ios_rt.width, g_ios_rt.height, g_ios_rt.scale_factor);
    if (g_ios_cb.on_safe_area_changed) {
        g_ios_cb.on_safe_area_changed(
            g_ios_cfg.user_data,
            &g_ios_rt.safe_area,
            g_ios_rt.orientation,
            g_ios_rt.scale_factor
        );
    }
}

void burin_ios_host_set_keyboard_inset(float bottom_inset_pt, uint8_t visible) {
    if (!g_ios_initialized) return;
    g_ios_rt.keyboard_inset_bottom =
        (burin_ios_is_finite(bottom_inset_pt) && bottom_inset_pt >= 0.0f) ? bottom_inset_pt : 0.0f;
    g_ios_rt.keyboard_visible = visible ? 1U : 0U;
    if (g_ios_mobile) {
        (void)burin_mobile_set_keyboard_inset(
            g_ios_mobile,
            g_ios_rt.keyboard_inset_bottom,
            g_ios_rt.keyboard_visible
        );
    }
    if (g_ios_cb.on_keyboard_inset) {
        g_ios_cb.on_keyboard_inset(
            g_ios_cfg.user_data,
            g_ios_rt.keyboard_inset_bottom,
            g_ios_rt.keyboard_visible
        );
    }
}

void burin_ios_host_set_ime_preedit(const uint8_t *utf8, uint32_t len, uint32_t cursor_offset) {
    if (!g_ios_initialized) return;
    if (!utf8 && len > 0) return;
    if (g_ios_mobile) {
        if (burin_mobile_set_ime_preedit(g_ios_mobile, utf8, len, cursor_offset) != 0) {
            return;
        }
    }
    if (g_ios_cb.on_ime_preedit) {
        g_ios_cb.on_ime_preedit(g_ios_cfg.user_data, utf8, len, cursor_offset);
    }
}

void burin_ios_host_set_ime_commit(const uint8_t *utf8, uint32_t len) {
    if (!g_ios_initialized || !utf8 || len == 0) return;
    if (g_ios_mobile) {
        int32_t rc = burin_mobile_commit_ime(g_ios_mobile, utf8, len);
        if (rc < 0) {
            (void)burin_mobile_consume_committed_ime(g_ios_mobile, NULL, 0U);
            rc = burin_mobile_commit_ime(g_ios_mobile, utf8, len);
            if (rc < 0) return;
        }
    }
    if (g_ios_cb.on_ime_commit) {
        g_ios_cb.on_ime_commit(g_ios_cfg.user_data, utf8, len);
        if (g_ios_mobile) {
            (void)burin_mobile_consume_committed_ime(g_ios_mobile, NULL, 0U);
        }
    }
}

void burin_ios_host_delete_committed_ime(uint32_t before_count, uint8_t is_code_points) {
    if (!g_ios_initialized || before_count == 0) return;
    uint8_t cp_flag = is_code_points ? 1U : 0U;
    if (g_ios_mobile) {
        (void)burin_mobile_delete_committed_ime(g_ios_mobile, before_count, cp_flag);
    }
    if (g_ios_cb.on_ime_delete) {
        g_ios_cb.on_ime_delete(g_ios_cfg.user_data, before_count, 0U, cp_flag);
    }
}

void burin_ios_host_set_lifecycle(uint8_t lifecycle_state) {
    if (!g_ios_initialized) return;
    if (lifecycle_state > (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) return;
    if (lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_LOW_MEMORY) {
        /* Preserve BACKGROUND/TERMINATED state so background ticks do not resume on memory pressure. */
        if (g_ios_rt.lifecycle_state != (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND &&
            g_ios_rt.lifecycle_state != (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) {
            g_ios_rt.lifecycle_state = lifecycle_state;
        }
    } else {
        g_ios_rt.lifecycle_state = lifecycle_state;
    }

    if (lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_LOW_MEMORY ||
        lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND ||
        lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) {
        /* Clear active touches when app leaves foreground or hits memory pressure. */
        memset(g_ios_rt.touches, 0, sizeof(g_ios_rt.touches));
        g_ios_rt.active_touch_count = 0;
    }
    if (g_ios_mobile) {
        (void)burin_mobile_set_lifecycle(g_ios_mobile, lifecycle_state);
    }
    if (g_ios_cb.on_lifecycle) {
        g_ios_cb.on_lifecycle(g_ios_cfg.user_data, lifecycle_state);
    }
}

void burin_ios_host_set_ime_caret(float x, float y, float w, float h) {
    if (!g_ios_initialized) return;
    if (!burin_ios_is_finite(x) || !burin_ios_is_finite(y) ||
        !burin_ios_is_finite(w) || !burin_ios_is_finite(h)) {
        return;
    }
    g_ios_rt.ime_caret_rect[0] = x;
    g_ios_rt.ime_caret_rect[1] = y;
    g_ios_rt.ime_caret_rect[2] = w;
    g_ios_rt.ime_caret_rect[3] = h;
}

int burin_ios_host_set_clipboard_utf8(const uint8_t *utf8, uint32_t len) {
    if (!g_ios_initialized || !utf8 || len == 0 || len >= BURIN_IOS_CLIPBOARD_CAP) return -1;
#if defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE
    NSString *str = [[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
    if (!str) {
        return -2;
    }
    [[UIPasteboard generalPasteboard] setString:str];
#else
    memcpy(g_ios_clipboard, utf8, len);
    g_ios_clipboard[len] = 0;
    g_ios_clipboard_len  = len;
#endif
    return 0;
}

uint32_t burin_ios_host_get_clipboard_utf8(uint8_t *out_buf, uint32_t cap) {
    if (!g_ios_initialized || !out_buf || cap == 0) return 0;
#if defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE
    NSString *str = [[UIPasteboard generalPasteboard] string];
    if (!str || str.length == 0) {
        out_buf[0] = 0;
        return 0;
    }
    NSUInteger used = 0;
    NSRange remaining = NSMakeRange(0, 0);
    [str getBytes:out_buf
        maxLength:(NSUInteger)(cap - 1U)
       usedLength:&used
         encoding:NSUTF8StringEncoding
          options:0
            range:NSMakeRange(0, str.length)
   remainingRange:&remaining];
    out_buf[used] = 0;
    return (uint32_t)used;
#else
    uint32_t n = g_ios_clipboard_len;
    if (n >= cap) {
        n = cap - 1U;
        while (n > 0 && (g_ios_clipboard[n] & 0xC0U) == 0x80U) {
            n -= 1U;
        }
    }
    if (n > 0) {
        memcpy(out_buf, g_ios_clipboard, n);
    }
    out_buf[n] = 0;
    return n;
#endif
}

void burin_ios_host_get_usable_viewport(float *out_x, float *out_y, float *out_w, float *out_h) {
    if (!g_ios_initialized) {
        if (out_x) *out_x = 0.0f;
        if (out_y) *out_y = 0.0f;
        if (out_w) *out_w = 0.0f;
        if (out_h) *out_h = 0.0f;
        return;
    }
    float top = g_ios_rt.safe_area.top;
    float right = g_ios_rt.safe_area.right;
    float bottom = g_ios_rt.safe_area.bottom;
    if (g_ios_rt.keyboard_visible && g_ios_rt.keyboard_inset_bottom > bottom) {
        bottom = g_ios_rt.keyboard_inset_bottom;
    }
    float left = g_ios_rt.safe_area.left;
    float w = (float)g_ios_rt.width - left - right;
    float h = (float)g_ios_rt.height - top - bottom;
    if (out_x) *out_x = left;
    if (out_y) *out_y = top;
    if (out_w) *out_w = (w > 0.0f) ? w : 0.0f;
    if (out_h) *out_h = (h > 0.0f) ? h : 0.0f;
}

const BurinMobileRuntime *burin_ios_host_runtime_state(void) {
    return &g_ios_rt;
}

#if defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE

static uint8_t burin_ios_gesture_phase(UIGestureRecognizerState state) {
    switch (state) {
        case UIGestureRecognizerStateBegan:     return (uint8_t)BURIN_GESTURE_PHASE_BEGAN;
        case UIGestureRecognizerStateChanged:   return (uint8_t)BURIN_GESTURE_PHASE_CHANGED;
        case UIGestureRecognizerStateEnded:     return (uint8_t)BURIN_GESTURE_PHASE_ENDED;
        default:                                return (uint8_t)BURIN_GESTURE_PHASE_CANCELLED;
    }
}

@interface BurinTextPosition : UITextPosition
@property (nonatomic, assign) NSUInteger index;
+ (instancetype)positionWithIndex:(NSUInteger)index;
@end

@implementation BurinTextPosition
+ (instancetype)positionWithIndex:(NSUInteger)index {
    BurinTextPosition *pos = [[BurinTextPosition alloc] init];
    pos.index = index;
    return pos;
}
@end

@interface BurinTextRange : UITextRange
@property (nonatomic, assign) NSRange range;
+ (instancetype)rangeWithNSRange:(NSRange)range;
@end

@implementation BurinTextRange
+ (instancetype)rangeWithNSRange:(NSRange)range {
    BurinTextRange *r = [[BurinTextRange alloc] init];
    r.range = range;
    return r;
}
- (UITextPosition *)start {
    return [BurinTextPosition positionWithIndex:self.range.location];
}
- (UITextPosition *)end {
    return [BurinTextPosition positionWithIndex:(self.range.location + self.range.length)];
}
- (BOOL)isEmpty {
    return self.range.length == 0;
}
@end

@interface BurinIOSMetalView : MTKView <MTKViewDelegate, UITextInput> {
    id<MTLTexture> _uploadTextures[3];
    uint32_t _uploadTexW[3];
    uint32_t _uploadTexH[3];
    uint32_t _frameRingIdx;
    dispatch_semaphore_t _frameSema;
    NSString *_markedText;
    NSRange _markedRange;
    NSRange _selectedRange;
    UITextInputStringTokenizer *_tokenizer;
}
@property (nonatomic, assign) CFTimeInterval lastFrameTime;
@property (nonatomic, assign) uintptr_t primaryTouchPtr;
@property (nonatomic, strong) id<MTLCommandQueue> commandQueue;
@property (nullable, nonatomic, weak) id<UITextInputDelegate> inputDelegate;
@property (nullable, nonatomic, copy) NSDictionary<NSAttributedStringKey, id> *markedTextStyle;
@end

@implementation BurinIOSMetalView

@synthesize inputDelegate = _inputDelegate;
@synthesize markedTextStyle = _markedTextStyle;

- (instancetype)initWithFrame:(CGRect)frameRect device:(id<MTLDevice>)device {
    self = [super initWithFrame:frameRect device:device];
    if (self) {
        self.multipleTouchEnabled = YES;
        self.framebufferOnly = NO;
        self.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
        self.delegate = self;
        self.lastFrameTime = CACurrentMediaTime();
        self.primaryTouchPtr = 0;
        _frameRingIdx = 0;
        _frameSema = dispatch_semaphore_create(3);
        _markedText = nil;
        _markedRange = NSMakeRange(NSNotFound, 0);
        _selectedRange = NSMakeRange(0, 0);
        _tokenizer = [[UITextInputStringTokenizer alloc] initWithTextInput:self];
        if (device) {
            self.commandQueue = [device newCommandQueue];
        }

        UIPinchGestureRecognizer *pinch =
            [[UIPinchGestureRecognizer alloc] initWithTarget:self action:@selector(burinHandlePinch:)];
        pinch.cancelsTouchesInView = NO;
        [self addGestureRecognizer:pinch];

        UIPanGestureRecognizer *pan =
            [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(burinHandlePan:)];
        pan.cancelsTouchesInView = NO;
        [self addGestureRecognizer:pan];

        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self
               selector:@selector(burinKeyboardWillChange:)
                   name:UIKeyboardWillChangeFrameNotification
                 object:nil];
        [nc addObserver:self
               selector:@selector(burinKeyboardWillHide:)
                   name:UIKeyboardWillHideNotification
                 object:nil];
        [nc addObserver:self
               selector:@selector(burinDidEnterBackground:)
                   name:UIApplicationDidEnterBackgroundNotification
                 object:nil];
        [nc addObserver:self
               selector:@selector(burinWillEnterForeground:)
                   name:UIApplicationWillEnterForegroundNotification
                 object:nil];
        [nc addObserver:self
               selector:@selector(burinDidReceiveMemoryWarning:)
                   name:UIApplicationDidReceiveMemoryWarningNotification
                 object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (BOOL)canBecomeFirstResponder {
    return YES;
}

- (BOOL)hasText {
    return YES;
}

- (void)insertText:(NSString *)text {
    if (!text || text.length == 0) return;
    _markedText = nil;
    _markedRange = NSMakeRange(NSNotFound, 0);
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8 && utf8.length > 0) {
        burin_ios_host_set_ime_commit((const uint8_t *)utf8.bytes, (uint32_t)utf8.length);
    }
}

- (void)deleteBackward {
    burin_ios_host_delete_committed_ime(1U, 1U);
}

/* =========================================================================
 * UITextInput Conformance (CJK / Dead-Key Preedit & Caret Positioning)
 * ========================================================================= */

- (nullable NSString *)textInRange:(UITextRange *)range {
    if (!_markedText || ![range isKindOfClass:[BurinTextRange class]]) return @"";
    NSRange r = ((BurinTextRange *)range).range;
    if (r.location >= _markedText.length) return @"";
    NSUInteger len = r.length;
    if (r.location + len > _markedText.length) {
        len = _markedText.length - r.location;
    }
    return [_markedText substringWithRange:NSMakeRange(r.location, len)];
}

- (void)replaceRange:(UITextRange *)range withText:(NSString *)text {
    (void)range;
    [self insertText:text];
}

- (nullable UITextRange *)selectedTextRange {
    return [BurinTextRange rangeWithNSRange:_selectedRange];
}

- (void)setSelectedTextRange:(nullable UITextRange *)selectedTextRange {
    if ([selectedTextRange isKindOfClass:[BurinTextRange class]]) {
        _selectedRange = ((BurinTextRange *)selectedTextRange).range;
    } else {
        _selectedRange = NSMakeRange(0, 0);
    }
}

- (nullable UITextRange *)markedTextRange {
    if (!_markedText || _markedRange.location == NSNotFound || _markedRange.length == 0) {
        return nil;
    }
    return [BurinTextRange rangeWithNSRange:_markedRange];
}

- (void)setMarkedText:(nullable NSString *)markedText selectedRange:(NSRange)selectedRange {
    if (!markedText || markedText.length == 0) {
        _markedText = nil;
        _markedRange = NSMakeRange(NSNotFound, 0);
        _selectedRange = NSMakeRange(0, 0);
        burin_ios_host_set_ime_preedit(NULL, 0U, 0U);
        return;
    }
    _markedText = [markedText copy];
    _markedRange = NSMakeRange(0, _markedText.length);
    NSUInteger loc = selectedRange.location <= _markedText.length ? selectedRange.location : _markedText.length;
    if (loc > 0 && loc < _markedText.length) {
        unichar ch = [_markedText characterAtIndex:loc];
        if (ch >= 0xDC00 && ch <= 0xDFFF) {
            loc -= 1;
        }
    }
    NSUInteger len = (loc + selectedRange.length <= _markedText.length)
                         ? selectedRange.length
                         : (_markedText.length - loc);
    _selectedRange = NSMakeRange(loc, len);

    NSData *utf8 = [_markedText dataUsingEncoding:NSUTF8StringEncoding];
    NSUInteger cursorBytes = [[_markedText substringToIndex:loc] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (utf8) {
        burin_ios_host_set_ime_preedit(
            (const uint8_t *)utf8.bytes,
            (uint32_t)utf8.length,
            (uint32_t)cursorBytes
        );
    }
}

- (void)unmarkText {
    if (_markedText && _markedText.length > 0) {
        NSData *utf8 = [_markedText dataUsingEncoding:NSUTF8StringEncoding];
        if (utf8 && utf8.length > 0) {
            burin_ios_host_set_ime_commit((const uint8_t *)utf8.bytes, (uint32_t)utf8.length);
        }
    } else {
        burin_ios_host_set_ime_preedit(NULL, 0U, 0U);
    }
    _markedText = nil;
    _markedRange = NSMakeRange(NSNotFound, 0);
    _selectedRange = NSMakeRange(0, 0);
}

- (UITextPosition *)beginningOfDocument {
    return [BurinTextPosition positionWithIndex:0];
}

- (UITextPosition *)endOfDocument {
    return [BurinTextPosition positionWithIndex:(_markedText ? _markedText.length : 0)];
}

- (nullable UITextRange *)textRangeFromPosition:(UITextPosition *)fromPosition
                                     toPosition:(UITextPosition *)toPosition {
    if (![fromPosition isKindOfClass:[BurinTextPosition class]] ||
        ![toPosition isKindOfClass:[BurinTextPosition class]]) {
        return nil;
    }
    NSUInteger a = ((BurinTextPosition *)fromPosition).index;
    NSUInteger b = ((BurinTextPosition *)toPosition).index;
    NSUInteger lo = a < b ? a : b;
    NSUInteger hi = a < b ? b : a;
    return [BurinTextRange rangeWithNSRange:NSMakeRange(lo, hi - lo)];
}

- (nullable UITextPosition *)positionFromPosition:(UITextPosition *)position offset:(NSInteger)offset {
    if (![position isKindOfClass:[BurinTextPosition class]]) return nil;
    NSInteger cur = (NSInteger)((BurinTextPosition *)position).index;
    NSInteger maxIdx = (NSInteger)(_markedText ? _markedText.length : 0);
    NSInteger next = cur + offset;
    if (next < 0 || next > maxIdx) return nil;
    return [BurinTextPosition positionWithIndex:(NSUInteger)next];
}

- (nullable UITextPosition *)positionFromPosition:(UITextPosition *)position
                                      inDirection:(UITextLayoutDirection)direction
                                           offset:(NSInteger)offset {
    NSInteger signedOffset = (direction == UITextLayoutDirectionLeft || direction == UITextLayoutDirectionUp)
                                 ? -offset
                                 : offset;
    return [self positionFromPosition:position offset:signedOffset];
}

- (NSComparisonResult)comparePosition:(UITextPosition *)position toPosition:(UITextPosition *)other {
    NSUInteger a = [position isKindOfClass:[BurinTextPosition class]] ? ((BurinTextPosition *)position).index : 0;
    NSUInteger b = [other isKindOfClass:[BurinTextPosition class]] ? ((BurinTextPosition *)other).index : 0;
    if (a < b) return NSOrderedAscending;
    if (a > b) return NSOrderedDescending;
    return NSOrderedSame;
}

- (NSInteger)offsetFromPosition:(UITextPosition *)from toPosition:(UITextPosition *)toPosition {
    NSUInteger a = [from isKindOfClass:[BurinTextPosition class]] ? ((BurinTextPosition *)from).index : 0;
    NSUInteger b = [toPosition isKindOfClass:[BurinTextPosition class]] ? ((BurinTextPosition *)toPosition).index : 0;
    return (NSInteger)b - (NSInteger)a;
}

- (id<UITextInputTokenizer>)tokenizer {
    return _tokenizer;
}

- (nullable UITextPosition *)positionWithinRange:(UITextRange *)range
                             farthestInDirection:(UITextLayoutDirection)direction {
    if (direction == UITextLayoutDirectionLeft || direction == UITextLayoutDirectionUp) {
        return range.start;
    }
    return range.end;
}

- (nullable UITextRange *)characterRangeByExtendingPosition:(UITextPosition *)position
                                                inDirection:(UITextLayoutDirection)direction {
    (void)direction;
    if (![position isKindOfClass:[BurinTextPosition class]]) return nil;
    NSUInteger idx = ((BurinTextPosition *)position).index;
    return [BurinTextRange rangeWithNSRange:NSMakeRange(idx, 0)];
}

- (NSWritingDirection)baseWritingDirectionForPosition:(UITextPosition *)position
                                          inDirection:(UITextStorageDirection)direction {
    (void)position;
    (void)direction;
    return NSWritingDirectionLeftToRight;
}

- (void)setBaseWritingDirection:(NSWritingDirection)writingDirection forRange:(UITextRange *)range {
    (void)writingDirection;
    (void)range;
}

- (CGRect)firstRectForRange:(UITextRange *)range {
    (void)range;
    return CGRectMake(
        (CGFloat)g_ios_rt.ime_caret_rect[0],
        (CGFloat)g_ios_rt.ime_caret_rect[1],
        (CGFloat)g_ios_rt.ime_caret_rect[2],
        (CGFloat)g_ios_rt.ime_caret_rect[3]
    );
}

- (CGRect)caretRectForPosition:(UITextPosition *)position {
    (void)position;
    return CGRectMake(
        (CGFloat)g_ios_rt.ime_caret_rect[0],
        (CGFloat)g_ios_rt.ime_caret_rect[1],
        (CGFloat)g_ios_rt.ime_caret_rect[2],
        (CGFloat)g_ios_rt.ime_caret_rect[3]
    );
}

- (NSArray<UITextSelectionRect *> *)selectionRectsForRange:(UITextRange *)range {
    (void)range;
    return @[];
}

- (nullable UITextPosition *)closestPositionToPoint:(CGPoint)point {
    (void)point;
    return [BurinTextPosition positionWithIndex:0];
}

- (nullable UITextPosition *)closestPositionToPoint:(CGPoint)point withinRange:(UITextRange *)range {
    (void)point;
    return range.start;
}

- (nullable UITextRange *)characterRangeAtPoint:(CGPoint)point {
    (void)point;
    return [BurinTextRange rangeWithNSRange:NSMakeRange(0, 0)];
}

- (void)burinHandlePinch:(UIPinchGestureRecognizer *)rec {
    CGPoint loc = [rec locationInView:self];
    BurinPinchGesture pinch;
    memset(&pinch, 0, sizeof(pinch));
    pinch.surface_id = g_ios_rt.surface_id ? g_ios_rt.surface_id : 1U;
    pinch.phase      = burin_ios_gesture_phase(rec.state);
    pinch.focal_x    = (float)loc.x;
    pinch.focal_y    = (float)loc.y;
    pinch.scale      = (rec.scale > 0.0) ? (float)rec.scale : 1.0f;
    pinch.velocity   = (float)rec.velocity;
    (void)burin_ios_host_inject_pinch(&pinch);
}

- (void)burinHandlePan:(UIPanGestureRecognizer *)rec {
    CGPoint tr  = [rec translationInView:self];
    CGPoint vel = [rec velocityInView:self];
    BurinPanGesture pan;
    memset(&pan, 0, sizeof(pan));
    pan.surface_id    = g_ios_rt.surface_id ? g_ios_rt.surface_id : 1U;
    pan.phase         = burin_ios_gesture_phase(rec.state);
    pan.finger_count  = (uint8_t)(rec.numberOfTouches > 10U ? 10U : rec.numberOfTouches);
    pan.translation_x = (float)tr.x;
    pan.translation_y = (float)tr.y;
    pan.velocity_x    = (float)vel.x;
    pan.velocity_y    = (float)vel.y;
    (void)burin_ios_host_inject_pan(&pan);
}

- (void)burinDispatchTouches:(NSSet<UITouch *> *)touches phase:(BurinTouchPhase)phase {
    for (UITouch *touch in touches) {
        uintptr_t ptr = (uintptr_t)(__bridge const void *)touch;
        if (phase == BURIN_TOUCH_PHASE_BEGAN && self.primaryTouchPtr == 0) {
            self.primaryTouchPtr = ptr;
        }
        uint8_t isPrimary = (ptr == self.primaryTouchPtr) ? 1U : 0U;

        CGPoint loc = [touch locationInView:self];
        BurinTouchPoint pt;
        memset(&pt, 0, sizeof(pt));
        pt.touch_id   = (uint32_t)(ptr & 0xFFFFFFFFU);
        pt.surface_id = g_ios_rt.surface_id ? g_ios_rt.surface_id : 1U;
        pt.phase      = (uint8_t)phase;
        pt.is_primary = isPrimary;
        pt.logical_x  = (float)loc.x;
        pt.logical_y  = (float)loc.y;
        pt.pressure   = (touch.maximumPossibleForce > 0.0)
                            ? (float)(touch.force / touch.maximumPossibleForce)
                            : 1.0f;
        pt.radius_px  = (float)touch.majorRadius;
        (void)burin_ios_host_inject_touch(&pt);

        if ((phase == BURIN_TOUCH_PHASE_ENDED || phase == BURIN_TOUCH_PHASE_CANCELLED) &&
            ptr == self.primaryTouchPtr) {
            self.primaryTouchPtr = 0;
        }
    }
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self burinDispatchTouches:touches phase:BURIN_TOUCH_PHASE_BEGAN];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self burinDispatchTouches:touches phase:BURIN_TOUCH_PHASE_MOVED];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self burinDispatchTouches:touches phase:BURIN_TOUCH_PHASE_ENDED];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    (void)event;
    [self burinDispatchTouches:touches phase:BURIN_TOUCH_PHASE_CANCELLED];
}

- (uint8_t)burinCurrentOrientation {
    UIWindowScene *scene = self.window.windowScene;
    if (scene) {
        UIInterfaceOrientation orient = UIInterfaceOrientationUnknown;
#if defined(__IPHONE_16_0)
        if (@available(iOS 16.0, *)) {
            orient = scene.effectiveGeometry.interfaceOrientation;
        } else
#endif
        {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            orient = scene.interfaceOrientation;
#pragma clang diagnostic pop
        }
        switch (orient) {
            case UIInterfaceOrientationPortrait:
                return (uint8_t)BURIN_ORIENTATION_PORTRAIT;
            case UIInterfaceOrientationLandscapeLeft:
                return (uint8_t)BURIN_ORIENTATION_LANDSCAPE_LEFT;
            case UIInterfaceOrientationLandscapeRight:
                return (uint8_t)BURIN_ORIENTATION_LANDSCAPE_RIGHT;
            case UIInterfaceOrientationPortraitUpsideDown:
                return (uint8_t)BURIN_ORIENTATION_PORTRAIT_UPSIDE_DN;
            default:
                break;
        }
    }
    return (self.bounds.size.width > self.bounds.size.height)
               ? (uint8_t)BURIN_ORIENTATION_LANDSCAPE_LEFT
               : (uint8_t)BURIN_ORIENTATION_PORTRAIT;
}

- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    UIEdgeInsets insets = self.safeAreaInsets;
    burin_ios_host_set_safe_area_insets(
        (float)insets.top,
        (float)insets.right,
        (float)insets.bottom,
        (float)insets.left,
        [self burinCurrentOrientation],
        (float)self.contentScaleFactor
    );
}

- (void)burinKeyboardWillChange:(NSNotification *)note {
    NSValue *rectVal = note.userInfo[UIKeyboardFrameEndUserInfoKey];
    if (!rectVal || !self.window) return;
    CGRect screenRect = [rectVal CGRectValue];
    CGRect windowRect = [self.window convertRect:screenRect fromWindow:nil];
    CGRect kbRect = [self convertRect:windowRect fromView:self.window];
    CGRect intersection = CGRectIntersection(self.bounds, kbRect);
    CGFloat overlap = 0.0;
    if (!CGRectIsNull(intersection) && !CGRectIsEmpty(intersection)) {
        CGFloat distFromBottom = CGRectGetMaxY(self.bounds) - CGRectGetMaxY(intersection);
        if (distFromBottom < 0.0) distFromBottom = -distFromBottom;
        if (distFromBottom <= 1.0) {
            overlap = intersection.size.height;
        }
    }
    burin_ios_host_set_keyboard_inset((float)overlap, overlap > 0.0 ? 1U : 0U);
}

- (void)burinKeyboardWillHide:(NSNotification *)note {
    (void)note;
    burin_ios_host_set_keyboard_inset(0.0f, 0U);
}

- (void)burinDidEnterBackground:(NSNotification *)note {
    (void)note;
    self.primaryTouchPtr = 0;
    burin_ios_host_set_lifecycle((uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND);
}

- (void)burinWillEnterForeground:(NSNotification *)note {
    (void)note;
    burin_ios_host_set_lifecycle((uint8_t)BURIN_MOBILE_LIFECYCLE_FOREGROUND);
}

- (void)burinDidReceiveMemoryWarning:(NSNotification *)note {
    (void)note;
    self.primaryTouchPtr = 0;
    burin_ios_host_set_lifecycle((uint8_t)BURIN_MOBILE_LIFECYCLE_LOW_MEMORY);
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    (void)view;
    CGFloat scale = self.contentScaleFactor > 0.0 ? self.contentScaleFactor : 1.0;
    uint32_t lw = (uint32_t)(size.width / scale + 0.5);
    uint32_t lh = (uint32_t)(size.height / scale + 0.5);
    if (lw > 0 && lh > 0 && lw <= BURIN_IOS_MAX_DIM && lh <= BURIN_IOS_MAX_DIM) {
        (void)burin_ios_host_resize(lw, lh, (float)scale, [self burinCurrentOrientation]);
    }
}

- (void)drawInMTKView:(MTKView *)view {
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval dt = now - self.lastFrameTime;
    if (dt < 0.0) dt = 0.0;
    if (dt > 0.1) dt = 0.1;
    self.lastFrameTime = now;

    if (burin_ios_host_step_frame((uint64_t)(dt * 1e9)) < 0) return;

    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!drawable || !self.commandQueue || !self.device || !g_ios_rgba) return;

    uint32_t fw = g_ios_fb_w ? g_ios_fb_w : g_ios_rt.width;
    uint32_t fh = g_ios_fb_h ? g_ios_fb_h : g_ios_rt.height;
    if (fw == 0 || fh == 0 || (size_t)fw * (size_t)fh * 4U > g_ios_rgba_cap) return;

    dispatch_semaphore_t sema = _frameSema;
    if (sema) {
        dispatch_semaphore_wait(sema, DISPATCH_TIME_FOREVER);
    }
    uint32_t ringSlot = _frameRingIdx % 3U;
    _frameRingIdx += 1U;

    if (!_uploadTextures[ringSlot] || _uploadTexW[ringSlot] != fw || _uploadTexH[ringSlot] != fh) {
        MTLTextureDescriptor *desc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                               width:fw
                                                              height:fh
                                                           mipmapped:NO];
        desc.usage = MTLTextureUsageShaderRead;
        _uploadTextures[ringSlot] = [self.device newTextureWithDescriptor:desc];
        _uploadTexW[ringSlot] = fw;
        _uploadTexH[ringSlot] = fh;
    }
    id<MTLTexture> tex = _uploadTextures[ringSlot];
    if (!tex) {
        if (sema) dispatch_semaphore_signal(sema);
        return;
    }

    [tex replaceRegion:MTLRegionMake2D(0, 0, fw, fh)
           mipmapLevel:0
             withBytes:g_ios_rgba
           bytesPerRow:(NSUInteger)fw * 4U];

    id<MTLCommandBuffer> cmdBuf = [self.commandQueue commandBuffer];
    if (!cmdBuf) {
        if (sema) dispatch_semaphore_signal(sema);
        return;
    }

    id<MTLBlitCommandEncoder> blit = [cmdBuf blitCommandEncoder];
    if (blit) {
        NSUInteger copyW = (NSUInteger)fw < drawable.texture.width ? (NSUInteger)fw : drawable.texture.width;
        NSUInteger copyH = (NSUInteger)fh < drawable.texture.height ? (NSUInteger)fh : drawable.texture.height;
        [blit copyFromTexture:tex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(copyW, copyH, 1)
                    toTexture:drawable.texture
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];
    }
    if (sema) {
        [cmdBuf addCompletedHandler:^(id<MTLCommandBuffer> _Nonnull cb) {
            (void)cb;
            dispatch_semaphore_signal(sema);
        }];
    }
    [cmdBuf presentDrawable:drawable];
    [cmdBuf commit];
}

@end

#endif /* defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE */
