/*
 * Burin iOS Native Host Shim (UIKit + Metal MTKView + CADisplayLink + UITextInput)
 *
 * Mirrors the embeddable Win32 and macOS host architecture for iOS / iPadOS:
 *   - Per-view opaque `BurinIOSSession` runtime so multiple `BurinIOSMetalView` instances coexist cleanly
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
#include <stdio.h>
#include <stdlib.h>
#include <math.h>
#include <string.h>

#if defined(__APPLE__) && defined(__OBJC__)
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Metal/Metal.h>
#import <MetalKit/MetalKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreText/CoreText.h>
@protocol BurinIOSViewLifetime
- (void)burinDetachResetSession:(BurinIOSSession *)session;
@end
#endif
#endif

#define BURIN_IOS_CLIPBOARD_CAP 16384U
#define BURIN_IOS_MAX_INSTANCES 16384U
#define BURIN_IOS_MAX_DIM       8192U

struct BurinIOSSession {
    BurinMobileRuntime   rt;
    BurinMobileConfig    cfg;
    BurinMobileCallbacks cb;
    uint8_t              initialized;
    uint8_t              render_on_demand;
    uint8_t              frame_requested;
    uint8_t              in_frame;
#if defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE
    /* One view per session. The view detaches before releasing its session. */
    __unsafe_unretained MTKView *view;
    uint8_t              paused_for_idle;
#endif

    BurinHandle         *kernel;
    EtchHandle          *etch;
    BurinAtlasHandle    *atlas;
    /* Borrowed; never destroyed here. The binding serial changes on every bind, unbind, and reset
     * so (binding, generation) identifies texels even when two handles share a generation. */
    const BurinImageAtlasHandle *image_atlas;
    uint32_t                     image_atlas_binding;
    BurinMobileHandle        *mobile;
    BurinActionSurfaceHandle *action_surface;
    uint8_t             *rgba;
    size_t               rgba_cap;
    uint32_t             fb_w;
    uint32_t             fb_h;
    uint8_t              gpu_instanced;
    const BurinInstance *last_instances;
    uint32_t             last_instance_count;
};

static BurinIOSSession      g_ios_default_session;
static BurinMobileCallbacks g_ios_default_cb;
static void                *g_ios_default_user_data = NULL;
static uint8_t              g_ios_has_default_cb    = 0;

#if !(defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE)
static uint8_t              g_ios_clipboard[BURIN_IOS_CLIPBOARD_CAP];
static uint32_t             g_ios_clipboard_len = 0;
#endif

static int burin_ios_is_finite(float v) {
    return (v == v) && ((v - v) == 0.0f);
}

int burin_ios_validate_framebuffer_budget(
    uint32_t  logical_w,
    uint32_t  logical_h,
    float     scale_factor,
    uint32_t *out_pw,
    uint32_t *out_ph,
    size_t   *out_bytes
) {
    if (logical_w == 0U || logical_h == 0U ||
        logical_w > BURIN_IOS_MAX_DIM || logical_h > BURIN_IOS_MAX_DIM) {
        return -1;
    }
    if (!burin_ios_is_finite(scale_factor) || scale_factor < 0.5f || scale_factor > 4.0f) {
        return -1;
    }
    double pw_d = (double)logical_w * (double)scale_factor + 0.5;
    double ph_d = (double)logical_h * (double)scale_factor + 0.5;
    if (pw_d < 1.0) pw_d = 1.0;
    if (ph_d < 1.0) ph_d = 1.0;
    if (pw_d >= (double)BURIN_IOS_MAX_PHYSICAL_DIM + 1.0 || ph_d >= (double)BURIN_IOS_MAX_PHYSICAL_DIM + 1.0) {
        return -1;
    }
    uint32_t pw = (uint32_t)pw_d;
    uint32_t ph = (uint32_t)ph_d;
    if (pw == 0U || ph == 0U || pw > BURIN_IOS_MAX_PHYSICAL_DIM || ph > BURIN_IOS_MAX_PHYSICAL_DIM) {
        return -1;
    }
    size_t max_pixels = (size_t)BURIN_IOS_MAX_FRAMEBUFFER_BYTES / 4U;
    if ((size_t)pw > max_pixels / (size_t)ph) {
        return -1;
    }
    size_t bytes = (size_t)pw * (size_t)ph * 4U;
    if (bytes == 0U || bytes > (size_t)BURIN_IOS_MAX_FRAMEBUFFER_BYTES) {
        return -1;
    }
    if (out_pw) *out_pw = pw;
    if (out_ph) *out_ph = ph;
    if (out_bytes) *out_bytes = bytes;
    return 0;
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

static void burin_ios_drain_etch(BurinIOSSession *s) {
    if (!s || !s->etch) return;
    uint8_t resp[128];
    while (burin_etch_pop_response(s->etch, resp) == 1) {
    }
}

static int burin_ios_send_viewport(BurinIOSSession *s, uint32_t w, uint32_t h, float scale_factor) {
    if (!s || !s->kernel || w == 0 || h == 0 || w > BURIN_IOS_MAX_DIM || h > BURIN_IOS_MAX_DIM) {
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
    return burin_kernel_ingest(s->kernel, (const uint8_t *)&frame);
}

static void burin_ios_send_pointer(BurinIOSSession *s, uint8_t kind, float x, float y) {
    if (!s || !s->kernel || !burin_ios_is_finite(x) || !burin_ios_is_finite(y)) return;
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
    (void)burin_kernel_ingest(s->kernel, (const uint8_t *)&frame);
}

#if defined(__GNUC__) || defined(__clang__)
__attribute__((unused))
#endif
static void burin_ios_clamp_view_budget(
    uint32_t  req_w,
    uint32_t  req_h,
    float     req_scale,
    uint32_t *out_w,
    uint32_t *out_h,
    float    *out_scale
) {
    uint32_t w = req_w ? req_w : 393U;
    uint32_t h = req_h ? req_h : 852U;
    float sc = (burin_ios_is_finite(req_scale) && req_scale >= 0.5f && req_scale <= 4.0f)
                   ? req_scale
                   : 3.0f;

    if (w > BURIN_IOS_MAX_DIM || h > BURIN_IOS_MAX_DIM) {
        double max_d = (double)(w > h ? w : h);
        double ratio = (double)BURIN_IOS_MAX_DIM / max_d;
        w = (uint32_t)((double)w * ratio);
        h = (uint32_t)((double)h * ratio);
        if (w == 0U) w = 1U;
        if (h == 0U) h = 1U;
    }

    if (burin_ios_validate_framebuffer_budget(w, h, sc, NULL, NULL, NULL) != 0) {
        double max_sc_w = (double)BURIN_IOS_MAX_PHYSICAL_DIM / (double)w;
        double max_sc_h = (double)BURIN_IOS_MAX_PHYSICAL_DIM / (double)h;
        double max_sc_mem = sqrt((double)BURIN_IOS_MAX_FRAMEBUFFER_BYTES / (4.0 * (double)w * (double)h));
        double fit = (double)sc;
        if (max_sc_w < fit) fit = max_sc_w;
        if (max_sc_h < fit) fit = max_sc_h;
        if (max_sc_mem < fit) fit = max_sc_mem;
        if (fit >= 0.5) {
            sc = (float)fit;
            while (sc > 0.5f && burin_ios_validate_framebuffer_budget(w, h, sc, NULL, NULL, NULL) != 0) {
                sc *= 0.999f;
                if (sc < 0.5f) sc = 0.5f;
            }
        } else {
            sc = 0.5f;
        }
        while (burin_ios_validate_framebuffer_budget(w, h, sc, NULL, NULL, NULL) != 0 && (w > 1U || h > 1U)) {
            w = (w > 1U) ? (uint32_t)((double)w * 0.95) : 1U;
            h = (h > 1U) ? (uint32_t)((double)h * 0.95) : 1U;
            if (w == 0U) w = 1U;
            if (h == 0U) h = 1U;
        }
    }

    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
    if (out_scale) *out_scale = sc;
}

static uint32_t burin_ios_next_image_binding(uint32_t binding) {
    return (binding == UINT32_MAX) ? 1U : binding + 1U;
}

static void burin_ios_session_reset_fields(BurinIOSSession *s) {
    if (!s) return;
#if defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE
    if (s->view) [(id<BurinIOSViewLifetime>)s->view burinDetachResetSession:s];
#endif
    s->image_atlas = NULL;
    s->image_atlas_binding = burin_ios_next_image_binding(s->image_atlas_binding);
    if (s->rgba) {
        free(s->rgba);
        s->rgba = NULL;
    }
    s->rgba_cap = 0;
    s->fb_w = 0;
    s->fb_h = 0;
    s->gpu_instanced = 0;
    s->last_instances = NULL;
    s->last_instance_count = 0;
    if (s->action_surface) {
        burin_action_surface_destroy(s->action_surface);
        s->action_surface = NULL;
    }
    if (s->mobile) {
        burin_mobile_destroy(s->mobile);
        s->mobile = NULL;
    }
    if (s->atlas) {
        burin_atlas_destroy(s->atlas);
        s->atlas = NULL;
    }
    if (s->etch) {
        burin_etch_destroy(s->etch);
        s->etch = NULL;
    }
    if (s->kernel) {
        burin_kernel_destroy(s->kernel);
        s->kernel = NULL;
    }
    memset(&s->rt, 0, sizeof(s->rt));
    memset(&s->cfg, 0, sizeof(s->cfg));
    memset(&s->cb, 0, sizeof(s->cb));
    s->initialized = 0;
}

static int burin_ios_session_init_in_place(
    BurinIOSSession            *s,
    const BurinMobileConfig    *cfg,
    const BurinMobileCallbacks *cb
) {
    if (!s) return -1;
    if (cfg && cfg->orientation > (uint8_t)BURIN_ORIENTATION_PORTRAIT_UPSIDE_DN) {
        return -1;
    }
    uint32_t req_w = (cfg && cfg->width) ? cfg->width : 393U;
    uint32_t req_h = (cfg && cfg->height) ? cfg->height : 852U;
    if (req_w > BURIN_IOS_MAX_DIM || req_h > BURIN_IOS_MAX_DIM) {
        return -1;
    }
    float req_scale = (cfg && burin_ios_is_finite(cfg->scale_factor) &&
                       cfg->scale_factor >= 0.5f && cfg->scale_factor <= 4.0f)
                          ? cfg->scale_factor
                          : 3.0f;
    if (burin_ios_validate_framebuffer_budget(req_w, req_h, req_scale, NULL, NULL, NULL) != 0) {
        return -1;
    }

    BurinIOSSession next;
    memset(&next, 0, sizeof(next));

    if (cfg) next.cfg = *cfg;
    if (cb) {
        next.cb = *cb;
    } else if (g_ios_has_default_cb) {
        next.cb = g_ios_default_cb;
        if (!next.cfg.user_data) {
            next.cfg.user_data = g_ios_default_user_data;
        }
    }

    uint32_t width  = req_w;
    uint32_t height = req_h;
    float scale     = req_scale;

    next.rt.surface_id      = 1U;
    next.rt.width           = width;
    next.rt.height          = height;
    next.rt.scale_factor    = scale;
    next.rt.orientation     = next.cfg.orientation;
    next.rt.lifecycle_state = (uint8_t)BURIN_MOBILE_LIFECYCLE_FOREGROUND;
    next.rt.safe_area.top =
        (burin_ios_is_finite(next.cfg.safe_area.top) && next.cfg.safe_area.top >= 0.0f)
            ? next.cfg.safe_area.top
            : 0.0f;
    next.rt.safe_area.right =
        (burin_ios_is_finite(next.cfg.safe_area.right) && next.cfg.safe_area.right >= 0.0f)
            ? next.cfg.safe_area.right
            : 0.0f;
    next.rt.safe_area.bottom =
        (burin_ios_is_finite(next.cfg.safe_area.bottom) && next.cfg.safe_area.bottom >= 0.0f)
            ? next.cfg.safe_area.bottom
            : 0.0f;
    next.rt.safe_area.left =
        (burin_ios_is_finite(next.cfg.safe_area.left) && next.cfg.safe_area.left >= 0.0f)
            ? next.cfg.safe_area.left
            : 0.0f;

    uint32_t pw = 0, ph = 0;
    size_t   needed_bytes = 0;
    if (burin_ios_validate_framebuffer_budget(
            next.rt.width, next.rt.height, next.rt.scale_factor, &pw, &ph, &needed_bytes) != 0) {
        return -1;
    }

    next.kernel = burin_kernel_create(next.rt.width, next.rt.height);
    next.etch   = burin_etch_create(next.rt.width, next.rt.height);
    next.atlas  = burin_atlas_create();
    next.mobile         = burin_mobile_create(next.rt.width, next.rt.height, next.rt.scale_factor);
    next.action_surface = burin_action_surface_create(next.rt.surface_id);
    if (!next.kernel || !next.etch || !next.atlas || !next.mobile || !next.action_surface) {
        burin_ios_session_reset_fields(&next);
        return -1;
    }
    (void)burin_atlas_set_scale_factor(next.atlas, next.rt.scale_factor);
    (void)burin_mobile_set_safe_area_insets(
        next.mobile,
        &next.rt.safe_area,
        next.rt.orientation,
        next.rt.scale_factor
    );
    (void)burin_ios_send_viewport(&next, next.rt.width, next.rt.height, next.rt.scale_factor);

    next.fb_w          = pw;
    next.fb_h          = ph;
    next.gpu_instanced = (next.cfg.render_mode == (uint8_t)BURIN_MOBILE_RENDER_GPU_INSTANCED) ? 1U : 0U;
    next.cfg.render_mode = next.gpu_instanced
        ? (uint8_t)BURIN_MOBILE_RENDER_GPU_INSTANCED
        : (uint8_t)BURIN_MOBILE_RENDER_CPU_FB;
    if (!next.gpu_instanced) {
        next.rgba_cap = needed_bytes;
        next.rgba     = (uint8_t *)calloc(1U, next.rgba_cap);
        if (!next.rgba) {
            burin_ios_session_reset_fields(&next);
            return -2;
        }
    }

    next.initialized = 1U;
    if (s->initialized) {
        burin_ios_session_reset_fields(s);
    }
    next.image_atlas_binding = burin_ios_next_image_binding(s->image_atlas_binding);
    *s = next;
    if (s->cb.on_init) {
        s->cb.on_init(s->cfg.user_data);
    }
    return 0;
}

BurinIOSSession *burin_ios_session_create(
    const BurinMobileConfig    *cfg,
    const BurinMobileCallbacks *cb
) {
    BurinIOSSession *s = (BurinIOSSession *)calloc(1U, sizeof(BurinIOSSession));
    if (!s) return NULL;
    if (burin_ios_session_init_in_place(s, cfg, cb) != 0) {
        free(s);
        return NULL;
    }
    return s;
}

void burin_ios_session_destroy(BurinIOSSession *session) {
    if (!session) return;
    burin_ios_session_reset_fields(session);
    if (session != &g_ios_default_session) {
        free(session);
    }
}

void burin_ios_session_set_callbacks(
    BurinIOSSession            *session,
    const BurinMobileCallbacks *cb,
    void                       *user_data
) {
    if (!session || !session->initialized) return;
    if (cb) {
        session->cb = *cb;
    } else {
        memset(&session->cb, 0, sizeof(session->cb));
    }
    session->cfg.user_data = user_data;
    burin_ios_session_request_frame(session);
}

static int burin_ios_session_resize_internal(
    BurinIOSSession *s,
    uint32_t         width,
    uint32_t         height,
    float            scale_factor,
    uint8_t          orientation,
    int              sync_safe_area
) {
    if (!s || !s->initialized || width == 0 || height == 0 ||
        width > BURIN_IOS_MAX_DIM || height > BURIN_IOS_MAX_DIM) {
        return -1;
    }
    if (!burin_ios_is_finite(scale_factor) || orientation > (uint8_t)BURIN_ORIENTATION_PORTRAIT_UPSIDE_DN) {
        return -1;
    }
    float next_scale = (scale_factor >= 0.5f && scale_factor <= 4.0f)
                           ? scale_factor
                           : s->rt.scale_factor;
    uint32_t pw = 0, ph = 0;
    size_t   needed = 0;
    if (burin_ios_validate_framebuffer_budget(width, height, next_scale, &pw, &ph, &needed) != 0) {
        return -1;
    }
    if (!s->gpu_instanced && needed > s->rgba_cap) {
        uint8_t *next_buf = (uint8_t *)realloc(s->rgba, needed);
        if (!next_buf) return -2;
        s->rgba     = next_buf;
        s->rgba_cap = needed;
    }
    if (burin_ios_send_viewport(s, width, height, next_scale) != 0) {
        return -3;
    }
    s->rt.width        = width;
    s->rt.height       = height;
    s->rt.orientation  = orientation;
    s->rt.scale_factor = next_scale;
    s->fb_w            = pw;
    s->fb_h            = ph;
    if (s->atlas) {
        (void)burin_atlas_set_scale_factor(s->atlas, next_scale);
    }
    if (s->mobile) {
        (void)burin_mobile_resize(
            s->mobile,
            s->rt.width,
            s->rt.height,
            s->rt.scale_factor,
            s->rt.orientation
        );
        if (sync_safe_area) {
            (void)burin_mobile_set_safe_area_insets(
                s->mobile,
                &s->rt.safe_area,
                s->rt.orientation,
                s->rt.scale_factor
            );
        }
    }
    burin_ios_session_request_frame(s);
    return 0;
}

int burin_ios_session_resize(
    BurinIOSSession *s,
    uint32_t         width,
    uint32_t         height,
    float            scale_factor,
    uint8_t          orientation
) {
    return burin_ios_session_resize_internal(s, width, height, scale_factor, orientation, 1);
}

int burin_ios_session_needs_frame(const BurinIOSSession *s) {
    return s && s->initialized &&
        s->rt.lifecycle_state != (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND &&
        s->rt.lifecycle_state != (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED &&
        (!s->render_on_demand || s->frame_requested);
}

void burin_ios_session_request_frame(BurinIOSSession *s) {
    if (!s || !s->initialized) return;
    s->frame_requested = 1U;
#if defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE
    if (s->paused_for_idle && burin_ios_session_needs_frame(s)) {
        s->paused_for_idle = 0U;
        s->view.paused = NO;
    }
#endif
}

void burin_ios_session_set_render_on_demand(BurinIOSSession *s, uint8_t enabled) {
    if (!s || !s->initialized) return;
    s->render_on_demand = enabled ? 1U : 0U;
    burin_ios_session_request_frame(s);
}

#if defined(BURIN_IOS_FB_TEST) || (defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE)
/* Only the most recent submission can request a retry. A success newer than
 * any observed completion restores the budget even while later work is pending.
 * Rebinding invalidates queued completions; duplicate or stale completions cannot
 * grant retries or refill the budget. */
typedef struct {
    uint64_t generation, submitted, completed;
    uint8_t retries;
} BurinIOSPresentState;

static inline void burin_ios_present_bind(BurinIOSPresentState *state) {
    ++state->generation;
    state->submitted = 0;
    state->completed = 0;
    state->retries = 0;
}

static inline int burin_ios_present_complete(BurinIOSPresentState *state,
    uint64_t generation, uint64_t ticket, int failed) {
    if (generation != state->generation || !ticket || ticket > state->submitted ||
        ticket <= state->completed) return 0;
    state->completed = ticket;
    if (!failed) {
        state->retries = 0;
        return 0;
    }
    if (ticket != state->submitted || state->retries >= 3) return 0;
    ++state->retries;
    return 1;
}

/* Both Metal paths can temporarily lack a ring slot or drawable. Rebuild on
 * retry, since callback-owned GPU instances need not survive to another tick. */
static inline int burin_ios_can_idle_after_present(BurinIOSSession *s, int submitted) {
    if (!s->render_on_demand) return 0;
    if (!submitted) burin_ios_session_request_frame(s);
    return submitted && !s->frame_requested;
}
#endif

int burin_ios_session_step_frame(BurinIOSSession *s, uint64_t dt_ns) {
    if (!s || !s->initialized) return -1;
    if (!burin_ios_session_needs_frame(s)) return 0;
    /* Consume before invoking app code so its next request survives. */
    s->frame_requested = 0U;
    s->in_frame = 1U;

    uint32_t fb_w = s->fb_w ? s->fb_w : s->rt.width;
    uint32_t fb_h = s->fb_h ? s->fb_h : s->rt.height;
    const BurinInstance *instances = NULL;
    uint32_t instance_count = 0;
    s->last_instances      = NULL;
    s->last_instance_count = 0U;
    if (s->cb.on_frame) {
        uint8_t *cpu_fb = s->gpu_instanced ? NULL : s->rgba;
        if (cpu_fb) {
            (void)burin_rasterize_instances_bgra_premul_with_atlases(
                NULL,
                0U,
                s->atlas,
                s->image_atlas,
                cpu_fb,
                fb_w,
                fb_h,
                s->rt.scale_factor,
                0.067f, 0.075f, 0.090f, 1.0f
            );
        }
        s->cb.on_frame(
            s->cfg.user_data,
            s->rt.surface_id,
            s->rt.width,
            s->rt.height,
            s->rt.scale_factor,
            dt_ns,
            cpu_fb,
            &instances,
            &instance_count
        );
        if (!s->gpu_instanced && s->rgba && s->fb_w > 0U && s->fb_h > 0U && instances && instance_count > 0) {
            (void)burin_rasterize_instances_bgra_premul_with_atlases(
                instances,
                instance_count,
                s->atlas,
                s->image_atlas,
                s->rgba,
                s->fb_w,
                s->fb_h,
                s->rt.scale_factor,
                0.067f, 0.075f, 0.090f, 1.0f
            );
        }
    } else if (s->kernel) {
        instance_count = burin_kernel_step(s->kernel, dt_ns);
        instances      = burin_kernel_draw_list_ptr(s->kernel);
        if (!s->gpu_instanced && s->rgba && s->image_atlas) {
            /* The kernel raster has no image atlas input; rasterize its draw list instead. */
            (void)burin_rasterize_instances_bgra_premul_with_atlases(
                instances,
                instances ? instance_count : 0U,
                s->atlas,
                s->image_atlas,
                s->rgba,
                fb_w,
                fb_h,
                s->rt.scale_factor,
                0.067f, 0.075f, 0.090f, 1.0f
            );
        } else if (!s->gpu_instanced && s->rgba) {
            (void)burin_kernel_rasterize_bgra_premul_with_atlas(
                s->kernel,
                s->atlas,
                s->rgba,
                fb_w,
                fb_h,
                s->rt.scale_factor,
                1.0f
            );
        }
    }
    s->last_instances      = instances;
    s->last_instance_count = instance_count;
    burin_ios_drain_etch(s);
    s->in_frame = 0U;
    return (int)instance_count;
}

int burin_ios_session_inject_touch(BurinIOSSession *s, const BurinTouchPoint *touch) {
    if (!s || !s->initialized || !touch) return -1;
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
        if (s->rt.touches[i].touch_id == touch->touch_id && s->rt.touches[i].surface_id != 0) {
            slot_idx = (int)i;
            break;
        }
    }
    if (slot_idx < 0 && (touch->phase == (uint8_t)BURIN_TOUCH_PHASE_BEGAN || touch->phase == (uint8_t)BURIN_TOUCH_PHASE_MOVED)) {
        for (uint32_t i = 0; i < BURIN_MOBILE_MAX_TOUCH_POINTS; ++i) {
            if (s->rt.touches[i].surface_id == 0) {
                slot_idx = (int)i;
                break;
            }
        }
    }
    if (slot_idx < 0 && (touch->phase == (uint8_t)BURIN_TOUCH_PHASE_BEGAN || touch->phase == (uint8_t)BURIN_TOUCH_PHASE_MOVED)) {
        return -1;
    }

    if (slot_idx >= 0) {
        if (touch->phase == (uint8_t)BURIN_TOUCH_PHASE_ENDED ||
            touch->phase == (uint8_t)BURIN_TOUCH_PHASE_CANCELLED) {
            memset(&s->rt.touches[slot_idx], 0, sizeof(BurinTouchPoint));
        } else {
            s->rt.touches[slot_idx] = *touch;
            if (s->rt.touches[slot_idx].surface_id == 0) {
                s->rt.touches[slot_idx].surface_id = s->rt.surface_id;
            }
        }
    }

    uint8_t active = 0;
    for (uint32_t i = 0; i < BURIN_MOBILE_MAX_TOUCH_POINTS; ++i) {
        if (s->rt.touches[i].surface_id != 0) active += 1U;
    }
    s->rt.active_touch_count = active;

    if (s->mobile) {
        (void)burin_mobile_inject_touch(s->mobile, touch);
    }

    if (touch->is_primary) {
        uint8_t pkind = (uint8_t)BURIN_POINTER_MOVE;
        if (touch->phase == (uint8_t)BURIN_TOUCH_PHASE_BEGAN) pkind = (uint8_t)BURIN_POINTER_DOWN;
        else if (touch->phase == (uint8_t)BURIN_TOUCH_PHASE_ENDED || touch->phase == (uint8_t)BURIN_TOUCH_PHASE_CANCELLED) pkind = (uint8_t)BURIN_POINTER_UP;
        burin_ios_send_pointer(s, pkind, touch->logical_x, touch->logical_y);
    }

    burin_ios_session_request_frame(s);
    if (s->cb.on_touch) {
        s->cb.on_touch(s->cfg.user_data, touch);
    }
    return 0;
}

int burin_ios_session_inject_pinch(BurinIOSSession *s, const BurinPinchGesture *pinch) {
    if (!s || !s->initialized || !pinch) return -1;
    if (pinch->phase > (uint8_t)BURIN_GESTURE_PHASE_CANCELLED) return -1;
    if (!burin_ios_is_finite(pinch->focal_x) || !burin_ios_is_finite(pinch->focal_y) ||
        !burin_ios_is_finite(pinch->scale) || !burin_ios_is_finite(pinch->velocity)) {
        return -2;
    }
    if (pinch->scale <= 0.0f) return -2;
    if (s->mobile) {
        (void)burin_mobile_inject_pinch(s->mobile, pinch);
    }
    burin_ios_session_request_frame(s);
    if (s->cb.on_pinch) {
        s->cb.on_pinch(s->cfg.user_data, pinch);
    }
    return 0;
}

int burin_ios_session_inject_pan(BurinIOSSession *s, const BurinPanGesture *pan) {
    if (!s || !s->initialized || !pan) return -1;
    if (pan->phase > (uint8_t)BURIN_GESTURE_PHASE_CANCELLED) return -1;
    if (!burin_ios_is_finite(pan->translation_x) || !burin_ios_is_finite(pan->translation_y) ||
        !burin_ios_is_finite(pan->velocity_x) || !burin_ios_is_finite(pan->velocity_y)) {
        return -2;
    }
    if (s->mobile) {
        (void)burin_mobile_inject_pan(s->mobile, pan);
    }
    burin_ios_session_request_frame(s);
    if (s->cb.on_pan) {
        s->cb.on_pan(s->cfg.user_data, pan);
    }
    return 0;
}

void burin_ios_session_set_safe_area_insets(
    BurinIOSSession *s,
    float            top,
    float            right,
    float            bottom,
    float            left,
    uint8_t          orientation,
    float            scale_factor
) {
    if (!s || !s->initialized) return;
    s->rt.safe_area.top =
        (burin_ios_is_finite(top) && top >= 0.0f) ? top : 0.0f;
    s->rt.safe_area.right =
        (burin_ios_is_finite(right) && right >= 0.0f) ? right : 0.0f;
    s->rt.safe_area.bottom =
        (burin_ios_is_finite(bottom) && bottom >= 0.0f) ? bottom : 0.0f;
    s->rt.safe_area.left =
        (burin_ios_is_finite(left) && left >= 0.0f) ? left : 0.0f;
    if (orientation <= (uint8_t)BURIN_ORIENTATION_PORTRAIT_UPSIDE_DN) {
        s->rt.orientation = orientation;
    }
    if (burin_ios_is_finite(scale_factor) && scale_factor >= 0.5f && scale_factor <= 4.0f) {
        uint32_t pw = 0, ph = 0;
        size_t   needed = 0;
        if (burin_ios_validate_framebuffer_budget(
                s->rt.width, s->rt.height, scale_factor, &pw, &ph, &needed) == 0) {
            int buf_ok = 1;
            if (!s->gpu_instanced && needed > s->rgba_cap) {
                uint8_t *next_buf = (uint8_t *)realloc(s->rgba, needed);
                if (next_buf) {
                    s->rgba     = next_buf;
                    s->rgba_cap = needed;
                } else {
                    buf_ok = 0;
                }
            }
            if (buf_ok) {
                s->rt.scale_factor = scale_factor;
                s->fb_w            = pw;
                s->fb_h            = ph;
                if (s->atlas) {
                    (void)burin_atlas_set_scale_factor(s->atlas, scale_factor);
                }
            }
        }
    }
    if (s->mobile) {
        (void)burin_mobile_set_safe_area_insets(
            s->mobile,
            &s->rt.safe_area,
            s->rt.orientation,
            s->rt.scale_factor
        );
    }
    (void)burin_ios_send_viewport(s, s->rt.width, s->rt.height, s->rt.scale_factor);
    burin_ios_session_request_frame(s);
    if (s->cb.on_safe_area_changed) {
        s->cb.on_safe_area_changed(
            s->cfg.user_data,
            &s->rt.safe_area,
            s->rt.orientation,
            s->rt.scale_factor
        );
    }
}

void burin_ios_session_set_keyboard_inset(
    BurinIOSSession *s,
    float            bottom_inset_pt,
    uint8_t          visible
) {
    if (!s || !s->initialized) return;
    s->rt.keyboard_inset_bottom =
        (burin_ios_is_finite(bottom_inset_pt) && bottom_inset_pt >= 0.0f) ? bottom_inset_pt : 0.0f;
    s->rt.keyboard_visible = visible ? 1U : 0U;
    if (s->mobile) {
        (void)burin_mobile_set_keyboard_inset(
            s->mobile,
            s->rt.keyboard_inset_bottom,
            s->rt.keyboard_visible
        );
    }
    burin_ios_session_request_frame(s);
    if (s->cb.on_keyboard_inset) {
        s->cb.on_keyboard_inset(
            s->cfg.user_data,
            s->rt.keyboard_inset_bottom,
            s->rt.keyboard_visible
        );
    }
}

void burin_ios_session_set_ime_preedit(
    BurinIOSSession *s,
    const uint8_t   *utf8,
    uint32_t         len,
    uint32_t         cursor_offset
) {
    if (!s || !s->initialized) return;
    if (!utf8 && len > 0) return;
    if (s->mobile) {
        if (burin_mobile_set_ime_preedit(s->mobile, utf8, len, cursor_offset) != 0) {
            return;
        }
    }
    burin_ios_session_request_frame(s);
    if (s->cb.on_ime_preedit) {
        s->cb.on_ime_preedit(s->cfg.user_data, utf8, len, cursor_offset);
    }
}

void burin_ios_session_set_ime_commit(
    BurinIOSSession *s,
    const uint8_t   *utf8,
    uint32_t         len
) {
    if (!s || !s->initialized || !utf8 || len == 0) return;
    if (s->mobile) {
        int32_t rc = burin_mobile_commit_ime(s->mobile, utf8, len);
        if (rc == -3) {
            /* Only drain previously queued bytes when the new commit is valid UTF-8 and the queue is full. */
            uint8_t discard_buf[BURIN_MOBILE_MAX_IME_BYTES];
            uint32_t drain_n = (len <= BURIN_MOBILE_MAX_IME_BYTES) ? len : BURIN_MOBILE_MAX_IME_BYTES;
            (void)burin_mobile_consume_committed_ime(s->mobile, discard_buf, drain_n);
            rc = burin_mobile_commit_ime(s->mobile, utf8, len);
            if (rc == -3) {
                (void)burin_mobile_consume_committed_ime(s->mobile, NULL, 0U);
                rc = burin_mobile_commit_ime(s->mobile, utf8, len);
            }
        }
        if (rc < 0) return;
    }
    burin_ios_session_request_frame(s);
    if (s->cb.on_ime_commit) {
        s->cb.on_ime_commit(s->cfg.user_data, utf8, len);
        if (s->mobile) {
            (void)burin_mobile_consume_committed_ime(s->mobile, NULL, 0U);
        }
    }
}

void burin_ios_session_delete_committed_ime(
    BurinIOSSession *s,
    uint32_t         before_count,
    uint8_t          is_code_points
) {
    if (!s || !s->initialized || before_count == 0) return;
    uint8_t cp_flag = is_code_points ? 1U : 0U;
    if (s->mobile) {
        (void)burin_mobile_delete_committed_ime(s->mobile, before_count, cp_flag);
    }
    burin_ios_session_request_frame(s);
    if (s->cb.on_ime_delete) {
        s->cb.on_ime_delete(s->cfg.user_data, before_count, 0U, cp_flag);
    }
}

void burin_ios_session_set_lifecycle(BurinIOSSession *s, uint8_t lifecycle_state) {
    if (!s || !s->initialized) return;
    if (lifecycle_state > (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) return;
    if (lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_LOW_MEMORY) {
        /* Preserve BACKGROUND/TERMINATED state so background ticks do not resume on memory pressure. */
        if (s->rt.lifecycle_state != (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND &&
            s->rt.lifecycle_state != (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) {
            s->rt.lifecycle_state = lifecycle_state;
        }
    } else {
        s->rt.lifecycle_state = lifecycle_state;
    }

    if (lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_LOW_MEMORY ||
        lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND ||
        lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) {
        /* Clear active touches when app leaves foreground or hits memory pressure. */
        memset(s->rt.touches, 0, sizeof(s->rt.touches));
        s->rt.active_touch_count = 0;
    }
    if (s->mobile) {
        (void)burin_mobile_set_lifecycle(s->mobile, lifecycle_state);
    }
    burin_ios_session_request_frame(s);
    if (s->cb.on_lifecycle) {
        s->cb.on_lifecycle(s->cfg.user_data, lifecycle_state);
    }
}

void burin_ios_session_set_ime_caret(BurinIOSSession *s, float x, float y, float w, float h) {
    if (!s || !s->initialized) return;
    if (!burin_ios_is_finite(x) || !burin_ios_is_finite(y) ||
        !burin_ios_is_finite(w) || !burin_ios_is_finite(h)) {
        return;
    }
    if (s->rt.ime_caret_rect[0] == x && s->rt.ime_caret_rect[1] == y &&
        s->rt.ime_caret_rect[2] == w && s->rt.ime_caret_rect[3] == h) return;
    burin_ios_session_request_frame(s);
    s->rt.ime_caret_rect[0] = x;
    s->rt.ime_caret_rect[1] = y;
    s->rt.ime_caret_rect[2] = w;
    s->rt.ime_caret_rect[3] = h;
}

void burin_ios_session_get_usable_viewport(
    const BurinIOSSession *s,
    float                 *out_x,
    float                 *out_y,
    float                 *out_w,
    float                 *out_h
) {
    if (!s || !s->initialized) {
        if (out_x) *out_x = 0.0f;
        if (out_y) *out_y = 0.0f;
        if (out_w) *out_w = 0.0f;
        if (out_h) *out_h = 0.0f;
        return;
    }
    float top = s->rt.safe_area.top;
    float right = s->rt.safe_area.right;
    float bottom = s->rt.safe_area.bottom;
    if (s->rt.keyboard_visible && s->rt.keyboard_inset_bottom > bottom) {
        bottom = s->rt.keyboard_inset_bottom;
    }
    float left = s->rt.safe_area.left;
    float w = (float)s->rt.width - left - right;
    float h = (float)s->rt.height - top - bottom;
    if (out_x) *out_x = left;
    if (out_y) *out_y = top;
    if (out_w) *out_w = (w > 0.0f) ? w : 0.0f;
    if (out_h) *out_h = (h > 0.0f) ? h : 0.0f;
}

const uint8_t *burin_ios_session_framebuffer_bgra(
    const BurinIOSSession *s,
    uint32_t              *out_w,
    uint32_t              *out_h,
    size_t                *out_cap
) {
    if (!s || !s->initialized || !s->rgba) {
        if (out_w) *out_w = 0U;
        if (out_h) *out_h = 0U;
        if (out_cap) *out_cap = 0U;
        return NULL;
    }
    uint32_t fw = s->fb_w ? s->fb_w : s->rt.width;
    uint32_t fh = s->fb_h ? s->fb_h : s->rt.height;
    if (out_w) *out_w = fw;
    if (out_h) *out_h = fh;
    if (out_cap) *out_cap = s->rgba_cap;
    return s->rgba;
}

const BurinMobileRuntime *burin_ios_session_runtime_state(const BurinIOSSession *s) {
    if (!s) return NULL;
    return &s->rt;
}

int burin_ios_session_set_gpu_mode(BurinIOSSession *s, uint8_t enabled) {
    if (!s || !s->initialized) return -1;
    if (enabled) {
        if (!s->gpu_instanced) burin_ios_session_request_frame(s);
        if (s->rgba) {
            free(s->rgba);
            s->rgba = NULL;
        }
        s->rgba_cap        = 0;
        s->gpu_instanced   = 1U;
        s->cfg.render_mode = (uint8_t)BURIN_MOBILE_RENDER_GPU_INSTANCED;
        return 0;
    }
    {
        uint32_t pw = 0, ph = 0;
        size_t   needed = 0;
        if (burin_ios_validate_framebuffer_budget(
                s->rt.width, s->rt.height, s->rt.scale_factor, &pw, &ph, &needed) != 0) {
            return -1;
        }
        if (!s->rgba || s->rgba_cap < needed) {
            uint8_t *buf = s->rgba
                ? (uint8_t *)realloc(s->rgba, needed)
                : (uint8_t *)calloc(1U, needed);
            if (!buf) return -2;
            s->rgba     = buf;
            s->rgba_cap = needed;
        }
        s->fb_w = pw;
        s->fb_h = ph;
    }
    if (s->gpu_instanced) burin_ios_session_request_frame(s);
    s->gpu_instanced   = 0U;
    s->cfg.render_mode = (uint8_t)BURIN_MOBILE_RENDER_CPU_FB;
    return 0;
}

uint8_t burin_ios_session_is_gpu_mode(const BurinIOSSession *s) {
    if (!s || !s->initialized) return 0U;
    return s->gpu_instanced;
}

const BurinInstance *burin_ios_session_instances(
    const BurinIOSSession *s,
    uint32_t              *out_count
) {
    if (!s || !s->initialized) {
        if (out_count) *out_count = 0U;
        return NULL;
    }
    if (out_count) *out_count = s->last_instance_count;
    return s->last_instances;
}

BurinAtlasHandle *burin_ios_session_atlas(BurinIOSSession *s) {
    if (!s || !s->initialized) return NULL;
    return s->atlas;
}

int burin_ios_session_set_image_atlas(BurinIOSSession *s, const BurinImageAtlasHandle *images) {
    if (!s || !s->initialized) return -1;
    s->image_atlas = images;
    s->image_atlas_binding = burin_ios_next_image_binding(s->image_atlas_binding);
    burin_ios_session_request_frame(s);
    return 0;
}

/* Image atlas contents resident in one GPU frame-ring texture. uploaded == 0 after allocation,
 * session replacement, or unbind, so the next bound frame always re-uploads. */
typedef struct BurinIOSImageSlotKey {
    uint32_t binding;
    uint32_t generation;
    uint8_t  uploaded;
} BurinIOSImageSlotKey;

/* Selects the image atlas for one ring slot. Returns -1 when unbound (sample the empty texture),
 * -2 when a bound atlas is unreadable (never substitute the empty texture), 1 when the slot must
 * upload *out_px (straight RGBA8, *out_w x *out_h) and then store *out_key, or 0 when the slot
 * already holds this binding and generation. */
#if defined(__GNUC__) || defined(__clang__)
__attribute__((unused))
#endif
static int burin_ios_image_slot_select(
    const BurinIOSSession      *s,
    const BurinIOSImageSlotKey *slot,
    const uint8_t             **out_px,
    uint32_t                   *out_w,
    uint32_t                   *out_h,
    BurinIOSImageSlotKey       *out_key
) {
    if (!s || !s->initialized || !s->image_atlas) return -1;
    if (!slot || !out_px || !out_w || !out_h || !out_key) return -2;
    uint32_t w = 0U, h = 0U, gen = 0U;
    const uint8_t *px = burin_image_atlas_pixels_rgba(s->image_atlas, &w, &h, &gen);
    if (!px || w == 0U || h == 0U || w > BURIN_IMAGE_ATLAS_W || h > BURIN_IMAGE_ATLAS_H) return -2;
    *out_px = px;
    *out_w = w;
    *out_h = h;
    out_key->binding = s->image_atlas_binding;
    out_key->generation = gen;
    out_key->uploaded = 1U;
    return (slot->uploaded && slot->binding == out_key->binding && slot->generation == gen) ? 0 : 1;
}

BurinMobileHandle *burin_ios_session_mobile(BurinIOSSession *s) {
    if (!s || !s->initialized) return NULL;
    return s->mobile;
}

int burin_ios_session_load_ttf(
    BurinIOSSession *s,
    uint8_t          weight,
    const uint8_t   *ttf_bytes,
    uint32_t         ttf_len
) {
    if (!s || !s->initialized || !s->atlas || !ttf_bytes || ttf_len == 0U) return -1;
    int rc = (int)burin_atlas_load_ttf_slice(s->atlas, weight, ttf_bytes, ttf_len);
    if (rc >= 0) burin_ios_session_request_frame(s);
    return rc;
}

int burin_ios_load_system_fonts(BurinAtlasHandle *atlas) {
    if (!atlas) return -1;
#if defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE
    int loaded = 0;
    @autoreleasepool {
        /* 1. Try CoreText system UI font URL first (respects iOS version & Simulator runtime). */
        CTFontRef uiFont = CTFontCreateUIFontForLanguage(kCTFontUIFontSystem, 16.0, NULL);
        if (uiFont) {
            NSURL *url = CFBridgingRelease(CTFontCopyAttribute(uiFont, kCTFontURLAttribute));
            CFRelease(uiFont);
            if (url && url.isFileURL) {
                NSData *data = [NSData dataWithContentsOfURL:url];
                if (data && data.length > 0 && data.length <= UINT32_MAX) {
                    if (burin_atlas_load_ttf_slice(
                            atlas, BURIN_FONT_REGULAR, (const uint8_t *)data.bytes, (uint32_t)data.length) == 0) {
                        loaded++;
                    }
                }
            }
        }
        /* 2. Fallback to standard iOS system TTF paths for Regular / Bold weights. */
        NSArray<NSString *> *regularCandidates = @[
            @"/System/Library/Fonts/Core/SFUI.ttf",
            @"/System/Library/Fonts/CoreUI/SFUI.ttf",
            @"/System/Library/Fonts/Core/SFNS.ttf",
            @"/System/Library/Fonts/CoreAddition/Arial.ttf",
            @"/System/Library/Fonts/Core/HelveticaNeue.ttf"
        ];
        if (loaded == 0) {
            for (NSString *path in regularCandidates) {
                NSData *data = [NSData dataWithContentsOfFile:path];
                if (data && data.length > 0 && data.length <= UINT32_MAX) {
                    if (burin_atlas_load_ttf_slice(
                            atlas, BURIN_FONT_REGULAR, (const uint8_t *)data.bytes, (uint32_t)data.length) == 0) {
                        loaded++;
                        break;
                    }
                }
            }
        }
        NSArray<NSString *> *boldCandidates = @[
            @"/System/Library/Fonts/CoreAddition/ArialBold.ttf",
            @"/System/Library/Fonts/Core/SFUIBold.ttf"
        ];
        for (NSString *path in boldCandidates) {
            NSData *data = [NSData dataWithContentsOfFile:path];
            if (data && data.length > 0 && data.length <= UINT32_MAX) {
                if (burin_atlas_load_ttf_slice(
                        atlas, BURIN_FONT_BOLD, (const uint8_t *)data.bytes, (uint32_t)data.length) == 0) {
                    loaded++;
                    break;
                }
            }
        }
    }
    return loaded > 0 ? 0 : -2;
#else
    return -2;
#endif
}


BurinActionSurfaceHandle *burin_ios_session_action_surface(BurinIOSSession *s) {
    if (!s || !s->initialized) return NULL;
    return s->action_surface;
}

int burin_ios_session_publish_actions(
    BurinIOSSession       *s,
    const BurinActionDesc *actions,
    size_t                 action_count
) {
    if (!s || !s->initialized || !s->action_surface) return -1;
    if (!actions && action_count > 0U) return -1;
    if (burin_action_surface_publish(s->action_surface, actions, action_count) != 1) return -1;
    /* In-frame publication is projected by the current draw. */
    if (!s->in_frame) burin_ios_session_request_frame(s);
    return 0;
}

int burin_ios_session_poll_action(
    BurinIOSSession  *s,
    BurinActionEvent *out_event
) {
    if (!s || !s->initialized || !s->action_surface || !out_event) return -1;
    return (int)burin_action_surface_poll_validated(s->action_surface, out_event);
}

int burin_ios_session_replay_command_log(
    BurinIOSSession *s,
    const uint8_t   *wire_bytes,
    size_t           wire_len,
    uint32_t        *out_commands_applied,
    uint32_t        *out_frames_ticked,
    uint64_t        *out_state_hash
) {
    if (!s || !s->initialized || !s->mobile || !wire_bytes) return -1;

    uint32_t frame_count = 0U;
    int32_t vrc = burin_mobile_trace_validate_host_bytes(
        s->mobile, wire_bytes, wire_len, s->cb.on_ime_commit != NULL, &frame_count);
    if (vrc != 0) return (int)vrc;

    if (frame_count == 0U) {
        if (out_commands_applied) *out_commands_applied = 0U;
        if (out_frames_ticked) *out_frames_ticked = 0U;
        if (out_state_hash) *out_state_hash = burin_mobile_state_hash(s->mobile);
        return 0;
    }

    /* Pre-check iOS framebuffer budget and pre-grow CPU buffer before mutating session state. */
    uint32_t sim_w = s->rt.width;
    uint32_t sim_h = s->rt.height;
    size_t max_fb_needed = 0U;
    for (uint32_t i = 0U; i < frame_count; ++i) {
        BurinMobileTraceEvent ev;
        if (burin_mobile_trace_decode_frame(wire_bytes + (size_t)i * 128U, &ev) != 0) return -2;
        if (ev.kind == (uint8_t)BURIN_TRACE_EVENT_RESIZE) {
            uint32_t pw = 0U, ph = 0U;
            size_t needed = 0U;
            if (burin_ios_validate_framebuffer_budget(ev.width, ev.height, ev.scale_factor, &pw, &ph, &needed) != 0) {
                return -2;
            }
            sim_w = ev.width;
            sim_h = ev.height;
            if (needed > max_fb_needed) max_fb_needed = needed;
        } else if (ev.kind == (uint8_t)BURIN_TRACE_EVENT_SAFE_AREA) {
            uint32_t pw = 0U, ph = 0U;
            size_t needed = 0U;
            if (burin_ios_validate_framebuffer_budget(sim_w, sim_h, ev.scale_factor, &pw, &ph, &needed) != 0) {
                return -2;
            }
            if (needed > max_fb_needed) max_fb_needed = needed;
        }
    }
    if (!s->gpu_instanced && max_fb_needed > s->rgba_cap) {
        uint8_t *next_buf = (uint8_t *)realloc(s->rgba, max_fb_needed);
        if (!next_buf) return -2;
        s->rgba     = next_buf;
        s->rgba_cap = max_fb_needed;
    }

    /* Capture prior inset/keyboard state so baseline resets notify callbacks if no trace event overrides them. */
    const uint8_t prev_kb_visible       = s->rt.keyboard_visible;
    const float   prev_kb_inset         = s->rt.keyboard_inset_bottom;
    const BurinSafeAreaInsets prev_sa   = s->rt.safe_area;

    /* Reset mobile core and transient host runtime state to clean deterministic baseline. */
    (void)burin_mobile_reset_baseline(s->mobile);
    s->rt.orientation           = (uint8_t)BURIN_ORIENTATION_PORTRAIT;
    memset(&s->rt.safe_area, 0, sizeof(s->rt.safe_area));
    s->rt.keyboard_inset_bottom = 0.0f;
    s->rt.keyboard_visible      = 0U;
    memset(s->rt.touches, 0, sizeof(s->rt.touches));
    s->rt.active_touch_count    = 0U;
    memset(s->rt.ime_caret_rect, 0, sizeof(s->rt.ime_caret_rect));
    s->rt.lifecycle_state       = (uint8_t)BURIN_MOBILE_LIFECYCLE_FOREGROUND;

    uint32_t cmds       = 0U;
    uint32_t ticks      = 0U;
    int      saw_kb     = 0;
    int      saw_sa     = 0;
    for (uint32_t i = 0U; i < frame_count; ++i) {
        BurinMobileTraceEvent ev;
        (void)burin_mobile_trace_decode_frame(wire_bytes + (size_t)i * 128U, &ev);
        switch (ev.kind) {
            case BURIN_TRACE_EVENT_RESIZE:
                (void)burin_ios_session_resize_internal(
                    s, ev.width, ev.height, ev.scale_factor, ev.orientation, 0);
                cmds++;
                break;
            case BURIN_TRACE_EVENT_SAFE_AREA:
                burin_ios_session_set_safe_area_insets(
                    s,
                    ev.safe_area.top,
                    ev.safe_area.right,
                    ev.safe_area.bottom,
                    ev.safe_area.left,
                    ev.orientation,
                    ev.scale_factor
                );
                saw_sa = 1;
                cmds++;
                break;
            case BURIN_TRACE_EVENT_KEYBOARD:
                burin_ios_session_set_keyboard_inset(s, ev.keyboard_bottom_inset_pt, ev.keyboard_visible);
                saw_kb = 1;
                cmds++;
                break;
            case BURIN_TRACE_EVENT_TOUCH: {
                BurinTouchPoint pt = ev.touch;
                if (pt.surface_id == 0U) pt.surface_id = s->rt.surface_id;
                if (pt.surface_id == s->rt.surface_id) {
                    (void)burin_ios_session_inject_touch(s, &pt);
                } else {
                    (void)burin_mobile_inject_touch(s->mobile, &pt);
                    if (s->cb.on_touch) s->cb.on_touch(s->cfg.user_data, &pt);
                }
                cmds++;
                break;
            }
            case BURIN_TRACE_EVENT_PINCH: {
                BurinPinchGesture p = ev.pinch;
                if (p.surface_id == 0U) p.surface_id = s->rt.surface_id;
                if (p.surface_id == s->rt.surface_id) {
                    (void)burin_ios_session_inject_pinch(s, &p);
                } else {
                    (void)burin_mobile_inject_pinch(s->mobile, &p);
                    if (s->cb.on_pinch) s->cb.on_pinch(s->cfg.user_data, &p);
                }
                cmds++;
                break;
            }
            case BURIN_TRACE_EVENT_PAN: {
                BurinPanGesture p = ev.pan;
                if (p.surface_id == 0U) p.surface_id = s->rt.surface_id;
                if (p.surface_id == s->rt.surface_id) {
                    (void)burin_ios_session_inject_pan(s, &p);
                } else {
                    (void)burin_mobile_inject_pan(s->mobile, &p);
                    if (s->cb.on_pan) s->cb.on_pan(s->cfg.user_data, &p);
                }
                cmds++;
                break;
            }
            case BURIN_TRACE_EVENT_IME_PREEDIT:
                burin_ios_session_set_ime_preedit(s, ev.ime_bytes, ev.ime_len, ev.ime_cursor_offset);
                cmds++;
                break;
            case BURIN_TRACE_EVENT_IME_COMMIT:
                burin_ios_session_set_ime_commit(s, ev.ime_bytes, ev.ime_len);
                cmds++;
                break;
            case BURIN_TRACE_EVENT_LIFECYCLE:
                burin_ios_session_set_lifecycle(s, ev.lifecycle_state);
                cmds++;
                break;
            case BURIN_TRACE_EVENT_TICK:
                /* Explicit replay ticks must never coalesce. */
                burin_ios_session_request_frame(s);
                (void)burin_ios_session_step_frame(s, ev.dt_ns);
                cmds++;
                ticks++;
                break;
            case BURIN_TRACE_EVENT_INVOKE:
                if (s->action_surface) {
                    if (ev.invoke_action == 0U || ev.invoke_action == 2U) {
                        if (burin_action_surface_invoke_by_id(s->action_surface, ev.invoke_node_id, 2U) == 1) {
                            cmds++;
                        }
                    } else if (ev.invoke_action == 1U) {
                        if (ev.invoke_node_id != 0U) {
                            if (burin_action_surface_focus_by_id(s->action_surface, ev.invoke_node_id) == 1) {
                                cmds++;
                            }
                        } else if (burin_action_surface_navigate(
                                       s->action_surface, ev.invoke_value_i32 >= 0 ? 1 : -1) != 0U) {
                            cmds++;
                        }
                    }
                }
                break;
            default:
                break;
        }
    }

    if (!saw_sa &&
        (prev_sa.top != 0.0f || prev_sa.right != 0.0f || prev_sa.bottom != 0.0f || prev_sa.left != 0.0f) &&
        s->cb.on_safe_area_changed) {
        s->cb.on_safe_area_changed(s->cfg.user_data, &s->rt.safe_area, s->rt.orientation, s->rt.scale_factor);
    }
    if (!saw_kb && (prev_kb_visible != 0U || prev_kb_inset != 0.0f) && s->cb.on_keyboard_inset) {
        s->cb.on_keyboard_inset(s->cfg.user_data, 0.0f, 0U);
    }

    burin_ios_session_request_frame(s);
    if (out_commands_applied) *out_commands_applied = cmds;
    if (out_frames_ticked) *out_frames_ticked = ticks;
    if (out_state_hash) *out_state_hash = burin_mobile_state_hash(s->mobile);
    return 0;
}

int burin_ios_a11y_format_identifier(uint32_t action_id, char *out_buf, size_t out_cap) {
    if (action_id == 0U || !out_buf || out_cap == 0U) return -1;
    int n = snprintf(out_buf, out_cap, "burin.node.%u", (unsigned)action_id);
    if (n <= 0 || (size_t)n >= out_cap) {
        out_buf[0] = '\0';
        return -1;
    }
    return n;
}

int burin_ios_a11y_project_rect(
    const BurinActionItem *item,
    uint32_t               logical_w,
    uint32_t               logical_h,
    float                  view_w,
    float                  view_h,
    float                 *out_x,
    float                 *out_y,
    float                 *out_w,
    float                 *out_h
) {
    if (!item || logical_w == 0U || logical_h == 0U) return -1;
    if (!burin_ios_is_finite(view_w) || !burin_ios_is_finite(view_h) ||
        view_w <= 0.0f || view_h <= 0.0f) {
        return -1;
    }
    if (!burin_ios_is_finite(item->x) || !burin_ios_is_finite(item->y) ||
        !burin_ios_is_finite(item->width) || !burin_ios_is_finite(item->height) ||
        item->width <= 0.0f || item->height <= 0.0f) {
        return -1;
    }
    float sx = view_w / (float)logical_w;
    float sy = view_h / (float)logical_h;
    float x0 = item->x * sx;
    float y0 = item->y * sy;
    float x1 = (item->x + item->width) * sx;
    float y1 = (item->y + item->height) * sy;
    if (!burin_ios_is_finite(x0) || !burin_ios_is_finite(y0) ||
        !burin_ios_is_finite(x1) || !burin_ios_is_finite(y1)) {
        return -1;
    }
    if (x0 < 0.0f) x0 = 0.0f;
    if (y0 < 0.0f) y0 = 0.0f;
    if (x1 > view_w) x1 = view_w;
    if (y1 > view_h) y1 = view_h;
    float rw = x1 - x0;
    float rh = y1 - y0;
    if (rw <= 0.0f || rh <= 0.0f) return -1;
    if (out_x) *out_x = x0;
    if (out_y) *out_y = y0;
    if (out_w) *out_w = rw;
    if (out_h) *out_h = rh;
    return 0;
}

static uint64_t burin_ios_fnv1a_bytes(uint64_t h, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0; i < len; ++i) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

uint32_t burin_ios_a11y_trait_flags(const BurinActionItem *item) {
    if (!item) return 0U;
    uint32_t flags = BURIN_IOS_A11Y_TRAIT_BUTTON;
    if (item->checked) flags |= BURIN_IOS_A11Y_TRAIT_SELECTED;
    if (!item->enabled) flags |= BURIN_IOS_A11Y_TRAIT_NOT_ENABLED;
    return flags;
}

uint64_t burin_ios_a11y_content_hash(const BurinIOSSession *s) {
    if (!s || !s->initialized || !s->action_surface) return 0ULL;
    uint64_t h = 14695981039346656037ULL;
    uint64_t gen = burin_action_surface_generation(s->action_surface);
    uint32_t lw = s->rt.width;
    uint32_t lh = s->rt.height;
    size_t count = burin_action_surface_count(s->action_surface);
    uint64_t count_u64 = (uint64_t)count;
    h = burin_ios_fnv1a_bytes(h, &gen, sizeof(gen));
    h = burin_ios_fnv1a_bytes(h, &lw, sizeof(lw));
    h = burin_ios_fnv1a_bytes(h, &lh, sizeof(lh));
    h = burin_ios_fnv1a_bytes(h, &count_u64, sizeof(count_u64));
    for (size_t i = 0; i < count; ++i) {
        BurinActionItem item;
        if (burin_action_surface_get_item(s->action_surface, i, &item) != 1) continue;
        uint32_t x_bits = 0U, y_bits = 0U, w_bits = 0U, h_bits = 0U;
        memcpy(&x_bits, &item.x, sizeof(x_bits));
        memcpy(&y_bits, &item.y, sizeof(y_bits));
        memcpy(&w_bits, &item.width, sizeof(w_bits));
        memcpy(&h_bits, &item.height, sizeof(h_bits));
        h = burin_ios_fnv1a_bytes(h, &item.action_id, sizeof(item.action_id));
        h = burin_ios_fnv1a_bytes(h, &item.enabled, sizeof(item.enabled));
        h = burin_ios_fnv1a_bytes(h, &item.checked, sizeof(item.checked));
        h = burin_ios_fnv1a_bytes(h, &x_bits, sizeof(x_bits));
        h = burin_ios_fnv1a_bytes(h, &y_bits, sizeof(y_bits));
        h = burin_ios_fnv1a_bytes(h, &w_bits, sizeof(w_bits));
        h = burin_ios_fnv1a_bytes(h, &h_bits, sizeof(h_bits));
        size_t llen = (size_t)item.label_len;
        if (llen > sizeof(item.label_utf8)) llen = sizeof(item.label_utf8);
        h = burin_ios_fnv1a_bytes(h, &item.label_len, sizeof(item.label_len));
        if (llen > 0U) {
            h = burin_ios_fnv1a_bytes(h, item.label_utf8, llen);
        }
    }
    return h;
}

int burin_ios_a11y_activate(
    BurinIOSSession *s,
    uint32_t         action_id,
    uint64_t         expected_generation
) {
    if (!s || !s->initialized || !s->action_surface || action_id == 0U) return -1;
    if (burin_action_surface_generation(s->action_surface) != expected_generation) return 0;
    if (burin_action_surface_invoke_by_id(s->action_surface, action_id, 2U) != 1) return 0;
    burin_ios_session_request_frame(s);
    return 1;
}

int burin_ios_a11y_focus(
    BurinIOSSession *s,
    uint32_t         action_id,
    uint64_t         expected_generation
) {
    if (!s || !s->initialized || !s->action_surface) return -1;
    if (burin_action_surface_generation(s->action_surface) != expected_generation) return 0;
    int focused = burin_action_surface_focus_by_id(s->action_surface, action_id);
    if (action_id == 0U) {
        burin_ios_session_request_frame(s);
        return 0;
    }
    if (focused != 1) return 0;
    burin_ios_session_request_frame(s);
    return 1;
}

/* =========================================================================
 * Default Single-Host C Shim API (wraps g_ios_default_session)
 * ========================================================================= */

int burin_ios_host_init(const BurinMobileConfig *cfg, const BurinMobileCallbacks *cb) {
    BurinMobileCallbacks empty_cb;
    memset(&empty_cb, 0, sizeof(empty_cb));
    int rc = burin_ios_session_init_in_place(&g_ios_default_session, cfg, cb ? cb : &empty_cb);
    if (rc != 0) {
        return rc;
    }
    if (cb) {
        g_ios_default_cb = *cb;
        g_ios_default_user_data = cfg ? cfg->user_data : NULL;
        g_ios_has_default_cb = 1U;
    } else {
        memset(&g_ios_default_cb, 0, sizeof(g_ios_default_cb));
        g_ios_default_user_data = NULL;
        g_ios_has_default_cb = 0U;
    }
    return 0;
}

void burin_ios_host_set_default_callbacks(const BurinMobileCallbacks *cb, void *user_data) {
    if (cb) {
        g_ios_default_cb = *cb;
        g_ios_default_user_data = user_data;
        g_ios_has_default_cb = 1U;
    } else {
        memset(&g_ios_default_cb, 0, sizeof(g_ios_default_cb));
        g_ios_default_user_data = NULL;
        g_ios_has_default_cb = 0U;
    }
    if (g_ios_default_session.initialized) {
        burin_ios_session_set_callbacks(&g_ios_default_session, cb, user_data);
    }
}

void burin_ios_host_shutdown(void) {
    memset(&g_ios_default_cb, 0, sizeof(g_ios_default_cb));
    g_ios_default_user_data = NULL;
    g_ios_has_default_cb = 0U;
    burin_ios_session_reset_fields(&g_ios_default_session);
}

int burin_ios_host_resize(uint32_t width, uint32_t height, float scale_factor, uint8_t orientation) {
    return burin_ios_session_resize(&g_ios_default_session, width, height, scale_factor, orientation);
}

void burin_ios_host_set_render_on_demand(uint8_t enabled) {
    burin_ios_session_set_render_on_demand(&g_ios_default_session, enabled);
}

void burin_ios_host_request_frame(void) {
    burin_ios_session_request_frame(&g_ios_default_session);
}

int burin_ios_host_needs_frame(void) {
    return burin_ios_session_needs_frame(&g_ios_default_session);
}

int burin_ios_host_step_frame(uint64_t dt_ns) {
    return burin_ios_session_step_frame(&g_ios_default_session, dt_ns);
}

int burin_ios_host_inject_touch(const BurinTouchPoint *touch) {
    return burin_ios_session_inject_touch(&g_ios_default_session, touch);
}

int burin_ios_host_inject_pinch(const BurinPinchGesture *pinch) {
    return burin_ios_session_inject_pinch(&g_ios_default_session, pinch);
}

int burin_ios_host_inject_pan(const BurinPanGesture *pan) {
    return burin_ios_session_inject_pan(&g_ios_default_session, pan);
}

void burin_ios_host_set_safe_area_insets(
    float   top,
    float   right,
    float   bottom,
    float   left,
    uint8_t orientation,
    float   scale_factor
) {
    burin_ios_session_set_safe_area_insets(
        &g_ios_default_session,
        top,
        right,
        bottom,
        left,
        orientation,
        scale_factor
    );
}

void burin_ios_host_set_keyboard_inset(float bottom_inset_pt, uint8_t visible) {
    burin_ios_session_set_keyboard_inset(&g_ios_default_session, bottom_inset_pt, visible);
}

void burin_ios_host_set_ime_preedit(const uint8_t *utf8, uint32_t len, uint32_t cursor_offset) {
    burin_ios_session_set_ime_preedit(&g_ios_default_session, utf8, len, cursor_offset);
}

void burin_ios_host_set_ime_commit(const uint8_t *utf8, uint32_t len) {
    burin_ios_session_set_ime_commit(&g_ios_default_session, utf8, len);
}

void burin_ios_host_delete_committed_ime(uint32_t before_count, uint8_t is_code_points) {
    burin_ios_session_delete_committed_ime(&g_ios_default_session, before_count, is_code_points);
}

void burin_ios_host_set_lifecycle(uint8_t lifecycle_state) {
    burin_ios_session_set_lifecycle(&g_ios_default_session, lifecycle_state);
}

void burin_ios_host_set_ime_caret(float x, float y, float w, float h) {
    burin_ios_session_set_ime_caret(&g_ios_default_session, x, y, w, h);
}

int burin_ios_host_set_clipboard_utf8(const uint8_t *utf8, uint32_t len) {
    if (!g_ios_default_session.initialized || !utf8 || len == 0 || len >= BURIN_IOS_CLIPBOARD_CAP) return -1;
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
    if (!g_ios_default_session.initialized || !out_buf || cap == 0) return 0;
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
    burin_ios_session_get_usable_viewport(&g_ios_default_session, out_x, out_y, out_w, out_h);
}

const BurinMobileRuntime *burin_ios_host_runtime_state(void) {
    return burin_ios_session_runtime_state(&g_ios_default_session);
}

int burin_ios_host_set_gpu_mode(uint8_t enabled) {
    return burin_ios_session_set_gpu_mode(&g_ios_default_session, enabled);
}

const BurinInstance *burin_ios_host_instances(uint32_t *out_count) {
    return burin_ios_session_instances(&g_ios_default_session, out_count);
}

BurinAtlasHandle *burin_ios_host_atlas(void) {
    return burin_ios_session_atlas(&g_ios_default_session);
}

int burin_ios_host_set_image_atlas(const BurinImageAtlasHandle *images) {
    return burin_ios_session_set_image_atlas(&g_ios_default_session, images);
}

int burin_ios_host_load_ttf(uint8_t weight, const uint8_t *ttf_bytes, uint32_t ttf_len) {
    return burin_ios_session_load_ttf(&g_ios_default_session, weight, ttf_bytes, ttf_len);
}

int burin_ios_host_load_system_fonts(void) {
    return burin_ios_load_system_fonts(burin_ios_session_atlas(&g_ios_default_session));
}

BurinActionSurfaceHandle *burin_ios_host_action_surface(void) {
    return burin_ios_session_action_surface(&g_ios_default_session);
}

int burin_ios_host_publish_actions(const BurinActionDesc *actions, size_t action_count) {
    return burin_ios_session_publish_actions(&g_ios_default_session, actions, action_count);
}

int burin_ios_host_poll_action(BurinActionEvent *out_event) {
    return burin_ios_session_poll_action(&g_ios_default_session, out_event);
}

int burin_ios_host_replay_command_log(
    const uint8_t *wire_bytes,
    size_t         wire_len,
    uint32_t      *out_commands_applied,
    uint32_t      *out_frames_ticked,
    uint64_t      *out_state_hash
) {
    return burin_ios_session_replay_command_log(
        &g_ios_default_session,
        wire_bytes,
        wire_len,
        out_commands_applied,
        out_frames_ticked,
        out_state_hash
    );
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

typedef struct {
    float size[2];
    float atlas_size[2];
} BurinIOSViewportUniform;

#define BURIN_IOS_FRAME_RING 2U

@class BurinIOSMetalView;

@interface BurinIOSAccessibilityElement : UIAccessibilityElement
@property (nonatomic, assign) uint32_t actionId;
@property (nonatomic, assign) uint64_t generation;
@property (nonatomic, weak) BurinIOSMetalView *hostView;
@end

@interface BurinIOSMetalView : MTKView <MTKViewDelegate, UITextInput> {
    BurinIOSSession *_session;
    BOOL _ownsSession;
    id<MTLRenderPipelineState> _gpuPipeline;
    id<MTLRenderPipelineState> _gpuPipelineMultiplyPass1;
    id<MTLRenderPipelineState> _gpuPipelineMultiplyPass2;
    id<MTLBuffer> _instanceBufs[BURIN_IOS_FRAME_RING];
    uint32_t _instanceBufCaps[BURIN_IOS_FRAME_RING];
    id<MTLBuffer> _emptyCurveBuf;
    id<MTLBuffer> _emptyBandBuf;
    id<MTLTexture> _atlasTex[BURIN_IOS_FRAME_RING];
    uint32_t _atlasTexW[BURIN_IOS_FRAME_RING];
    uint32_t _atlasTexH[BURIN_IOS_FRAME_RING];
    uint32_t _uploadedAtlasGen[BURIN_IOS_FRAME_RING];
    id<MTLTexture> _imageTex;
    id<MTLTexture> _imageAtlasTex[BURIN_IOS_FRAME_RING];
    BurinIOSImageSlotKey _imageSlotKey[BURIN_IOS_FRAME_RING];
    id<MTLSamplerState> _sampler;
    id<MTLTexture> _uploadTextures[BURIN_IOS_FRAME_RING];
    uint32_t _uploadTexW[BURIN_IOS_FRAME_RING];
    uint32_t _uploadTexH[BURIN_IOS_FRAME_RING];
    uint32_t _frameRingIdx;
    BurinIOSPresentState _presentation;
    dispatch_semaphore_t _frameSema;
    NSString *_markedText;
    NSRange _markedRange;
    NSRange _selectedRange;
    UITextInputStringTokenizer *_tokenizer;
    uint32_t _lastFailedW;
    uint32_t _lastFailedH;
    float _lastFailedScale;
    NSArray<UIAccessibilityElement *> *_a11yElements;
    uint64_t _a11yCacheGen;
    uint64_t _a11yCacheContentHash;
    CGSize _a11yCacheBounds;
    uint32_t _a11yCacheLogicalW;
    uint32_t _a11yCacheLogicalH;
    uint64_t _lastA11yNotifiedGen;
    uint64_t _lastA11yNotifiedContentHash;
}
@property (nonatomic, assign) BOOL preferGpuInstanced;
@property (nonatomic, assign) CFTimeInterval lastFrameTime;
@property (nonatomic, assign) uintptr_t primaryTouchPtr;
@property (nonatomic, strong) id<MTLCommandQueue> commandQueue;
@property (nullable, nonatomic, weak) id<UITextInputDelegate> inputDelegate;
@property (nullable, nonatomic, copy) NSDictionary<NSAttributedStringKey, id> *markedTextStyle;

- (void)attachSession:(nullable BurinIOSSession *)session takeOwnership:(BOOL)takeOwnership;
- (nullable BurinIOSSession *)session;
@end

@implementation BurinIOSMetalView

@synthesize inputDelegate = _inputDelegate;
@synthesize markedTextStyle = _markedTextStyle;

- (CGPoint)burinMapViewPoint:(CGPoint)pt forRuntime:(const BurinMobileRuntime *)rt {
    CGSize bsz = self.bounds.size;
    if (!rt || rt->width == 0U || rt->height == 0U || bsz.width <= 0.0 || bsz.height <= 0.0) {
        return pt;
    }
    return CGPointMake(
        pt.x * ((CGFloat)rt->width / bsz.width),
        pt.y * ((CGFloat)rt->height / bsz.height)
    );
}

// Binding serials belong to one session, so a replacement must never match a resident upload.
- (void)burinInvalidateImageSlots {
    for (uint32_t i = 0; i < BURIN_IOS_FRAME_RING; ++i) {
        _imageSlotKey[i].uploaded = 0U;
    }
}

- (BOOL)burinGpuPipelinesReady {
    return _gpuPipeline && _gpuPipelineMultiplyPass1 && _gpuPipelineMultiplyPass2;
}

- (BurinIOSSession *)burinEnsureSession {
    if (_session && _session->initialized) {
        return _session;
    }
    BurinMobileConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    CGSize bsz = self.bounds.size;
    uint32_t req_w = (bsz.width > 1.0) ? (uint32_t)(bsz.width + 0.5) : 393U;
    uint32_t req_h = (bsz.height > 1.0) ? (uint32_t)(bsz.height + 0.5) : 852U;
    float req_scale = (self.contentScaleFactor > 0.0) ? (float)self.contentScaleFactor : 3.0f;
    burin_ios_clamp_view_budget(req_w, req_h, req_scale, &cfg.width, &cfg.height, &cfg.scale_factor);
    if (_lastFailedW == cfg.width && _lastFailedH == cfg.height && _lastFailedScale == cfg.scale_factor) {
        return NULL;
    }
    if (g_ios_has_default_cb) {
        cfg.user_data = g_ios_default_user_data;
    }
    if (_preferGpuInstanced && [self burinGpuPipelinesReady]) {
        cfg.render_mode = (uint8_t)BURIN_MOBILE_RENDER_GPU_INSTANCED;
    }
    const BurinMobileCallbacks *cb_ptr = g_ios_has_default_cb ? &g_ios_default_cb : NULL;
    burin_ios_present_bind(&_presentation);
    _session = burin_ios_session_create(&cfg, cb_ptr);
    _ownsSession = (_session != NULL);
    [self burinInvalidateImageSlots];
    if (_session) {
        _session->view = self;
        (void)burin_ios_load_system_fonts(burin_ios_session_atlas(_session));
        _lastFailedW = 0U;
        _lastFailedH = 0U;
        _lastFailedScale = 0.0f;
        if (_session->fb_w > 0U && _session->fb_h > 0U) {
            self.drawableSize = CGSizeMake((CGFloat)_session->fb_w, (CGFloat)_session->fb_h);
        }
    } else {
        _lastFailedW = cfg.width;
        _lastFailedH = cfg.height;
        _lastFailedScale = cfg.scale_factor;
    }
    return _session;
}

- (void)attachSession:(nullable BurinIOSSession *)session takeOwnership:(BOOL)takeOwnership {
    burin_ios_present_bind(&_presentation);
    if (_session && _session->view == self) {
        _session->view = nil;
        if (_session->paused_for_idle) self.paused = NO;
        _session->paused_for_idle = 0U;
    }
    if (_session && _session != session && _ownsSession) {
        burin_ios_session_destroy(_session);
    }
    _session = session;
    _ownsSession = takeOwnership;
    [self burinInvalidateImageSlots];
    if (_session) {
        _session->view = self;
        burin_ios_session_request_frame(_session);
    }
    _lastFailedW = 0U;
    _lastFailedH = 0U;
    _lastFailedScale = 0.0f;
    _a11yElements = nil;
    _a11yCacheGen = 0ULL;
    _a11yCacheContentHash = 0ULL;
    _a11yCacheBounds = CGSizeZero;
    _a11yCacheLogicalW = 0U;
    _a11yCacheLogicalH = 0U;
    _lastA11yNotifiedGen = 0ULL;
    _lastA11yNotifiedContentHash = 0ULL;
}

- (nullable BurinIOSSession *)session {
    return [self burinEnsureSession];
}

- (void)burinInitGpuPipeline:(id<MTLDevice>)device {
    if (!device) return;
    uint32_t shaderLen = 0U;
    const uint8_t *shaderBytes = burin_shader_metal_uber(&shaderLen);
    if (!shaderBytes || shaderLen == 0U) return;
    NSString *shaderSrc = [[NSString alloc] initWithBytes:shaderBytes
                                                   length:(NSUInteger)shaderLen
                                                 encoding:NSUTF8StringEncoding];
    if (!shaderSrc) return;
    NSError *err = nil;
    id<MTLLibrary> lib = [device newLibraryWithSource:shaderSrc options:nil error:&err];
    if (!lib) return;
    id<MTLFunction> vs = [lib newFunctionWithName:@"vs_main"];
    id<MTLFunction> fs = [lib newFunctionWithName:@"fs_main"];
    if (!vs || !fs) return;
    MTLRenderPipelineDescriptor *pd = [[MTLRenderPipelineDescriptor alloc] init];
    pd.vertexFunction = vs;
    pd.fragmentFunction = fs;
    pd.colorAttachments[0].pixelFormat = self.colorPixelFormat;
    pd.colorAttachments[0].blendingEnabled = YES;
    pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorSourceAlpha;
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    // Keep setup local under ARC so any failure leaves the CPU path intact.
    id<MTLRenderPipelineState> normal = [device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!normal) return;

    pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorDestinationColor;
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorZero;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOne;
    id<MTLRenderPipelineState> multiply1 = [device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!multiply1) return;

    pd.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOneMinusDestinationAlpha;
    pd.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
    pd.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
    pd.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
    id<MTLRenderPipelineState> multiply2 = [device newRenderPipelineStateWithDescriptor:pd error:&err];
    if (!multiply2) return;

    const uint32_t capacity = 4096U;
    id<MTLBuffer> buffers[BURIN_IOS_FRAME_RING];
    for (uint32_t i = 0; i < BURIN_IOS_FRAME_RING; ++i) {
        buffers[i] = [device newBufferWithLength:(NSUInteger)capacity * sizeof(BurinInstance)
                                         options:MTLResourceStorageModeShared];
        if (!buffers[i].contents) return;
    }
    id<MTLBuffer> curve = [device newBufferWithLength:64 options:MTLResourceStorageModeShared];
    id<MTLBuffer> band = [device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    if (!curve.contents || !band.contents) return;
    memset(curve.contents, 0, 64);
    memset(band.contents, 0, 256);

    MTLTextureDescriptor *itd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                   width:1
                                                                                  height:1
                                                                               mipmapped:NO];
    itd.usage = MTLTextureUsageShaderRead;
    id<MTLTexture> image = [device newTextureWithDescriptor:itd];
    if (!image) return;
    uint8_t zeroPx[4] = { 0, 0, 0, 0 };
    [image replaceRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0 withBytes:zeroPx bytesPerRow:4];
    MTLSamplerDescriptor *sd = [[MTLSamplerDescriptor alloc] init];
    sd.minFilter = MTLSamplerMinMagFilterLinear;
    sd.magFilter = MTLSamplerMinMagFilterLinear;
    id<MTLSamplerState> sampler = [device newSamplerStateWithDescriptor:sd];
    if (!sampler) return;

    for (uint32_t i = 0; i < BURIN_IOS_FRAME_RING; ++i) {
        _instanceBufs[i] = buffers[i];
        _instanceBufCaps[i] = capacity;
        _uploadedAtlasGen[i] = 0U;
    }
    _emptyCurveBuf = curve;
    _emptyBandBuf = band;
    _imageTex = image;
    _sampler = sampler;
    _gpuPipelineMultiplyPass1 = multiply1;
    _gpuPipelineMultiplyPass2 = multiply2;
    _gpuPipeline = normal;
    [self burinInvalidateImageSlots];
}

- (instancetype)initWithFrame:(CGRect)frameRect device:(id<MTLDevice>)device {
    self = [super initWithFrame:frameRect device:device];
    if (self) {
        _session = NULL;
        _ownsSession = NO;
        self.multipleTouchEnabled = YES;
        self.framebufferOnly = NO;
        self.colorPixelFormat = MTLPixelFormatBGRA8Unorm;
        self.delegate = self;
        self.lastFrameTime = CACurrentMediaTime();
        self.primaryTouchPtr = 0;
        _frameRingIdx = 0;
        _frameSema = dispatch_semaphore_create(BURIN_IOS_FRAME_RING);
        _markedText = nil;
        _markedRange = NSMakeRange(NSNotFound, 0);
        _selectedRange = NSMakeRange(0, 0);
        _tokenizer = [[UITextInputStringTokenizer alloc] initWithTextInput:self];
        if (device) {
            self.commandQueue = [device newCommandQueue];
            if (self.commandQueue) [self burinInitGpuPipeline:device];
        }
        (void)[self burinEnsureSession];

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
    if (_session && _session->view == self) {
        _session->view = nil;
        _session->paused_for_idle = 0U;
    }
    if (_session && _ownsSession) {
        burin_ios_session_destroy(_session);
    }
    _session = NULL;
    _ownsSession = NO;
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
    _selectedRange = NSMakeRange(0, 0);
    BurinIOSSession *s = [self burinEnsureSession];
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (s && utf8 && utf8.length > 0) {
        burin_ios_session_set_ime_commit(s, (const uint8_t *)utf8.bytes, (uint32_t)utf8.length);
    }
}

- (void)deleteBackward {
    BurinIOSSession *s = [self burinEnsureSession];
    if (s) {
        burin_ios_session_delete_committed_ime(s, 1U, 1U);
    }
}

/* =========================================================================
 * UITextInput Conformance (CJK / Dead-Key Preedit & Caret Positioning)
 * ========================================================================= */

- (nullable NSString *)textInRange:(UITextRange *)range {
    if (!_markedText || ![range isKindOfClass:[BurinTextRange class]]) return @"";
    NSRange r = ((BurinTextRange *)range).range;
    if (r.location >= _markedText.length) return @"";
    NSUInteger len = r.length;
    if (len > _markedText.length - r.location) {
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
    BurinIOSSession *s = [self burinEnsureSession];
    if (!markedText || markedText.length == 0) {
        _markedText = nil;
        _markedRange = NSMakeRange(NSNotFound, 0);
        _selectedRange = NSMakeRange(0, 0);
        if (s) {
            burin_ios_session_set_ime_preedit(s, NULL, 0U, 0U);
        }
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
    NSUInteger maxLen = _markedText.length - loc;
    NSUInteger len = (selectedRange.location != NSNotFound && selectedRange.length <= maxLen)
                         ? selectedRange.length
                         : maxLen;
    _selectedRange = NSMakeRange(loc, len);

    NSData *utf8 = [_markedText dataUsingEncoding:NSUTF8StringEncoding];
    NSUInteger cursorBytes = [[_markedText substringToIndex:loc] lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (s && utf8) {
        burin_ios_session_set_ime_preedit(
            s,
            (const uint8_t *)utf8.bytes,
            (uint32_t)utf8.length,
            (uint32_t)cursorBytes
        );
    }
}

- (void)unmarkText {
    BurinIOSSession *s = [self burinEnsureSession];
    if (_markedText && _markedText.length > 0) {
        NSData *utf8 = [_markedText dataUsingEncoding:NSUTF8StringEncoding];
        if (s && utf8 && utf8.length > 0) {
            burin_ios_session_set_ime_commit(s, (const uint8_t *)utf8.bytes, (uint32_t)utf8.length);
        }
    } else if (s) {
        burin_ios_session_set_ime_preedit(s, NULL, 0U, 0U);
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
    const BurinMobileRuntime *rt = burin_ios_session_runtime_state([self burinEnsureSession]);
    if (!rt) return CGRectZero;
    return CGRectMake(
        (CGFloat)rt->ime_caret_rect[0],
        (CGFloat)rt->ime_caret_rect[1],
        (CGFloat)rt->ime_caret_rect[2],
        (CGFloat)rt->ime_caret_rect[3]
    );
}

- (CGRect)caretRectForPosition:(UITextPosition *)position {
    (void)position;
    const BurinMobileRuntime *rt = burin_ios_session_runtime_state([self burinEnsureSession]);
    if (!rt) return CGRectZero;
    return CGRectMake(
        (CGFloat)rt->ime_caret_rect[0],
        (CGFloat)rt->ime_caret_rect[1],
        (CGFloat)rt->ime_caret_rect[2],
        (CGFloat)rt->ime_caret_rect[3]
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
    BurinIOSSession *s = [self burinEnsureSession];
    if (!s) return;
    const BurinMobileRuntime *rt = burin_ios_session_runtime_state(s);
    CGPoint loc = [self burinMapViewPoint:[rec locationInView:self] forRuntime:rt];
    BurinPinchGesture pinch;
    memset(&pinch, 0, sizeof(pinch));
    pinch.surface_id = (rt && rt->surface_id) ? rt->surface_id : 1U;
    pinch.phase      = burin_ios_gesture_phase(rec.state);
    pinch.focal_x    = (float)loc.x;
    pinch.focal_y    = (float)loc.y;
    pinch.scale      = (rec.scale > 0.0) ? (float)rec.scale : 1.0f;
    pinch.velocity   = (float)rec.velocity;
    (void)burin_ios_session_inject_pinch(s, &pinch);
}

- (void)burinHandlePan:(UIPanGestureRecognizer *)rec {
    BurinIOSSession *s = [self burinEnsureSession];
    if (!s) return;
    const BurinMobileRuntime *rt = burin_ios_session_runtime_state(s);
    CGPoint tr  = [self burinMapViewPoint:[rec translationInView:self] forRuntime:rt];
    CGPoint vel = [self burinMapViewPoint:[rec velocityInView:self] forRuntime:rt];
    BurinPanGesture pan;
    memset(&pan, 0, sizeof(pan));
    pan.surface_id    = (rt && rt->surface_id) ? rt->surface_id : 1U;
    pan.phase         = burin_ios_gesture_phase(rec.state);
    pan.finger_count  = (uint8_t)(rec.numberOfTouches > 10U ? 10U : rec.numberOfTouches);
    pan.translation_x = (float)tr.x;
    pan.translation_y = (float)tr.y;
    pan.velocity_x    = (float)vel.x;
    pan.velocity_y    = (float)vel.y;
    (void)burin_ios_session_inject_pan(s, &pan);
}

- (void)burinDispatchTouches:(NSSet<UITouch *> *)touches phase:(BurinTouchPhase)phase {
    BurinIOSSession *s = [self burinEnsureSession];
    if (!s) return;
    const BurinMobileRuntime *rt = burin_ios_session_runtime_state(s);
    for (UITouch *touch in touches) {
        uintptr_t ptr = (uintptr_t)(__bridge const void *)touch;
        if (phase == BURIN_TOUCH_PHASE_BEGAN && self.primaryTouchPtr == 0) {
            self.primaryTouchPtr = ptr;
        }
        uint8_t isPrimary = (ptr == self.primaryTouchPtr) ? 1U : 0U;

        CGPoint loc = [self burinMapViewPoint:[touch locationInView:self] forRuntime:rt];
        BurinTouchPoint pt;
        memset(&pt, 0, sizeof(pt));
        pt.touch_id   = (uint32_t)(ptr & 0xFFFFFFFFU);
        pt.surface_id = (rt && rt->surface_id) ? rt->surface_id : 1U;
        pt.phase      = (uint8_t)phase;
        pt.is_primary = isPrimary;
        pt.logical_x  = (float)loc.x;
        pt.logical_y  = (float)loc.y;
        pt.pressure   = (touch.maximumPossibleForce > 0.0)
                            ? (float)(touch.force / touch.maximumPossibleForce)
                            : 1.0f;
        pt.radius_px  = (float)touch.majorRadius;
        (void)burin_ios_session_inject_touch(s, &pt);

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
    BurinIOSSession *s = [self burinEnsureSession];
    if (!s) return;
    UIEdgeInsets insets = self.safeAreaInsets;
    burin_ios_session_set_safe_area_insets(
        s,
        (float)insets.top,
        (float)insets.right,
        (float)insets.bottom,
        (float)insets.left,
        [self burinCurrentOrientation],
        (float)self.contentScaleFactor
    );
}

- (void)burinKeyboardWillChange:(NSNotification *)note {
    BurinIOSSession *s = [self burinEnsureSession];
    if (!s) return;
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
    burin_ios_session_set_keyboard_inset(s, (float)overlap, overlap > 0.0 ? 1U : 0U);
}

- (void)burinKeyboardWillHide:(NSNotification *)note {
    (void)note;
    BurinIOSSession *s = [self burinEnsureSession];
    if (s) {
        burin_ios_session_set_keyboard_inset(s, 0.0f, 0U);
    }
}

- (void)burinDidEnterBackground:(NSNotification *)note {
    (void)note;
    self.primaryTouchPtr = 0;
    BurinIOSSession *s = [self burinEnsureSession];
    if (s) {
        burin_ios_session_set_lifecycle(s, (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND);
    }
}

- (void)burinWillEnterForeground:(NSNotification *)note {
    (void)note;
    BurinIOSSession *s = [self burinEnsureSession];
    if (s) {
        burin_ios_session_set_lifecycle(s, (uint8_t)BURIN_MOBILE_LIFECYCLE_FOREGROUND);
    }
}

- (void)burinDidReceiveMemoryWarning:(NSNotification *)note {
    (void)note;
    self.primaryTouchPtr = 0;
    BurinIOSSession *s = [self burinEnsureSession];
    if (s) {
        burin_ios_session_set_lifecycle(s, (uint8_t)BURIN_MOBILE_LIFECYCLE_LOW_MEMORY);
    }
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
    BurinIOSSession *s = [self burinEnsureSession];
    if (!s) return;
    CGFloat scale = self.contentScaleFactor > 0.0 ? self.contentScaleFactor : 1.0;
    CGSize bsz = self.bounds.size;
    uint32_t req_w = (bsz.width > 1.0) ? (uint32_t)(bsz.width + 0.5) : (uint32_t)(size.width / scale + 0.5);
    uint32_t req_h = (bsz.height > 1.0) ? (uint32_t)(bsz.height + 0.5) : (uint32_t)(size.height / scale + 0.5);
    if (req_w == 0U || req_h == 0U) return;
    uint32_t clamped_w = 0U, clamped_h = 0U;
    float clamped_scale = (float)scale;
    burin_ios_clamp_view_budget(req_w, req_h, (float)scale, &clamped_w, &clamped_h, &clamped_scale);
    (void)burin_ios_session_resize(s, clamped_w, clamped_h, clamped_scale, [self burinCurrentOrientation]);
    if (s->fb_w > 0U && s->fb_h > 0U) {
        CGSize clamped = CGSizeMake((CGFloat)s->fb_w, (CGFloat)s->fb_h);
        // MetalKit can notify before its getter reflects the incoming size.
        // Comparing the getter here can recursively set the same size.
        if (!CGSizeEqualToSize(size, clamped)) {
            view.drawableSize = clamped;
        }
    }
}

// Session teardown and Metal completion state are owned by the view thread.
- (void)burinDetachResetSession:(BurinIOSSession *)session {
    if (_session != session) return;
    burin_ios_present_bind(&_presentation);
    session->view = nil;
    if (session->paused_for_idle) self.paused = NO;
    session->paused_for_idle = 0U;
    _session = NULL;
    _ownsSession = NO;
    [self burinInvalidateImageSlots];
}

- (void)burinTrackCompletion:(id<MTLCommandBuffer>)buffer semaphore:(dispatch_semaphore_t)sema {
    uint64_t generation = _presentation.generation;
    uint64_t ticket = ++_presentation.submitted;
    __weak BurinIOSMetalView *weakSelf = self;
    [buffer addCompletedHandler:^(id<MTLCommandBuffer> completed) {
        if (sema) dispatch_semaphore_signal(sema);
        BOOL failed = completed.status == MTLCommandBufferStatusError;
        dispatch_async(dispatch_get_main_queue(), ^{
            BurinIOSMetalView *owner = weakSelf;
            if (!owner || generation != owner->_presentation.generation) return;
            BurinIOSSession *live = owner->_session;
            if (!live || !live->initialized || live->view != owner) return;
            if (burin_ios_present_complete(&owner->_presentation, generation, ticket, failed))
                burin_ios_session_request_frame(live);
        });
    }];
}

- (void)drawInMTKView:(MTKView *)view {
    BurinIOSSession *s = [self burinEnsureSession];
    if (!burin_ios_session_needs_frame(s)) return;
    CFTimeInterval now = CACurrentMediaTime();
    CFTimeInterval dt = now - self.lastFrameTime;
    if (dt < 0.0) dt = 0.0;
    if (dt > 0.1) dt = 0.1;
    self.lastFrameTime = now;

    if (![self burinGpuPipelinesReady] && burin_ios_session_is_gpu_mode(s)) {
        if (burin_ios_session_set_gpu_mode(s, 0U) != 0) return;
    }

    if (burin_ios_session_step_frame(s, (uint64_t)(dt * 1e9)) < 0) return;

    BurinActionSurfaceHandle *a11ySurf = burin_ios_session_action_surface(s);
    if (a11ySurf) {
        uint64_t gen = burin_action_surface_generation(a11ySurf);
        uint64_t contentHash = burin_ios_a11y_content_hash(s);
        if (gen != _lastA11yNotifiedGen || contentHash != _lastA11yNotifiedContentHash) {
            BOOL hadPrev = (_lastA11yNotifiedContentHash != 0ULL || _lastA11yNotifiedGen != 0ULL);
            _lastA11yNotifiedGen = gen;
            _lastA11yNotifiedContentHash = contentHash;
            if (hadPrev || burin_action_surface_count(a11ySurf) > 0U) {
                [self burinRebuildAccessibilityElements];
                UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, nil);
            }
        }
    }

    BOOL submitted = [self burinPresentSession:s inView:view];
    if (burin_ios_can_idle_after_present(s, submitted) && !view.paused) {
        s->paused_for_idle = 1U;
        view.paused = YES;
    }
}

- (BOOL)burinPresentSession:(BurinIOSSession *)s inView:(MTKView *)view {
    if (burin_ios_session_is_gpu_mode(s)) {
        if (![self burinGpuPipelinesReady] || !self.commandQueue || !self.device) return NO;
        const BurinMobileRuntime *rt = burin_ios_session_runtime_state(s);
        if (!rt || rt->width == 0U || rt->height == 0U) return NO;
        // State, accessibility and input advance above. Never wait for the GPU
        // on the UI thread or acquire a drawable without a free ring slot.
        dispatch_semaphore_t sema = _frameSema;
        if (sema && dispatch_semaphore_wait(sema, DISPATCH_TIME_NOW) != 0) return NO;
        MTLRenderPassDescriptor *rpd = view.currentRenderPassDescriptor;
        id<CAMetalDrawable> drawable = view.currentDrawable;
        if (!rpd || !drawable) {
            if (sema) dispatch_semaphore_signal(sema);
            return NO;
        }
        uint32_t ringSlot = _frameRingIdx % BURIN_IOS_FRAME_RING;

        uint32_t aw = 0U, ah = 0U, agen = 0U;
        const uint8_t *atlasPx = burin_atlas_pixels_r8(burin_ios_session_atlas(s), &aw, &ah, &agen);
        if (atlasPx && aw > 0U && ah > 0U) {
            if (!_atlasTex[ringSlot] || _atlasTexW[ringSlot] != aw || _atlasTexH[ringSlot] != ah) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                                                                              width:aw
                                                                                             height:ah
                                                                                          mipmapped:NO];
                td.usage = MTLTextureUsageShaderRead;
                _atlasTex[ringSlot] = [self.device newTextureWithDescriptor:td];
                _atlasTexW[ringSlot] = aw;
                _atlasTexH[ringSlot] = ah;
                _uploadedAtlasGen[ringSlot] = 0U;
            }
            if (_atlasTex[ringSlot] && agen != _uploadedAtlasGen[ringSlot]) {
                [_atlasTex[ringSlot] replaceRegion:MTLRegionMake2D(0, 0, aw, ah)
                                       mipmapLevel:0
                                         withBytes:atlasPx
                                       bytesPerRow:(NSUInteger)aw];
                _uploadedAtlasGen[ringSlot] = agen;
            }
        }

        // Holding the semaphore means this slot's previous command buffer has completed,
        // so its RGBA8 image texture can be rewritten. replaceRegion copies the borrowed
        // texels synchronously; no GPU work ever references the caller's atlas.
        id<MTLTexture> imageTex = _imageTex;
        const uint8_t *imagePx = NULL;
        uint32_t iw = 0U, ih = 0U;
        BurinIOSImageSlotKey imageKey = { 0U, 0U, 0U };
        int imageSel = burin_ios_image_slot_select(s, &_imageSlotKey[ringSlot], &imagePx, &iw, &ih, &imageKey);
        if (imageSel == -1) {
            _imageAtlasTex[ringSlot] = nil;
            _imageSlotKey[ringSlot].uploaded = 0U;
        } else {
            if (imageSel >= 0 && (!_imageAtlasTex[ringSlot] || _imageAtlasTex[ringSlot].width != (NSUInteger)iw ||
                                  _imageAtlasTex[ringSlot].height != (NSUInteger)ih)) {
                MTLTextureDescriptor *itd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                               width:iw
                                                                                              height:ih
                                                                                           mipmapped:NO];
                itd.usage = MTLTextureUsageShaderRead;
                _imageAtlasTex[ringSlot] = [self.device newTextureWithDescriptor:itd];
                _imageSlotKey[ringSlot].uploaded = 0U;
                imageSel = 1;
            }
            // A bound atlas never presents through the empty texture. Release the ring slot
            // unsubmitted and retry on a later tick with the slot marked stale.
            if (imageSel < 0 || !_imageAtlasTex[ringSlot]) {
                _imageSlotKey[ringSlot].uploaded = 0U;
                if (sema) dispatch_semaphore_signal(sema);
                return NO;
            }
            if (imageSel == 1) {
                [_imageAtlasTex[ringSlot] replaceRegion:MTLRegionMake2D(0, 0, iw, ih)
                                            mipmapLevel:0
                                              withBytes:imagePx
                                            bytesPerRow:(NSUInteger)iw * 4U];
                _imageSlotKey[ringSlot] = imageKey;
            }
            imageTex = _imageAtlasTex[ringSlot];
        }

        uint32_t instCount = 0U;
        uint32_t drawCount = 0U;
        BurinInstance *drawInsts = NULL;
        const BurinInstance *insts = burin_ios_session_instances(s, &instCount);
        if (instCount > BURIN_IOS_MAX_INSTANCES) instCount = BURIN_IOS_MAX_INSTANCES;
        if (instCount > 0U && insts) {
            if (!_instanceBufs[ringSlot] || _instanceBufCaps[ringSlot] < instCount) {
                uint32_t nextCap = instCount;
                _instanceBufs[ringSlot] = [self.device newBufferWithLength:(NSUInteger)nextCap * sizeof(BurinInstance)
                                                                   options:MTLResourceStorageModeShared];
                _instanceBufCaps[ringSlot] = _instanceBufs[ringSlot] ? nextCap : 0U;
            }
            drawInsts = (BurinInstance *)_instanceBufs[ringSlot].contents;
            if (drawInsts) {
                for (uint32_t i = 0U; i < instCount; ++i) {
                    uint32_t k = insts[i].kind;
                    /* Filter out bezier_glyph (7, requires populated curve/band buffers) and unknown kinds (>8). */
                    if (k <= 8U && k != 7U) {
                        drawInsts[drawCount++] = insts[i];
                    }
                }
            }
        }

        id<MTLCommandBuffer> cmdBuf = [self.commandQueue commandBuffer];
        if (!cmdBuf) {
            if (sema) dispatch_semaphore_signal(sema);
            return NO;
        }
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].clearColor = MTLClearColorMake(0.067, 0.075, 0.090, 1.0);
        id<MTLRenderCommandEncoder> enc = [cmdBuf renderCommandEncoderWithDescriptor:rpd];
        if (!enc || (instCount && !drawInsts) ||
            (drawCount && (!_atlasTex[ringSlot] || !imageTex || !_sampler))) {
            [enc endEncoding];
            if (sema) dispatch_semaphore_signal(sema);
            return NO;
        }
        if (drawCount > 0U) {
            BurinIOSViewportUniform vp = {
                .size = { (float)rt->width, (float)rt->height },
                .atlas_size = {
                    (float)(_atlasTexW[ringSlot] ? _atlasTexW[ringSlot] : 1024U),
                    (float)(_atlasTexH[ringSlot] ? _atlasTexH[ringSlot] : 1024U)
                },
            };
            [enc setRenderPipelineState:_gpuPipeline];
            [enc setVertexBytes:&vp length:sizeof(vp) atIndex:0];
            [enc setVertexBuffer:_instanceBufs[ringSlot] offset:0 atIndex:1];
            [enc setFragmentBytes:&vp length:sizeof(vp) atIndex:0];
            [enc setFragmentBuffer:_instanceBufs[ringSlot] offset:0 atIndex:1];
            [enc setFragmentBuffer:_emptyCurveBuf offset:0 atIndex:2];
            [enc setFragmentBuffer:_emptyBandBuf offset:0 atIndex:3];
            [enc setFragmentTexture:_atlasTex[ringSlot] atIndex:0];
            [enc setFragmentTexture:imageTex atIndex:1];
            [enc setFragmentSamplerState:_sampler atIndex:0];
            uint32_t runStart = 0U;
            while (runStart < drawCount) {
                int isMul = (drawInsts[runStart].kind == BURIN_INSTANCE_KIND_IMAGE &&
                             (drawInsts[runStart].flags & BURIN_INSTANCE_FLAG_BLEND_MULTIPLY) != 0U);
                if (isMul) {
                    [enc setRenderPipelineState:_gpuPipelineMultiplyPass1];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                            vertexStart:0
                            vertexCount:4
                          instanceCount:1
                           baseInstance:runStart];
                    [enc setRenderPipelineState:_gpuPipelineMultiplyPass2];
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                            vertexStart:0
                            vertexCount:4
                          instanceCount:1
                           baseInstance:runStart];
                    [enc setRenderPipelineState:_gpuPipeline];
                    runStart += 1U;
                } else {
                    uint32_t runEnd = runStart + 1U;
                    while (runEnd < drawCount &&
                           !(drawInsts[runEnd].kind == BURIN_INSTANCE_KIND_IMAGE &&
                             (drawInsts[runEnd].flags & BURIN_INSTANCE_FLAG_BLEND_MULTIPLY) != 0U)) {
                        runEnd += 1U;
                    }
                    [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip
                            vertexStart:0
                            vertexCount:4
                          instanceCount:(runEnd - runStart)
                           baseInstance:runStart];
                    runStart = runEnd;
                }
            }
        }
        [enc endEncoding];
        [self burinTrackCompletion:cmdBuf semaphore:sema];
        [cmdBuf presentDrawable:drawable];
        [cmdBuf commit];
        _frameRingIdx += 1U;
        return YES;
    }

    uint32_t fw = 0, fh = 0;
    size_t rgba_cap = 0;
    const uint8_t *rgba = burin_ios_session_framebuffer_bgra(s, &fw, &fh, &rgba_cap);
    if (!self.commandQueue || !self.device || !rgba) return NO;
    if (fw == 0 || fh == 0 || (size_t)fw * (size_t)fh * 4U > rgba_cap) return NO;
    if (view.drawableSize.width != (CGFloat)fw || view.drawableSize.height != (CGFloat)fh) {
        view.drawableSize = CGSizeMake((CGFloat)fw, (CGFloat)fh);
    }
    dispatch_semaphore_t sema = _frameSema;
    if (sema && dispatch_semaphore_wait(sema, DISPATCH_TIME_NOW) != 0) return NO;
    id<CAMetalDrawable> drawable = view.currentDrawable;
    if (!drawable || drawable.texture.width != (NSUInteger)fw || drawable.texture.height != (NSUInteger)fh) {
        if (sema) dispatch_semaphore_signal(sema);
        return NO;
    }
    uint32_t ringSlot = _frameRingIdx % BURIN_IOS_FRAME_RING;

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
        return NO;
    }

    [tex replaceRegion:MTLRegionMake2D(0, 0, fw, fh)
           mipmapLevel:0
             withBytes:rgba
           bytesPerRow:(NSUInteger)fw * 4U];

    id<MTLCommandBuffer> cmdBuf = [self.commandQueue commandBuffer];
    if (!cmdBuf) {
        if (sema) dispatch_semaphore_signal(sema);
        return NO;
    }

    id<MTLBlitCommandEncoder> blit = [cmdBuf blitCommandEncoder];
    if (!blit) {
        if (sema) dispatch_semaphore_signal(sema);
        return NO;
    }
    {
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
    [self burinTrackCompletion:cmdBuf semaphore:sema];
    [cmdBuf presentDrawable:drawable];
    [cmdBuf commit];
    _frameRingIdx += 1U;
    return YES;
}

/* =========================================================================
 * UIAccessibilityContainer Projection (VoiceOver / XCUITest)
 * ========================================================================= */

- (BOOL)isAccessibilityElement {
    return NO;
}

- (NSArray<UIAccessibilityElement *> *)burinRebuildAccessibilityElements {
    BurinIOSSession *s = [self burinEnsureSession];
    if (!s) return @[];
    BurinActionSurfaceHandle *surf = burin_ios_session_action_surface(s);
    if (!surf) return @[];
    uint64_t gen = burin_action_surface_generation(surf);
    uint64_t contentHash = burin_ios_a11y_content_hash(s);
    const BurinMobileRuntime *rt = burin_ios_session_runtime_state(s);
    uint32_t logicalW = (rt && rt->width > 0U) ? rt->width : 1U;
    uint32_t logicalH = (rt && rt->height > 0U) ? rt->height : 1U;
    CGSize bsz = self.bounds.size;
    if (_a11yElements &&
        _a11yCacheGen == gen &&
        _a11yCacheContentHash == contentHash &&
        _a11yCacheBounds.width == bsz.width &&
        _a11yCacheBounds.height == bsz.height &&
        _a11yCacheLogicalW == logicalW &&
        _a11yCacheLogicalH == logicalH) {
        return _a11yElements;
    }
    size_t count = burin_action_surface_count(surf);
    NSMutableDictionary<NSNumber *, BurinIOSAccessibilityElement *> *existingById = nil;
    if (_a11yCacheGen == gen && _a11yElements.count > 0) {
        existingById = [NSMutableDictionary dictionaryWithCapacity:_a11yElements.count];
        for (UIAccessibilityElement *existing in _a11yElements) {
            if ([existing isKindOfClass:[BurinIOSAccessibilityElement class]]) {
                BurinIOSAccessibilityElement *be = (BurinIOSAccessibilityElement *)existing;
                existingById[@(be.actionId)] = be;
            }
        }
    }
    NSMutableArray<UIAccessibilityElement *> *out = [NSMutableArray arrayWithCapacity:(NSUInteger)count];

    for (size_t i = 0; i < count; ++i) {
        BurinActionItem item;
        if (burin_action_surface_get_item(surf, i, &item) != 1) continue;
        float px = 0.0f, py = 0.0f, pw = 0.0f, ph = 0.0f;
        if (burin_ios_a11y_project_rect(
                &item, logicalW, logicalH, (float)bsz.width, (float)bsz.height, &px, &py, &pw, &ph) != 0) {
            continue;
        }
        NSNumber *key = @(item.action_id);
        BurinIOSAccessibilityElement *el = existingById[key];
        if (!el) {
            el = [[BurinIOSAccessibilityElement alloc] initWithAccessibilityContainer:self];
            el.actionId = item.action_id;
            el.generation = gen;
        } else {
            [existingById removeObjectForKey:key];
        }
        el.hostView = self;

        size_t labelLen = (size_t)item.label_len;
        if (labelLen > sizeof(item.label_utf8)) labelLen = sizeof(item.label_utf8);
        NSString *label = [[NSString alloc] initWithBytes:item.label_utf8
                                                   length:(NSUInteger)labelLen
                                                 encoding:NSUTF8StringEncoding];
        el.accessibilityLabel = label ? label : @"";

        char idBuf[32];
        if (burin_ios_a11y_format_identifier(item.action_id, idBuf, sizeof(idBuf)) > 0) {
            el.accessibilityIdentifier = [NSString stringWithUTF8String:idBuf];
        }
        el.accessibilityFrameInContainerSpace =
            CGRectMake((CGFloat)px, (CGFloat)py, (CGFloat)pw, (CGFloat)ph);

        uint32_t tf = burin_ios_a11y_trait_flags(&item);
        UIAccessibilityTraits traits = UIAccessibilityTraitNone;
        if (tf & BURIN_IOS_A11Y_TRAIT_BUTTON) traits |= UIAccessibilityTraitButton;
        if (tf & BURIN_IOS_A11Y_TRAIT_SELECTED) traits |= UIAccessibilityTraitSelected;
        if (tf & BURIN_IOS_A11Y_TRAIT_NOT_ENABLED) traits |= UIAccessibilityTraitNotEnabled;
        el.accessibilityTraits = traits;

        [out addObject:el];
    }

    _a11yElements = [out copy];
    _a11yCacheGen = gen;
    _a11yCacheContentHash = contentHash;
    _a11yCacheBounds = bsz;
    _a11yCacheLogicalW = logicalW;
    _a11yCacheLogicalH = logicalH;
    return _a11yElements;
}

- (nullable NSArray *)accessibilityElements {
    return [self burinRebuildAccessibilityElements];
}

- (NSInteger)accessibilityElementCount {
    return (NSInteger)[self burinRebuildAccessibilityElements].count;
}

- (nullable id)accessibilityElementAtIndex:(NSInteger)index {
    NSArray<UIAccessibilityElement *> *els = [self burinRebuildAccessibilityElements];
    if (index < 0 || (NSUInteger)index >= els.count) return nil;
    return els[(NSUInteger)index];
}

- (NSInteger)indexOfAccessibilityElement:(id)element {
    NSArray<UIAccessibilityElement *> *els = [self burinRebuildAccessibilityElements];
    NSUInteger idx = [els indexOfObject:element];
    return (idx == NSNotFound) ? NSNotFound : (NSInteger)idx;
}

@end

@implementation BurinIOSAccessibilityElement

- (BOOL)accessibilityActivate {
    BurinIOSMetalView *host = self.hostView;
    if (!host) return NO;
    BurinIOSSession *s = [host session];
    if (!s) return NO;
    return burin_ios_a11y_activate(s, self.actionId, self.generation) == 1;
}

- (void)accessibilityElementDidBecomeFocused {
    BurinIOSMetalView *host = self.hostView;
    if (!host) return;
    BurinIOSSession *s = [host session];
    if (!s) return;
    (void)burin_ios_a11y_focus(s, self.actionId, self.generation);
}

@end

#endif /* defined(__APPLE__) && defined(__OBJC__) && TARGET_OS_IPHONE */
