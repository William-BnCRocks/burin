/*
 * Burin Android Native Host Shim (C11 / JNI / SurfaceView / Choreographer / WindowInsets / InputConnection)
 *
 * Bridges Android SurfaceView + Choreographer frame ticks, multi-touch MotionEvent pointers,
 * ScaleGestureDetector pinch-zoom, pan gestures, WindowInsets (display cutouts + system bars + IME),
 * InputConnection UTF-8 composing/commit/delete text, and Activity/Fragment lifecycle transitions
 * directly to libburin.a (`include/burin.h` and `include/burin_mobile.h`).
 */

#include "burin_android_host.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__ANDROID__) || (defined(__has_include) && __has_include(<jni.h>))
#include <jni.h>
#define BURIN_ANDROID_HAS_JNI 1
#endif

#define BURIN_ANDROID_MAX_DIM 8192U
#define BURIN_ANDROID_MAX_INSTANCES 16384U

/* A CPU buffer lent to an on_frame callback, linked through reentrant frames. */
typedef struct BurinAndroidLoan {
    uint8_t                 *pixels;
    uint8_t                  retired;
    struct BurinAndroidLoan *outer;
} BurinAndroidLoan;

struct BurinAndroidSession {
    BurinMobileRuntime   rt;
    BurinMobileConfig    cfg;
    BurinMobileCallbacks cb;
    uint8_t              initialized;
    uint8_t              low_memory;
    uint8_t              surface_attached;
    uint8_t              gpu_instanced;

    BurinHandle         *kernel;
    EtchHandle          *etch;
    BurinAtlasHandle    *atlas;
    /* Borrowed; never destroyed here. The binding serial changes on every bind, unbind, and reset
     * so (binding, generation) identifies texels even when two handles share a generation. */
    const BurinImageAtlasHandle *image_atlas;
    uint32_t                     image_atlas_binding;
    BurinMobileHandle        *mobile;
    BurinActionSurfaceHandle *action_surface;
    uint32_t             a11y_focused_action_id;
    uint8_t             *rgba;
    size_t               rgba_cap;
    uint64_t             rgba_generation;
    BurinAndroidLoan    *rgba_loans;
    uint8_t              physical_callback_framebuffer;
    const BurinInstance *last_instances;
    uint32_t             last_instance_count;
    BurinInstance       *history;
    uint32_t             history_count, history_capacity, history_atlas;
    uint32_t             history_image_binding, history_image;
    uint8_t              history_valid, damage_pending;
};

static BurinAndroidSession  g_and_default_session;
static BurinMobileCallbacks g_and_default_cb;
static void                *g_and_default_user_data = NULL;
static uint8_t              g_and_has_default_cb    = 0;

static int burin_android_is_finite(float v) {
    return (v == v) && ((v - v) == 0.0f);
}

/* Match the iOS backing-store budget. Reject before changing logical state.
 * Recompute from the runtime so replay, mode changes and callbacks can't leave
 * cached pixel dimensions pointing past a resized buffer. */
static size_t burin_android_framebuffer_size(
    uint32_t w, uint32_t h, float scale, uint32_t *out_w, uint32_t *out_h
) {
    if (!w || !h || w > BURIN_ANDROID_MAX_DIM || h > BURIN_ANDROID_MAX_DIM ||
        !burin_android_is_finite(scale) || scale < 0.5f || scale > 4.0f) return 0;
    uint32_t pw = (uint32_t)((double)w * scale + 0.5);
    uint32_t ph = (uint32_t)((double)h * scale + 0.5);
    if (!pw || !ph || pw > BURIN_ANDROID_MAX_PHYSICAL_DIM || ph > BURIN_ANDROID_MAX_PHYSICAL_DIM ||
        pw > BURIN_ANDROID_MAX_FRAMEBUFFER_BYTES / 4U / ph) return 0;
    if (out_w) *out_w = pw;
    if (out_h) *out_h = ph;
    return (size_t)pw * ph * 4U;
}

static size_t burin_android_cpu_size(const BurinAndroidSession *s, uint32_t *w, uint32_t *h) {
    return burin_android_framebuffer_size(s->rt.width, s->rt.height, s->rt.scale_factor, w, h);
}

/* Admission covers every row the CPU callback can write, as well as display
 * pixels. A physical-only kernel or opted-in writer needs no logical backing. */
static size_t burin_android_cpu_admission(uint32_t w, uint32_t h, float scale, int logical_callback) {
    size_t physical = burin_android_framebuffer_size(w, h, scale, NULL, NULL);
    if (!physical) return 0;
    if (!logical_callback) return physical;
    size_t logical = burin_android_framebuffer_size(w, h, 1, NULL, NULL);
    return logical ? (logical > physical ? logical : physical) : 0;
}

static size_t burin_android_session_cpu_admission(const BurinAndroidSession *s, uint32_t w, uint32_t h, float scale) {
    return burin_android_cpu_admission(w, h, scale, s->cb.on_frame && !s->physical_callback_framebuffer);
}

/* An inset-only safe-area event keeps the physical framebuffer, so it needs no
 * logical backing; density changes and the next tick still check the writer. */
static size_t burin_android_safe_area_admission(
    const BurinAndroidSession *s, uint32_t w, uint32_t h, float scale, float next_scale
) {
    uint32_t pw = 0, ph = 0, next_pw = 0, next_ph = 0;
    size_t physical = burin_android_framebuffer_size(w, h, scale, &pw, &ph);
    size_t next = burin_android_framebuffer_size(w, h, next_scale, &next_pw, &next_ph);
    if (physical && next && pw == next_pw && ph == next_ph) return next;
    return burin_android_session_cpu_admission(s, w, h, next_scale);
}

static int burin_android_rgba_lent(const BurinAndroidSession *s, const uint8_t *pixels) {
    for (const BurinAndroidLoan *loan = s->rgba_loans; pixels && loan; loan = loan->outer)
        if (loan->pixels == pixels) return 1;
    return 0;
}

/* A callback may keep writing its buffer after replacing it. Defer the free
 * until every frame borrowing it returns; generation checks drop its pixels. */
static void burin_android_retire_rgba(BurinAndroidSession *s, uint8_t *pixels) {
    int lent = 0;
    for (BurinAndroidLoan *loan = s->rgba_loans; pixels && loan; loan = loan->outer)
        if (loan->pixels == pixels) lent = loan->retired = 1;
    if (!lent) free(pixels);
}

static int burin_android_reserve_rgba(BurinAndroidSession *s, size_t bytes) {
    if (!bytes || bytes > BURIN_ANDROID_MAX_FRAMEBUFFER_BYTES) return -1;
    if (bytes <= s->rgba_cap) return 0;
    const int lent = burin_android_rgba_lent(s, s->rgba);
    uint8_t *next = (uint8_t *)(lent ? malloc(bytes) : realloc(s->rgba, bytes));
    if (!next) return -2;
    if (lent) {
        memcpy(next, s->rgba, s->rgba_cap);
        burin_android_retire_rgba(s, s->rgba);
    }
    // A copy immediately after resize must never expose uninitialized pixels.
    memset(next + s->rgba_cap, 0, bytes - s->rgba_cap);
    s->rgba = next;
    s->rgba_generation++;
    s->rgba_cap = bytes;
    return 0;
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

static void burin_android_drain_etch(BurinAndroidSession *s) {
    if (!s || !s->etch) return;
    uint8_t resp[128];
    while (burin_etch_pop_response(s->etch, resp) == 1) {
    }
}

static int burin_android_send_viewport(
    BurinAndroidSession *s,
    uint32_t             w,
    uint32_t             h,
    float                scale_factor
) {
    if (!s || !s->kernel || w == 0 || h == 0 || w > BURIN_ANDROID_MAX_DIM || h > BURIN_ANDROID_MAX_DIM) {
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
    return burin_kernel_ingest(s->kernel, (const uint8_t *)&frame);
}

static void burin_android_send_pointer(BurinAndroidSession *s, uint8_t kind, float x, float y) {
    if (!s || !s->kernel || !burin_android_is_finite(x) || !burin_android_is_finite(y)) return;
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
    (void)burin_kernel_ingest(s->kernel, (const uint8_t *)&frame);
}

static uint32_t burin_android_next_image_binding(uint32_t binding) {
    return (binding == UINT32_MAX) ? 1U : binding + 1U;
}

static void burin_android_session_reset_fields(BurinAndroidSession *s) {
    if (!s) return;
    s->image_atlas = NULL;
    s->image_atlas_binding = burin_android_next_image_binding(s->image_atlas_binding);
    if (s->rgba) {
        burin_android_retire_rgba(s, s->rgba);
        s->rgba = NULL;
        s->rgba_generation++;
    }
    s->rgba_cap = 0;
    s->physical_callback_framebuffer = 0;
    free(s->history);
    s->history = NULL;
    s->history_capacity = 0;
    s->history_valid = s->damage_pending = 0;
    s->last_instances = NULL;
    s->last_instance_count = 0;
    if (s->action_surface) {
        burin_action_surface_destroy(s->action_surface);
        s->action_surface = NULL;
    }
    s->a11y_focused_action_id = 0U;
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
    s->low_memory = 0;
    s->surface_attached = 0;
    s->gpu_instanced = 0;
    s->initialized = 0;
}

static int burin_android_session_init_in_place(
    BurinAndroidSession        *s,
    const BurinMobileConfig    *cfg,
    const BurinMobileCallbacks *cb
) {
    if (!s) return -1;
    if (cfg && cfg->orientation > (uint8_t)BURIN_ORIENTATION_PORTRAIT_UPSIDE_DN) {
        return -1;
    }
    uint32_t req_w = (cfg && cfg->width) ? cfg->width : 412U;
    uint32_t req_h = (cfg && cfg->height) ? cfg->height : 915U;
    if (req_w > BURIN_ANDROID_MAX_DIM || req_h > BURIN_ANDROID_MAX_DIM) {
        return -1;
    }

    float scale = (cfg && burin_android_is_finite(cfg->scale_factor) &&
                   cfg->scale_factor >= 0.5f && cfg->scale_factor <= 4.0f)
                      ? cfg->scale_factor
                      : 2.75f;
    const BurinMobileCallbacks *initial_cb = cb ? cb : g_and_has_default_cb ? &g_and_default_cb : NULL;
    size_t bytes = burin_android_cpu_admission(req_w, req_h, scale, initial_cb && initial_cb->on_frame);
    if (!bytes && (!cfg || cfg->render_mode != BURIN_MOBILE_RENDER_GPU_INSTANCED)) return -1;

    if (s->initialized) {
        burin_android_session_reset_fields(s);
    }

    memset(&s->rt, 0, sizeof(s->rt));
    memset(&s->cfg, 0, sizeof(s->cfg));
    memset(&s->cb, 0, sizeof(s->cb));
    s->low_memory = 0;
    s->surface_attached = 0;
    s->physical_callback_framebuffer = 0;

    if (cfg) s->cfg = *cfg;
    if (cb) {
        s->cb = *cb;
    } else if (g_and_has_default_cb) {
        s->cb = g_and_default_cb;
        if (!s->cfg.user_data) {
            s->cfg.user_data = g_and_default_user_data;
        }
    }

    uint32_t width  = req_w;
    uint32_t height = req_h;

    s->rt.surface_id      = 1U;
    s->rt.width           = width;
    s->rt.height          = height;
    s->rt.scale_factor    = scale;
    s->rt.orientation     = s->cfg.orientation;
    s->rt.lifecycle_state = (uint8_t)BURIN_MOBILE_LIFECYCLE_FOREGROUND;
    s->rt.safe_area.top =
        (burin_android_is_finite(s->cfg.safe_area.top) && s->cfg.safe_area.top >= 0.0f)
            ? s->cfg.safe_area.top
            : 0.0f;
    s->rt.safe_area.right =
        (burin_android_is_finite(s->cfg.safe_area.right) && s->cfg.safe_area.right >= 0.0f)
            ? s->cfg.safe_area.right
            : 0.0f;
    s->rt.safe_area.bottom =
        (burin_android_is_finite(s->cfg.safe_area.bottom) && s->cfg.safe_area.bottom >= 0.0f)
            ? s->cfg.safe_area.bottom
            : 0.0f;
    s->rt.safe_area.left =
        (burin_android_is_finite(s->cfg.safe_area.left) && s->cfg.safe_area.left >= 0.0f)
            ? s->cfg.safe_area.left
            : 0.0f;

    s->kernel = burin_kernel_create(s->rt.width, s->rt.height);
    s->etch   = burin_etch_create(s->rt.width, s->rt.height);
    s->atlas  = burin_atlas_create();
    s->mobile         = burin_mobile_create(s->rt.width, s->rt.height, s->rt.scale_factor);
    s->action_surface = burin_action_surface_create(s->rt.surface_id);
    if (!s->kernel || !s->etch || !s->atlas || !s->mobile || !s->action_surface) {
        burin_android_session_reset_fields(s);
        return -1;
    }
    (void)burin_atlas_set_scale_factor(s->atlas, s->rt.scale_factor);
    (void)burin_mobile_set_safe_area_insets(
        s->mobile,
        &s->rt.safe_area,
        s->rt.orientation,
        s->rt.scale_factor
    );
    (void)burin_android_send_viewport(s, s->rt.width, s->rt.height, s->rt.scale_factor);

    s->gpu_instanced = (s->cfg.render_mode == (uint8_t)BURIN_MOBILE_RENDER_GPU_INSTANCED) ? 1U : 0U;
    s->cfg.render_mode = s->gpu_instanced
        ? (uint8_t)BURIN_MOBILE_RENDER_GPU_INSTANCED
        : (uint8_t)BURIN_MOBILE_RENDER_CPU_FB;
    if (!s->gpu_instanced) {
        s->rgba_cap = bytes;
        s->rgba     = (uint8_t *)calloc(1U, s->rgba_cap);
        if (!s->rgba) {
            burin_android_session_reset_fields(s);
            return -2;
        }
        s->rgba_generation++;
    }

    s->surface_attached = 1U;
    s->initialized = 1U;
    if (s->cb.on_init) {
        s->cb.on_init(s->cfg.user_data);
    }
    return 0;
}

BurinAndroidSession *burin_android_session_create(
    const BurinMobileConfig    *cfg,
    const BurinMobileCallbacks *cb
) {
    BurinAndroidSession *s = (BurinAndroidSession *)calloc(1U, sizeof(BurinAndroidSession));
    if (!s) return NULL;
    if (burin_android_session_init_in_place(s, cfg, cb) != 0) {
        free(s);
        return NULL;
    }
    return s;
}

void burin_android_session_destroy(BurinAndroidSession *session) {
    if (!session) return;
    burin_android_session_reset_fields(session);
    free(session);
}

void burin_android_session_set_callbacks(
    BurinAndroidSession        *session,
    const BurinMobileCallbacks *cb,
    void                       *user_data
) {
    if (!session || !session->initialized) return;
    // Replacement ends the previous context's lifetime unconditionally and
    // clears any prior physical framebuffer opt-in so a new writer starts logical.
    // step_frame checks the new writer's capacity before handing out pixels.
    session->history_valid = 0;
    session->physical_callback_framebuffer = 0;
    if (cb) {
        session->cb = *cb;
    } else {
        memset(&session->cb, 0, sizeof(session->cb));
    }
    session->cfg.user_data = user_data;
}

int burin_android_session_attach_surface(
    BurinAndroidSession *session,
    uint32_t             width,
    uint32_t             height,
    float                scale_factor
) {
    if (!session || !session->initialized) return -1;
    if (width > 0 && height > 0) {
        uint8_t orientation = (width > height)
                                  ? (uint8_t)BURIN_ORIENTATION_LANDSCAPE_LEFT
                                  : (uint8_t)BURIN_ORIENTATION_PORTRAIT;
        const int rc = burin_android_session_resize(session, width, height, scale_factor, orientation);
        if (rc != 0) return rc;
    }
    session->surface_attached = 1U;
    return 0;
}

void burin_android_session_detach_surface(BurinAndroidSession *session) {
    if (!session || !session->initialized) return;
    session->surface_attached = 0U;
    /* Preserve session, kernel, mobile state, and callbacks across surface recreation. */
}

static int burin_android_session_resize_internal(
    BurinAndroidSession *s,
    uint32_t             width,
    uint32_t             height,
    float                scale_factor,
    uint8_t              orientation,
    int                  sync_safe_area
) {
    if (!s || !s->initialized || width == 0 || height == 0 ||
        width > BURIN_ANDROID_MAX_DIM || height > BURIN_ANDROID_MAX_DIM) {
        return -1;
    }
    if (!burin_android_is_finite(scale_factor) || orientation > (uint8_t)BURIN_ORIENTATION_PORTRAIT_UPSIDE_DN) {
        return -1;
    }
    float next_scale = (scale_factor >= 0.5f && scale_factor <= 4.0f)
                           ? scale_factor
                           : s->rt.scale_factor;
    if (!s->gpu_instanced) {
        size_t needed = burin_android_session_cpu_admission(s, width, height, next_scale);
        int rc = burin_android_reserve_rgba(s, needed);
        if (rc != 0) return rc;
    }
    if (burin_android_send_viewport(s, width, height, next_scale) != 0) {
        return -3;
    }
    s->history_valid = 0;
    s->rt.width        = width;
    s->rt.height       = height;
    s->rt.orientation  = orientation;
    s->rt.scale_factor = next_scale;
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
    return 0;
}

int burin_android_session_resize(
    BurinAndroidSession *s,
    uint32_t             width,
    uint32_t             height,
    float                scale_factor,
    uint8_t              orientation
) {
    return burin_android_session_resize_internal(s, width, height, scale_factor, orientation, 1);
}

static void burin_android_raster(BurinAndroidSession *s, const BurinInstance *instances, uint32_t count) {
    uint32_t w, h;
    size_t bytes = burin_android_cpu_size(s, &w, &h);
    if (!bytes || bytes > s->rgba_cap || !s->rgba) return;
    (void)burin_rasterize_instances_rgba_for_display_with_atlases(
        instances, count, s->atlas, s->image_atlas, s->rgba, w, h, s->rt.scale_factor,
        0.067f, 0.075f, 0.090f, 1.0f
    );
}

/* Same zero-damage test as DamageTracker.diffInstancesWithAtlases. The
 * kernel and embedders both mutate draw lists in place. Keep owned history,
 * never a borrowed pointer or a hash that could lose the settled frame.
 * The image key is (binding, generation): rebinding or swapping handles
 * repaints even when two atlases share a generation. */
static int burin_android_draw_changed(BurinAndroidSession *s, const BurinInstance *list, uint32_t count) {
    uint32_t w, h, generation = 0, image_generation = 0;
    (void)burin_atlas_pixels_r8(s->atlas, &w, &h, &generation);
    if (s->image_atlas) (void)burin_image_atlas_pixels_rgba(s->image_atlas, NULL, NULL, &image_generation);
    if (count > BURIN_ANDROID_MAX_INSTANCES || (count && !list)) {
        s->history_valid = 0;
        return 1;
    }
    size_t bytes = (size_t)count * sizeof(*list);
    if (s->history_valid && count == s->history_count && generation == s->history_atlas &&
        s->image_atlas_binding == s->history_image_binding && image_generation == s->history_image &&
        (!bytes || memcmp(s->history, list, bytes) == 0)) return 0;
    if (count > s->history_capacity) {
        BurinInstance *next = realloc(s->history, bytes);
        if (!next) {
            s->history_valid = 0;
            return 1;
        }
        s->history = next;
        s->history_capacity = count;
    }
    if (bytes) memcpy(s->history, list, bytes);
    s->history_count = count;
    s->history_atlas = generation;
    s->history_image_binding = s->image_atlas_binding;
    s->history_image = image_generation;
    s->history_valid = 1;
    return 1;
}

/* Transfer damage to the view, which retains it until presentation. */
static inline int burin_android_take_damage(BurinAndroidSession *s, int requested) {
    int pending = requested || s->damage_pending;
    s->damage_pending = 0;
    return pending;
}

int burin_android_session_set_physical_callback_framebuffer(BurinAndroidSession *s, uint8_t enabled) {
    if (!s || !s->initialized) return -1;
    if (!s->gpu_instanced) {
        size_t needed = burin_android_cpu_admission(s->rt.width, s->rt.height, s->rt.scale_factor,
                                                  s->cb.on_frame && !enabled);
        if (burin_android_reserve_rgba(s, needed) != 0) return -1;
    }
    s->physical_callback_framebuffer = enabled ? 1U : 0U;
    s->damage_pending = 1;
    return 0;
}

int burin_android_session_framebuffer_dimensions(const BurinAndroidSession *s, uint32_t *width, uint32_t *height) {
    if (!s || !s->initialized || s->gpu_instanced) return -1;
    return burin_android_cpu_size(s, width, height) ? 0 : -1;
}

/* Every raw callback starts with cleared pixels, so resampling can reuse the
 * same buffer. Write backwards when expanding and forwards when shrinking. */
static void burin_android_expand_callback(BurinAndroidSession *s, uint32_t lw, uint32_t lh) {
    uint32_t pw, ph;
    size_t physical_bytes = burin_android_cpu_size(s, &pw, &ph);
    size_t logical_bytes = burin_android_framebuffer_size(lw, lh, 1, NULL, NULL);
    if (!physical_bytes || !logical_bytes || !s->rgba ||
        physical_bytes > s->rgba_cap || logical_bytes > s->rgba_cap) return;
    if (pw == lw && ph == lh) return;
    if (!((pw >= lw && ph >= lh) || (pw <= lw && ph <= lh))) {
        burin_android_raster(s, NULL, 0U);
        return;
    }
    size_t count = (size_t)pw * ph;
    for (size_t step = 0; step < count; ++step) {
        size_t pixel = pw >= lw && ph >= lh ? count - step - 1 : step;
        uint32_t sy = (uint32_t)((uint64_t)(pixel / pw) * lh / ph);
        uint32_t sx = (uint32_t)((uint64_t)(pixel % pw) * lw / pw);
        memmove(s->rgba + pixel * 4, s->rgba + ((size_t)sy * lw + sx) * 4, 4);
    }
}

int burin_android_session_step_frame(BurinAndroidSession *s, uint64_t dt_ns) {
    if (!s || !s->initialized) return -1;
    if (s->rt.lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND ||
        s->rt.lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) {
        return 0;
    }

    const BurinInstance *instances = NULL;
    uint32_t instance_count = 0;
    if (s->cb.on_frame) {
        uint8_t *cpu_fb = NULL;
        const uint32_t callback_w = s->rt.width, callback_h = s->rt.height;
        uint32_t callback_pw = 0, callback_ph = 0;
        const int logical_pixels = !s->physical_callback_framebuffer;
        if (!s->gpu_instanced) {
            size_t physical_bytes = burin_android_cpu_size(s, &callback_pw, &callback_ph);
            if (!physical_bytes) return -2;
            if (logical_pixels) {
                size_t logical_bytes = burin_android_framebuffer_size(callback_w, callback_h, 1, NULL, NULL);
                if (!logical_bytes) return -2;
                size_t needed = logical_bytes > physical_bytes ? logical_bytes : physical_bytes;
                if (burin_android_reserve_rgba(s, needed) != 0) return -2;
                cpu_fb = s->rgba;
                (void)burin_rasterize_instances_rgba_for_display(NULL, 0, s->atlas, cpu_fb,
                    callback_w, callback_h, 1, 0.067f, 0.075f, 0.090f, 1.0f);
            } else {
                if (burin_android_reserve_rgba(s, physical_bytes) != 0) return -2;
                cpu_fb = s->rgba;
                burin_android_raster(s, NULL, 0U);
            }
        }
        const int had_cpu_fb = cpu_fb != NULL;
        const uint64_t callback_buffer_generation = s->rgba_generation;
        BurinAndroidLoan loan = {cpu_fb, 0, s->rgba_loans};
        if (had_cpu_fb) s->rgba_loans = &loan;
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
        if (had_cpu_fb) {
            s->rgba_loans = loan.outer;
            if (loan.retired) burin_android_retire_rgba(s, cpu_fb);
        }
        if (!s->gpu_instanced && s->rgba && instances && instance_count > 0) {
            burin_android_raster(s, instances, instance_count);
        } else if (!s->gpu_instanced && s->rgba) {
            /* Logical pixels survive a density change in the same buffer and are
             * resampled to the current physical size; physical rows must match. */
            uint32_t current_pw = 0, current_ph = 0;
            const int same_geometry = had_cpu_fb &&
                callback_buffer_generation == s->rgba_generation &&
                s->rt.width == callback_w &&
                s->rt.height == callback_h &&
                burin_android_cpu_size(s, &current_pw, &current_ph) != 0 &&
                (logical_pixels || (current_pw == callback_pw && current_ph == callback_ph));
            if (!same_geometry) {
                burin_android_raster(s, NULL, 0U);
            } else if (logical_pixels) {
                burin_android_expand_callback(s, callback_w, callback_h);
            }
        }
        /* CPU callbacks may paint arbitrary pixels without any instances. */
        if (!s->gpu_instanced || burin_android_draw_changed(s, instances, instance_count))
            s->damage_pending = 1;
    } else if (s->kernel) {
        instance_count = burin_kernel_step(s->kernel, dt_ns);
        instances      = burin_kernel_draw_list_ptr(s->kernel);
        int changed = burin_android_draw_changed(s, instances, instance_count);
        if (changed) s->damage_pending = 1;
        if (changed && !s->gpu_instanced && s->rgba) {
            burin_android_raster(s, instances, instance_count);
        }
    }
    s->last_instances      = instances;
    s->last_instance_count = instance_count;
    burin_android_drain_etch(s);
    return (int)instance_count;
}

int burin_android_session_on_touch(
    BurinAndroidSession *s,
    uint32_t             touch_id,
    uint8_t              phase,
    uint8_t              is_primary,
    float                logical_x,
    float                logical_y,
    float                pressure,
    float                radius_px
) {
    if (!s || !s->initialized || phase > (uint8_t)BURIN_TOUCH_PHASE_CANCELLED) return -1;
    if (!burin_android_is_finite(logical_x) || !burin_android_is_finite(logical_y) ||
        !burin_android_is_finite(pressure) || !burin_android_is_finite(radius_px)) {
        return -1;
    }
    if (pressure < 0.0f || pressure > 1.0f || radius_px < 0.0f) return -1;

    BurinTouchPoint pt;
    memset(&pt, 0, sizeof(pt));
    pt.touch_id   = touch_id;
    pt.surface_id = s->rt.surface_id;
    pt.phase      = phase;
    pt.is_primary = is_primary;
    pt.logical_x  = logical_x;
    pt.logical_y  = logical_y;
    pt.pressure   = pressure;
    pt.radius_px  = radius_px;

    int slot_idx = -1;
    for (uint32_t i = 0; i < BURIN_MOBILE_MAX_TOUCH_POINTS; ++i) {
        if (s->rt.touches[i].touch_id == touch_id && s->rt.touches[i].surface_id != 0) {
            slot_idx = (int)i;
            break;
        }
    }
    if (slot_idx < 0 && (phase == (uint8_t)BURIN_TOUCH_PHASE_BEGAN || phase == (uint8_t)BURIN_TOUCH_PHASE_MOVED)) {
        for (uint32_t i = 0; i < BURIN_MOBILE_MAX_TOUCH_POINTS; ++i) {
            if (s->rt.touches[i].surface_id == 0) {
                slot_idx = (int)i;
                break;
            }
        }
    }
    if (slot_idx < 0 && (phase == (uint8_t)BURIN_TOUCH_PHASE_BEGAN || phase == (uint8_t)BURIN_TOUCH_PHASE_MOVED)) {
        return -1;
    }

    if (slot_idx >= 0) {
        if (phase == (uint8_t)BURIN_TOUCH_PHASE_ENDED || phase == (uint8_t)BURIN_TOUCH_PHASE_CANCELLED) {
            memset(&s->rt.touches[slot_idx], 0, sizeof(BurinTouchPoint));
        } else {
            s->rt.touches[slot_idx] = pt;
        }
    }

    uint8_t active = 0;
    for (uint32_t i = 0; i < BURIN_MOBILE_MAX_TOUCH_POINTS; ++i) {
        if (s->rt.touches[i].surface_id != 0) active += 1U;
    }
    s->rt.active_touch_count = active;

    if (s->mobile) {
        (void)burin_mobile_inject_touch(s->mobile, &pt);
    }

    if (is_primary) {
        uint8_t pkind = (uint8_t)BURIN_POINTER_MOVE;
        if (phase == (uint8_t)BURIN_TOUCH_PHASE_BEGAN) pkind = (uint8_t)BURIN_POINTER_DOWN;
        else if (phase == (uint8_t)BURIN_TOUCH_PHASE_ENDED || phase == (uint8_t)BURIN_TOUCH_PHASE_CANCELLED) pkind = (uint8_t)BURIN_POINTER_UP;
        burin_android_send_pointer(s, pkind, logical_x, logical_y);
    }

    if (s->cb.on_touch) {
        s->cb.on_touch(s->cfg.user_data, &pt);
    }
    return 0;
}

int burin_android_session_on_pinch(
    BurinAndroidSession *s,
    uint8_t              phase,
    float                focal_x,
    float                focal_y,
    float                scale,
    float                velocity
) {
    if (!s || !s->initialized || phase > (uint8_t)BURIN_GESTURE_PHASE_CANCELLED) return -1;
    if (!burin_android_is_finite(focal_x) || !burin_android_is_finite(focal_y) ||
        !burin_android_is_finite(scale) || !burin_android_is_finite(velocity)) {
        return -1;
    }
    if (scale <= 0.0f) return -1;
    BurinPinchGesture pinch;
    memset(&pinch, 0, sizeof(pinch));
    pinch.surface_id = s->rt.surface_id;
    pinch.phase      = phase;
    pinch.focal_x    = focal_x;
    pinch.focal_y    = focal_y;
    pinch.scale      = scale;
    pinch.velocity   = velocity;
    if (s->mobile) {
        (void)burin_mobile_inject_pinch(s->mobile, &pinch);
    }
    if (s->cb.on_pinch) {
        s->cb.on_pinch(s->cfg.user_data, &pinch);
    }
    return 0;
}

int burin_android_session_on_pan(
    BurinAndroidSession *s,
    uint8_t              phase,
    uint8_t              finger_count,
    float                tx,
    float                ty,
    float                vx,
    float                vy
) {
    if (!s || !s->initialized || phase > (uint8_t)BURIN_GESTURE_PHASE_CANCELLED) return -1;
    if (!burin_android_is_finite(tx) || !burin_android_is_finite(ty) ||
        !burin_android_is_finite(vx) || !burin_android_is_finite(vy)) {
        return -1;
    }
    BurinPanGesture pan;
    memset(&pan, 0, sizeof(pan));
    pan.surface_id    = s->rt.surface_id;
    pan.phase         = phase;
    pan.finger_count  = finger_count;
    pan.translation_x = tx;
    pan.translation_y = ty;
    pan.velocity_x    = vx;
    pan.velocity_y    = vy;
    if (s->mobile) {
        (void)burin_mobile_inject_pan(s->mobile, &pan);
    }
    if (s->cb.on_pan) {
        s->cb.on_pan(s->cfg.user_data, &pan);
    }
    return 0;
}

void burin_android_session_set_window_insets(
    BurinAndroidSession *s,
    float                safe_top,
    float                safe_right,
    float                safe_bottom,
    float                safe_left,
    float                ime_bottom,
    uint8_t              ime_visible
) {
    if (!s || !s->initialized) return;
    s->rt.safe_area.top =
        (burin_android_is_finite(safe_top) && safe_top >= 0.0f) ? safe_top : 0.0f;
    s->rt.safe_area.right =
        (burin_android_is_finite(safe_right) && safe_right >= 0.0f) ? safe_right : 0.0f;
    s->rt.safe_area.bottom =
        (burin_android_is_finite(safe_bottom) && safe_bottom >= 0.0f) ? safe_bottom : 0.0f;
    s->rt.safe_area.left =
        (burin_android_is_finite(safe_left) && safe_left >= 0.0f) ? safe_left : 0.0f;
    s->rt.keyboard_inset_bottom =
        (burin_android_is_finite(ime_bottom) && ime_bottom >= 0.0f) ? ime_bottom : 0.0f;
    s->rt.keyboard_visible = ime_visible ? 1U : 0U;

    if (s->mobile) {
        (void)burin_mobile_set_safe_area_insets(
            s->mobile,
            &s->rt.safe_area,
            s->rt.orientation,
            s->rt.scale_factor
        );
        (void)burin_mobile_set_keyboard_inset(
            s->mobile,
            s->rt.keyboard_inset_bottom,
            s->rt.keyboard_visible
        );
    }

    if (s->cb.on_safe_area_changed) {
        s->cb.on_safe_area_changed(
            s->cfg.user_data,
            &s->rt.safe_area,
            s->rt.orientation,
            s->rt.scale_factor
        );
    }
    if (s->cb.on_keyboard_inset) {
        s->cb.on_keyboard_inset(
            s->cfg.user_data,
            s->rt.keyboard_inset_bottom,
            s->rt.keyboard_visible
        );
    }
}

int burin_android_session_on_ime_preedit(
    BurinAndroidSession *s,
    const uint8_t       *utf8,
    uint32_t             len,
    uint32_t             cursor_offset
) {
    if (!s || !s->initialized) return -1;
    if (!utf8 && len > 0) return -1;
    if (s->mobile) {
        int32_t rc = burin_mobile_set_ime_preedit(s->mobile, utf8, len, cursor_offset);
        if (rc != 0) {
            return (int)rc;
        }
    }
    if (s->cb.on_ime_preedit) {
        s->cb.on_ime_preedit(s->cfg.user_data, utf8, len, cursor_offset);
    }
    return 0;
}

int burin_android_session_on_ime_commit(
    BurinAndroidSession *s,
    const uint8_t       *utf8,
    uint32_t             len
) {
    if (!s || !s->initialized || !utf8 || len == 0) return -1;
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
        if (rc < 0) return (int)rc;
    }
    if (s->cb.on_ime_commit) {
        s->cb.on_ime_commit(s->cfg.user_data, utf8, len);
        if (s->mobile) {
            (void)burin_mobile_consume_committed_ime(s->mobile, NULL, 0U);
        }
    }
    return 0;
}

void burin_android_session_on_ime_delete(
    BurinAndroidSession *s,
    uint32_t             before_count,
    uint32_t             after_count,
    uint8_t              is_code_points
) {
    if (!s || !s->initialized) return;
    if (before_count == 0 && after_count == 0) return;
    uint8_t cp_flag = is_code_points ? 1U : 0U;
    /* Forward structured delete counts to core MobileState without emitting raw control bytes. */
    if (s->mobile && before_count > 0) {
        (void)burin_mobile_delete_committed_ime(s->mobile, before_count, cp_flag);
    }
    if (s->cb.on_ime_delete) {
        s->cb.on_ime_delete(s->cfg.user_data, before_count, after_count, cp_flag);
    }
}

void burin_android_session_on_lifecycle(BurinAndroidSession *s, uint8_t lifecycle_state) {
    if (!s || !s->initialized) return;
    if (lifecycle_state > (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) return;
    if (lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_LOW_MEMORY) {
        s->low_memory = 1U;
        /* Preserve BACKGROUND/TERMINATED state so ticks do not resume on memory pressure. */
        if (s->rt.lifecycle_state != (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND &&
            s->rt.lifecycle_state != (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) {
            s->rt.lifecycle_state = lifecycle_state;
        }
    } else {
        if (lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_FOREGROUND) {
            s->history_valid = 0;
            s->low_memory = 0U;
        }
        s->rt.lifecycle_state = lifecycle_state;
    }

    if (lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_LOW_MEMORY ||
        lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND ||
        lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) {
        memset(s->rt.touches, 0, sizeof(s->rt.touches));
        s->rt.active_touch_count = 0;
    }
    if (s->mobile) {
        (void)burin_mobile_set_lifecycle(s->mobile, lifecycle_state);
    }
    if (s->cb.on_lifecycle) {
        s->cb.on_lifecycle(s->cfg.user_data, lifecycle_state);
    }
}

void burin_android_session_get_usable_viewport(
    const BurinAndroidSession *s,
    float                     *out_x,
    float                     *out_y,
    float                     *out_w,
    float                     *out_h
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

int burin_android_session_copy_argb8888(
    const BurinAndroidSession *s,
    uint32_t                  *out_argb,
    uint32_t                   max_pixels,
    uint32_t                  *out_w,
    uint32_t                  *out_h
) {
    if (!s || !s->initialized || !s->rgba || !out_argb) return -1;
    uint32_t w, h;
    size_t pixel_count = burin_android_cpu_size(s, &w, &h) / 4U;
    if (!pixel_count || pixel_count > max_pixels || pixel_count * 4U > s->rgba_cap) {
        return -2;
    }
    for (size_t i = 0; i < pixel_count; ++i) {
        uint32_t r = (uint32_t)s->rgba[i * 4U + 0U];
        uint32_t g = (uint32_t)s->rgba[i * 4U + 1U];
        uint32_t b = (uint32_t)s->rgba[i * 4U + 2U];
        uint32_t a = (uint32_t)s->rgba[i * 4U + 3U];
        out_argb[i] = (a << 24U) | (r << 16U) | (g << 8U) | b;
    }
    if (out_w) *out_w = w;
    if (out_h) *out_h = h;
    return (int)pixel_count;
}

const uint8_t *burin_android_session_framebuffer_rgba(
    const BurinAndroidSession *s,
    uint32_t                  *out_byte_len
) {
    if (!s || !s->initialized || !s->rgba) {
        if (out_byte_len) *out_byte_len = 0U;
        return NULL;
    }
    size_t active_bytes = burin_android_cpu_size(s, NULL, NULL);
    if (!active_bytes || active_bytes > s->rgba_cap) {
        if (out_byte_len) *out_byte_len = 0U;
        return NULL;
    }
    if (out_byte_len) *out_byte_len = (uint32_t)active_bytes;
    return s->rgba;
}

const BurinInstance *burin_android_session_instances(
    const BurinAndroidSession *s,
    uint32_t                  *out_count
) {
    if (!s || !s->initialized) {
        if (out_count) *out_count = 0U;
        return NULL;
    }
    if (out_count) *out_count = s->last_instance_count;
    return s->last_instances;
}

static inline uint32_t burin_android_filter_gpu_instances(
    const BurinInstance *src,
    uint32_t             src_count,
    BurinInstance       *dst,
    uint32_t             dst_cap_items,
    uint32_t            *out_total_supported
) {
    uint32_t clamped = (src_count > BURIN_ANDROID_MAX_INSTANCES)
        ? BURIN_ANDROID_MAX_INSTANCES
        : src_count;
    uint32_t total = 0U;
    uint32_t written = 0U;
    for (uint32_t i = 0U; i < clamped; ++i) {
        uint32_t k = src[i].kind;
        /* Exclude bezier_glyph (7, requires curve/band buffers) and unknown kinds (>8). */
        if (k <= 8U && k != 7U) {
            if (dst && written < dst_cap_items) {
                dst[written++] = src[i];
            }
            total++;
        }
    }
    if (out_total_supported) *out_total_supported = total;
    return written;
}

const BurinMobileRuntime *burin_android_session_runtime_state(const BurinAndroidSession *s) {
    if (!s) return NULL;
    return &s->rt;
}

int burin_android_session_set_gpu_mode(BurinAndroidSession *s, uint8_t enabled) {
    if (!s || !s->initialized) return -1;
    if (!!enabled != !!s->gpu_instanced) s->history_valid = 0;
    if (enabled) {
        if (s->rgba) {
            burin_android_retire_rgba(s, s->rgba);
            s->rgba = NULL;
            s->rgba_generation++;
        }
        s->rgba_cap        = 0;
        s->gpu_instanced   = 1U;
        s->cfg.render_mode = (uint8_t)BURIN_MOBILE_RENDER_GPU_INSTANCED;
        return 0;
    }
    int rc = burin_android_reserve_rgba(s, burin_android_session_cpu_admission(
        s, s->rt.width, s->rt.height, s->rt.scale_factor));
    if (rc != 0) return rc;
    s->gpu_instanced   = 0U;
    s->cfg.render_mode = (uint8_t)BURIN_MOBILE_RENDER_CPU_FB;
    return 0;
}

uint8_t burin_android_session_is_gpu_mode(const BurinAndroidSession *s) {
    if (!s || !s->initialized) return 0U;
    return s->gpu_instanced;
}

BurinAtlasHandle *burin_android_session_atlas(BurinAndroidSession *s) {
    if (!s || !s->initialized) return NULL;
    return s->atlas;
}

int burin_android_session_set_image_atlas(BurinAndroidSession *s, const BurinImageAtlasHandle *images) {
    if (!s || !s->initialized) return -1;
    s->image_atlas = images;
    s->image_atlas_binding = burin_android_next_image_binding(s->image_atlas_binding);
    return 0;
}

/* Binds for a host view, returning the serial of this bind (never 0) or -1 with the session
 * unchanged. Each view keeps the serial with its handle, so on a session shared by several views,
 * or rebound by its embedder, a release can only undo the bind that returned it. */
#if defined(__GNUC__) || defined(__clang__)
__attribute__((unused))
#endif
static int64_t burin_android_view_bind_image_atlas(BurinAndroidSession *s, const BurinImageAtlasHandle *images) {
    if (burin_android_session_set_image_atlas(s, images) != 0) return -1;
    return (int64_t)s->image_atlas_binding;
}

#if defined(__GNUC__) || defined(__clang__)
__attribute__((unused))
#endif
static void burin_android_view_release_image_atlas(
    BurinAndroidSession         *s,
    const BurinImageAtlasHandle *expected,
    uint32_t                     binding
) {
    if (!s || !s->initialized || !expected || binding == 0U) return;
    if (s->image_atlas == expected && s->image_atlas_binding == binding) {
        (void)burin_android_session_set_image_atlas(s, NULL);
    }
}

#define BURIN_ANDROID_IMAGE_ATLAS_BYTES ((size_t)BURIN_IMAGE_ATLAS_W * (size_t)BURIN_IMAGE_ATLAS_H * 4U)

/* Snapshots the bound image atlas into dst when (binding, generation) differs from the caller's last
 * copy, writing out_meta = {width, height, generation, binding} together with the bytes. width == 0
 * means unbound: sample an empty texture. Returns 1 if changed, 0 if unchanged, -1 on invalid input
 * or an unreadable bound atlas (never reported as unbound), or -2 if dst cannot hold
 * BURIN_ANDROID_IMAGE_ATLAS_BYTES. Nothing is written on failure. */
#if defined(__GNUC__) || defined(__clang__)
__attribute__((unused))
#endif
static int burin_android_copy_image_atlas_if_changed(
    const BurinAndroidSession *s,
    uint32_t                   last_binding,
    uint32_t                   last_generation,
    uint8_t                   *dst,
    size_t                     dst_cap,
    uint32_t                   out_meta[4]
) {
    if (!s || !s->initialized || !out_meta) return -1;
    if (!s->image_atlas) {
        if (last_binding == s->image_atlas_binding && last_generation == 0U) return 0;
        out_meta[0] = 0U;
        out_meta[1] = 0U;
        out_meta[2] = 0U;
        out_meta[3] = s->image_atlas_binding;
        return 1;
    }
    uint32_t w = 0U, h = 0U, gen = 0U;
    const uint8_t *px = burin_image_atlas_pixels_rgba(s->image_atlas, &w, &h, &gen);
    if (!px || w == 0U || h == 0U || w > BURIN_IMAGE_ATLAS_W || h > BURIN_IMAGE_ATLAS_H) return -1;
    if (last_binding == s->image_atlas_binding && last_generation == gen) return 0;
    if (!dst || dst_cap < BURIN_ANDROID_IMAGE_ATLAS_BYTES) return -2;
    memcpy(dst, px, (size_t)w * (size_t)h * 4U);
    out_meta[0] = w;
    out_meta[1] = h;
    out_meta[2] = gen;
    out_meta[3] = s->image_atlas_binding;
    return 1;
}

BurinMobileHandle *burin_android_session_mobile(BurinAndroidSession *s) {
    if (!s || !s->initialized) return NULL;
    return s->mobile;
}

int burin_android_session_load_ttf(
    BurinAndroidSession *s,
    uint8_t              weight,
    const uint8_t       *ttf_bytes,
    uint32_t             ttf_len
) {
    if (!s || !s->initialized || !s->atlas || !ttf_bytes || ttf_len == 0U) return -1;
    return (int)burin_atlas_load_ttf_slice(s->atlas, weight, ttf_bytes, ttf_len);
}

static int burin_android_load_ttf_file(BurinAtlasHandle *atlas, uint8_t weight, const char *path) {
    if (!atlas || !path) return -1;
    FILE *fp = fopen(path, "rb");
    if (!fp) return -2;
    if (fseek(fp, 0, SEEK_END) != 0) {
        fclose(fp);
        return -2;
    }
    long sz = ftell(fp);
    if (sz <= 0 || sz > 16L * 1024L * 1024L) {
        fclose(fp);
        return -2;
    }
    if (fseek(fp, 0, SEEK_SET) != 0) {
        fclose(fp);
        return -2;
    }
    uint8_t *buf = (uint8_t *)malloc((size_t)sz);
    if (!buf) {
        fclose(fp);
        return -3;
    }
    size_t got = fread(buf, 1U, (size_t)sz, fp);
    fclose(fp);
    int rc = -2;
    if (got == (size_t)sz) {
        rc = (int)burin_atlas_load_ttf_slice(atlas, weight, buf, (uint32_t)got);
    }
    free(buf);
    return rc;
}

int burin_android_load_system_fonts(BurinAtlasHandle *atlas) {
    if (!atlas) return -1;
    static const char *const kRegularPaths[] = {
        "/system/fonts/Roboto-Regular.ttf",
        "/system/fonts/NotoSans-Regular.ttf",
        "/system/fonts/DroidSans.ttf"
    };
    static const char *const kMediumPaths[] = {
        "/system/fonts/Roboto-Medium.ttf"
    };
    static const char *const kBoldPaths[] = {
        "/system/fonts/Roboto-Bold.ttf",
        "/system/fonts/NotoSans-Bold.ttf",
        "/system/fonts/DroidSans-Bold.ttf"
    };
    int loaded = 0;
    for (size_t i = 0; i < sizeof(kRegularPaths) / sizeof(kRegularPaths[0]); ++i) {
        if (burin_android_load_ttf_file(atlas, BURIN_FONT_REGULAR, kRegularPaths[i]) == 0) {
            loaded++;
            break;
        }
    }
    for (size_t i = 0; i < sizeof(kMediumPaths) / sizeof(kMediumPaths[0]); ++i) {
        if (burin_android_load_ttf_file(atlas, BURIN_FONT_MEDIUM, kMediumPaths[i]) == 0) {
            loaded++;
            break;
        }
    }
    for (size_t i = 0; i < sizeof(kBoldPaths) / sizeof(kBoldPaths[0]); ++i) {
        if (burin_android_load_ttf_file(atlas, BURIN_FONT_BOLD, kBoldPaths[i]) == 0) {
            loaded++;
            break;
        }
    }
    return loaded > 0 ? 0 : -2;
}


BurinActionSurfaceHandle *burin_android_session_action_surface(BurinAndroidSession *s) {
    if (!s || !s->initialized) return NULL;
    return s->action_surface;
}

static int burin_android_a11y_has_action(BurinActionSurfaceHandle *surf, uint32_t action_id) {
    if (!surf || action_id == 0U) return 0;
    size_t count = burin_action_surface_count(surf);
    for (size_t i = 0; i < count; ++i) {
        BurinActionItem item;
        if (burin_action_surface_get_item(surf, i, &item) == 1 && item.action_id == action_id) {
            return 1;
        }
    }
    return 0;
}

static uint64_t burin_android_fnv1a_bytes(uint64_t h, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0; i < len; ++i) {
        h ^= (uint64_t)p[i];
        h *= 1099511628211ULL;
    }
    return h;
}

uint64_t burin_android_a11y_content_hash(const BurinAndroidSession *s) {
    if (!s || !s->initialized || !s->action_surface) return 0ULL;
    BurinActionSurfaceHandle *surf = s->action_surface;
    uint64_t h = 14695981039346656037ULL;
    uint64_t gen = burin_action_surface_generation(surf);
    size_t count = burin_action_surface_count(surf);
    h = burin_android_fnv1a_bytes(h, &s->rt.width, sizeof(s->rt.width));
    h = burin_android_fnv1a_bytes(h, &s->rt.height, sizeof(s->rt.height));
    h = burin_android_fnv1a_bytes(h, &s->a11y_focused_action_id, sizeof(s->a11y_focused_action_id));
    h = burin_android_fnv1a_bytes(h, &gen, sizeof(gen));
    h = burin_android_fnv1a_bytes(h, &count, sizeof(count));
    for (size_t i = 0; i < count; ++i) {
        BurinActionItem item;
        if (burin_action_surface_get_item(surf, i, &item) != 1) continue;
        h = burin_android_fnv1a_bytes(h, &item.action_id, sizeof(item.action_id));
        h = burin_android_fnv1a_bytes(h, &item.enabled, sizeof(item.enabled));
        h = burin_android_fnv1a_bytes(h, &item.focused, sizeof(item.focused));
        h = burin_android_fnv1a_bytes(h, &item.checked, sizeof(item.checked));
        h = burin_android_fnv1a_bytes(h, &item.x, sizeof(item.x));
        h = burin_android_fnv1a_bytes(h, &item.y, sizeof(item.y));
        h = burin_android_fnv1a_bytes(h, &item.width, sizeof(item.width));
        h = burin_android_fnv1a_bytes(h, &item.height, sizeof(item.height));
        size_t len = (size_t)item.label_len;
        if (len > sizeof(item.label_utf8)) len = sizeof(item.label_utf8);
        h = burin_android_fnv1a_bytes(h, &len, sizeof(len));
        if (len > 0U) {
            h = burin_android_fnv1a_bytes(h, item.label_utf8, len);
        }
    }
    return h;
}

uint32_t burin_android_a11y_focused_action_id(const BurinAndroidSession *s) {
    if (!s || !s->initialized) return 0U;
    return s->a11y_focused_action_id;
}

int burin_android_session_publish_actions(
    BurinAndroidSession   *s,
    const BurinActionDesc *actions,
    size_t                 action_count
) {
    if (!s || !s->initialized || !s->action_surface) return -1;
    if (!actions && action_count > 0U) return -1;
    if (burin_action_surface_publish(s->action_surface, actions, action_count) != 1) {
        return -1;
    }
    if (s->a11y_focused_action_id != 0U &&
        !burin_android_a11y_has_action(s->action_surface, s->a11y_focused_action_id)) {
        s->a11y_focused_action_id = 0U;
    }
    return 0;
}

int burin_android_session_poll_action(
    BurinAndroidSession *s,
    BurinActionEvent    *out_event
) {
    if (!s || !s->initialized || !s->action_surface || !out_event) return -1;
    return (int)burin_action_surface_poll_validated(s->action_surface, out_event);
}

static void burin_android_session_apply_safe_area(
    BurinAndroidSession       *s,
    const BurinSafeAreaInsets *insets,
    uint8_t                    orientation,
    float                      scale_factor
) {
    s->rt.safe_area = *insets;
    if (orientation <= (uint8_t)BURIN_ORIENTATION_PORTRAIT_UPSIDE_DN) {
        s->rt.orientation = orientation;
    }
    if (burin_android_is_finite(scale_factor) && scale_factor >= 0.5f && scale_factor <= 4.0f) {
        if (scale_factor != s->rt.scale_factor) s->history_valid = 0;
        s->rt.scale_factor = scale_factor;
        if (s->atlas) {
            (void)burin_atlas_set_scale_factor(s->atlas, scale_factor);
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
    (void)burin_android_send_viewport(s, s->rt.width, s->rt.height, s->rt.scale_factor);
    if (s->cb.on_safe_area_changed) {
        s->cb.on_safe_area_changed(
            s->cfg.user_data,
            &s->rt.safe_area,
            s->rt.orientation,
            s->rt.scale_factor
        );
    }
}

static void burin_android_session_apply_keyboard(
    BurinAndroidSession *s,
    float                bottom_inset_pt,
    uint8_t              visible
) {
    s->rt.keyboard_inset_bottom = bottom_inset_pt;
    s->rt.keyboard_visible      = visible ? 1U : 0U;
    if (s->mobile) {
        (void)burin_mobile_set_keyboard_inset(
            s->mobile,
            s->rt.keyboard_inset_bottom,
            s->rt.keyboard_visible
        );
    }
    if (s->cb.on_keyboard_inset) {
        s->cb.on_keyboard_inset(
            s->cfg.user_data,
            s->rt.keyboard_inset_bottom,
            s->rt.keyboard_visible
        );
    }
}

int burin_android_session_replay_command_log(
    BurinAndroidSession *s,
    const uint8_t       *wire_bytes,
    size_t               wire_len,
    uint32_t            *out_commands_applied,
    uint32_t            *out_frames_ticked,
    uint64_t            *out_state_hash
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

    /* Pre-check Android framebuffer bounds and pre-grow CPU buffer before mutating session state. */
    size_t max_fb_needed = 0U;
    uint32_t sim_w = s->rt.width, sim_h = s->rt.height;
    float sim_scale = s->rt.scale_factor;
    int sim_background = 0;
    int mode_may_change = 0;
    for (uint32_t i = 0U; i < frame_count; ++i) {
        BurinMobileTraceEvent ev;
        if (burin_mobile_trace_decode_frame(wire_bytes + (size_t)i * 128U, &ev) != 0) return -2;
        if (ev.kind == (uint8_t)BURIN_TRACE_EVENT_RESIZE) {
            if (ev.width == 0U || ev.height == 0U ||
                ev.width > BURIN_ANDROID_MAX_DIM || ev.height > BURIN_ANDROID_MAX_DIM) {
                return -2;
            }
            sim_w = ev.width;
            sim_h = ev.height;
        }
        // A safe-area event can change density without a logical resize, and
        // a foreground tick must fit its writer before any state is mutated.
        if (!s->gpu_instanced && !mode_may_change) {
            size_t needed = SIZE_MAX;
            if (ev.kind == BURIN_TRACE_EVENT_RESIZE) {
                needed = burin_android_session_cpu_admission(s, sim_w, sim_h, ev.scale_factor);
            } else if (ev.kind == BURIN_TRACE_EVENT_SAFE_AREA) {
                needed = burin_android_safe_area_admission(s, sim_w, sim_h, sim_scale, ev.scale_factor);
            } else if (ev.kind == BURIN_TRACE_EVENT_TICK && !sim_background) {
                needed = burin_android_session_cpu_admission(s, sim_w, sim_h, sim_scale);
            }
            if (!needed) return -2;
            if (needed != SIZE_MAX && needed > max_fb_needed) max_fb_needed = needed;
        }
        if (ev.kind == BURIN_TRACE_EVENT_RESIZE || ev.kind == BURIN_TRACE_EVENT_SAFE_AREA) {
            sim_scale = ev.scale_factor;
        } else if (ev.kind == BURIN_TRACE_EVENT_LIFECYCLE &&
                   ev.lifecycle_state != (uint8_t)BURIN_MOBILE_LIFECYCLE_LOW_MEMORY &&
                   ev.lifecycle_state <= (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED) {
            sim_background = ev.lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_BACKGROUND ||
                             ev.lifecycle_state == (uint8_t)BURIN_MOBILE_LIFECYCLE_TERMINATED;
        }
        // Once application code can run, only dispatch knows the render mode.
        switch (ev.kind) {
            case BURIN_TRACE_EVENT_TICK: mode_may_change |= s->cb.on_frame != NULL; break;
            case BURIN_TRACE_EVENT_SAFE_AREA: mode_may_change |= s->cb.on_safe_area_changed != NULL; break;
            case BURIN_TRACE_EVENT_KEYBOARD: mode_may_change |= s->cb.on_keyboard_inset != NULL; break;
            case BURIN_TRACE_EVENT_TOUCH: mode_may_change |= s->cb.on_touch != NULL; break;
            case BURIN_TRACE_EVENT_PINCH: mode_may_change |= s->cb.on_pinch != NULL; break;
            case BURIN_TRACE_EVENT_PAN: mode_may_change |= s->cb.on_pan != NULL; break;
            case BURIN_TRACE_EVENT_IME_PREEDIT: mode_may_change |= s->cb.on_ime_preedit != NULL; break;
            case BURIN_TRACE_EVENT_IME_COMMIT: mode_may_change |= s->cb.on_ime_commit != NULL; break;
            case BURIN_TRACE_EVENT_LIFECYCLE: mode_may_change |= s->cb.on_lifecycle != NULL; break;
            default: break;
        }
    }
    if (max_fb_needed && burin_android_reserve_rgba(s, max_fb_needed) != 0) return -2;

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
    s->low_memory               = 0U;

    uint32_t cmds       = 0U;
    uint32_t ticks      = 0U;
    int      saw_kb     = 0;
    int      saw_sa     = 0;
    int      replay_result = 0;
    for (uint32_t i = 0U; i < frame_count; ++i) {
        BurinMobileTraceEvent ev;
        (void)burin_mobile_trace_decode_frame(wire_bytes + (size_t)i * 128U, &ev);
        switch (ev.kind) {
            case BURIN_TRACE_EVENT_RESIZE: {
                // Frame callbacks can change rendering mode after preflight.
                if (burin_android_session_resize_internal(
                        s, ev.width, ev.height, ev.scale_factor, ev.orientation, 0) != 0) {
                    replay_result = -2;
                    goto notify_resets;
                }
                cmds++;
                break;
            }
            case BURIN_TRACE_EVENT_SAFE_AREA:
                // A preceding frame callback can switch a GPU session to CPU
                // after preflight, or release the pre-grown CPU buffer entirely.
                if (!s->gpu_instanced && burin_android_reserve_rgba(s,
                        burin_android_safe_area_admission(s, s->rt.width, s->rt.height,
                                                          s->rt.scale_factor, ev.scale_factor)) != 0) {
                    replay_result = -2;
                    goto notify_resets;
                }
                burin_android_session_apply_safe_area(s, &ev.safe_area, ev.orientation, ev.scale_factor);
                saw_sa = 1;
                cmds++;
                break;
            case BURIN_TRACE_EVENT_KEYBOARD:
                burin_android_session_apply_keyboard(s, ev.keyboard_bottom_inset_pt, ev.keyboard_visible);
                saw_kb = 1;
                cmds++;
                break;
            case BURIN_TRACE_EVENT_TOUCH: {
                BurinTouchPoint pt = ev.touch;
                if (pt.surface_id == 0U) pt.surface_id = s->rt.surface_id;
                if (pt.surface_id == s->rt.surface_id) {
                    (void)burin_android_session_on_touch(
                        s, pt.touch_id, pt.phase, pt.is_primary,
                        pt.logical_x, pt.logical_y, pt.pressure, pt.radius_px);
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
                    (void)burin_android_session_on_pinch(s, p.phase, p.focal_x, p.focal_y, p.scale, p.velocity);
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
                    (void)burin_android_session_on_pan(
                        s, p.phase, p.finger_count, p.translation_x, p.translation_y, p.velocity_x, p.velocity_y);
                } else {
                    (void)burin_mobile_inject_pan(s->mobile, &p);
                    if (s->cb.on_pan) s->cb.on_pan(s->cfg.user_data, &p);
                }
                cmds++;
                break;
            }
            case BURIN_TRACE_EVENT_IME_PREEDIT:
                (void)burin_android_session_on_ime_preedit(s, ev.ime_bytes, ev.ime_len, ev.ime_cursor_offset);
                cmds++;
                break;
            case BURIN_TRACE_EVENT_IME_COMMIT:
                (void)burin_android_session_on_ime_commit(s, ev.ime_bytes, ev.ime_len);
                cmds++;
                break;
            case BURIN_TRACE_EVENT_LIFECYCLE:
                burin_android_session_on_lifecycle(s, ev.lifecycle_state);
                cmds++;
                break;
            case BURIN_TRACE_EVENT_TICK:
                if (burin_android_session_step_frame(s, ev.dt_ns) < 0) {
                    replay_result = -2;
                    goto notify_resets;
                }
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

notify_resets:
    if (!saw_sa &&
        (prev_sa.top != 0.0f || prev_sa.right != 0.0f || prev_sa.bottom != 0.0f || prev_sa.left != 0.0f) &&
        s->cb.on_safe_area_changed) {
        s->cb.on_safe_area_changed(s->cfg.user_data, &s->rt.safe_area, s->rt.orientation, s->rt.scale_factor);
    }
    if (!saw_kb && (prev_kb_visible != 0U || prev_kb_inset != 0.0f) && s->cb.on_keyboard_inset) {
        s->cb.on_keyboard_inset(s->cfg.user_data, 0.0f, 0U);
    }

    if (replay_result != 0) return replay_result;
    if (out_commands_applied) *out_commands_applied = cmds;
    if (out_frames_ticked) *out_frames_ticked = ticks;
    if (out_state_hash) *out_state_hash = burin_mobile_state_hash(s->mobile);
    return 0;
}

int burin_android_a11y_format_id(uint32_t action_id, char *out_buf, size_t out_cap) {
    if (action_id == 0U || !out_buf || out_cap == 0U) return -1;
    int n = snprintf(out_buf, out_cap, "burin.node.%u", (unsigned)action_id);
    if (n <= 0 || (size_t)n >= out_cap) {
        out_buf[0] = '\0';
        return -1;
    }
    return n;
}

int burin_android_a11y_project_rect(
    const BurinActionItem *item,
    uint32_t               logical_w,
    uint32_t               logical_h,
    int32_t                view_px_w,
    int32_t                view_px_h,
    int32_t               *out_left,
    int32_t               *out_top,
    int32_t               *out_right,
    int32_t               *out_bottom
) {
    if (!item || logical_w == 0U || logical_h == 0U || view_px_w <= 0 || view_px_h <= 0) {
        return -1;
    }
    if (!burin_android_is_finite(item->x) || !burin_android_is_finite(item->y) ||
        !burin_android_is_finite(item->width) || !burin_android_is_finite(item->height) ||
        item->width <= 0.0f || item->height <= 0.0f) {
        return -1;
    }
    double sx = (double)view_px_w / (double)logical_w;
    double sy = (double)view_px_h / (double)logical_h;
    double x0 = (double)item->x * sx;
    double y0 = (double)item->y * sy;
    double x1 = ((double)item->x + (double)item->width) * sx;
    double y1 = ((double)item->y + (double)item->height) * sy;
    if (x0 < 0.0) x0 = 0.0;
    if (y0 < 0.0) y0 = 0.0;
    if (x1 > (double)view_px_w) x1 = (double)view_px_w;
    if (y1 > (double)view_px_h) y1 = (double)view_px_h;
    if (x1 <= x0 || y1 <= y0) return -1;

    int32_t left   = (int32_t)(x0 + 0.5);
    int32_t top    = (int32_t)(y0 + 0.5);
    int32_t right  = (int32_t)(x1 + 0.5);
    int32_t bottom = (int32_t)(y1 + 0.5);
    if (left < 0) left = 0;
    if (top < 0) top = 0;
    if (right > view_px_w) right = view_px_w;
    if (bottom > view_px_h) bottom = view_px_h;
    if (right <= left || bottom <= top) return -1;

    if (out_left) *out_left = left;
    if (out_top) *out_top = top;
    if (out_right) *out_right = right;
    if (out_bottom) *out_bottom = bottom;
    return 0;
}

int burin_android_a11y_perform_action(
    BurinAndroidSession *s,
    uint32_t             action_id,
    int32_t              android_action,
    uint64_t             expected_generation,
    const uint8_t       *text_utf8,
    uint32_t             text_len
) {
    if (!s || !s->initialized || !s->action_surface) return -1;
    if (burin_action_surface_generation(s->action_surface) != expected_generation) return 0;

    switch (android_action) {
        case BURIN_ANDROID_A11Y_ACTION_CLICK:
            if (action_id == 0U) return 0;
            return (burin_action_surface_invoke_by_id(s->action_surface, action_id, 2U) == 1) ? 1 : 0;

        case BURIN_ANDROID_A11Y_ACTION_FOCUS:
            if (action_id == 0U) return 0;
            return (burin_action_surface_focus_by_id(s->action_surface, action_id) == 1) ? 1 : 0;

        case BURIN_ANDROID_A11Y_ACTION_CLEAR_FOCUS:
            (void)burin_action_surface_focus_by_id(s->action_surface, 0U);
            return 1;

        case BURIN_ANDROID_A11Y_ACTION_ACCESSIBILITY_FOCUS:
            if (action_id == 0U) return 0;
            if (!burin_android_a11y_has_action(s->action_surface, action_id)) return 0;
            s->a11y_focused_action_id = action_id;
            return 1;

        case BURIN_ANDROID_A11Y_ACTION_CLEAR_ACCESSIBILITY_FOCUS:
            if (s->a11y_focused_action_id == 0U) return 0;
            if (action_id != 0U && s->a11y_focused_action_id != action_id) return 0;
            s->a11y_focused_action_id = 0U;
            return 1;

        case BURIN_ANDROID_A11Y_ACTION_SET_TEXT:
            if (action_id == 0U) return 0;
            if (burin_action_surface_focus_by_id(s->action_surface, action_id) != 1) return 0;
            if (text_utf8 && text_len > 0U) {
                return (burin_android_session_on_ime_commit(s, text_utf8, text_len) == 0) ? 1 : 0;
            }
            if (text_len == 0U) {
                return (burin_android_session_on_ime_preedit(s, NULL, 0U, 0U) == 0) ? 1 : 0;
            }
            return 0;

        default:
            return 0;
    }
}

/* =========================================================================
 * Default Single-Host C Shim API (wraps g_and_default_session)
 * ========================================================================= */

int burin_android_host_init(const BurinMobileConfig *cfg, const BurinMobileCallbacks *cb) {
    if (cb) {
        g_and_default_cb = *cb;
        g_and_default_user_data = cfg ? cfg->user_data : NULL;
        g_and_has_default_cb = 1U;
    } else {
        memset(&g_and_default_cb, 0, sizeof(g_and_default_cb));
        g_and_default_user_data = NULL;
        g_and_has_default_cb = 0U;
    }
    return burin_android_session_init_in_place(&g_and_default_session, cfg, cb);
}

void burin_android_host_set_default_callbacks(const BurinMobileCallbacks *cb, void *user_data) {
    if (cb) {
        g_and_default_cb = *cb;
        g_and_default_user_data = user_data;
        g_and_has_default_cb = 1U;
    } else {
        memset(&g_and_default_cb, 0, sizeof(g_and_default_cb));
        g_and_default_user_data = NULL;
        g_and_has_default_cb = 0U;
    }
    if (g_and_default_session.initialized) {
        burin_android_session_set_callbacks(&g_and_default_session, cb, user_data);
    }
}

void burin_android_host_shutdown(void) {
    memset(&g_and_default_cb, 0, sizeof(g_and_default_cb));
    g_and_default_user_data = NULL;
    g_and_has_default_cb = 0U;
    burin_android_session_reset_fields(&g_and_default_session);
}

int burin_android_host_resize(uint32_t width, uint32_t height, float scale_factor, uint8_t orientation) {
    return burin_android_session_resize(&g_and_default_session, width, height, scale_factor, orientation);
}

int burin_android_host_step_frame(uint64_t dt_ns) {
    return burin_android_session_step_frame(&g_and_default_session, dt_ns);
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
    return burin_android_session_on_touch(
        &g_and_default_session,
        touch_id,
        phase,
        is_primary,
        logical_x,
        logical_y,
        pressure,
        radius_px
    );
}

int burin_android_host_on_pinch(uint8_t phase, float focal_x, float focal_y, float scale, float velocity) {
    return burin_android_session_on_pinch(&g_and_default_session, phase, focal_x, focal_y, scale, velocity);
}

int burin_android_host_on_pan(
    uint8_t phase,
    uint8_t finger_count,
    float   tx,
    float   ty,
    float   vx,
    float   vy
) {
    return burin_android_session_on_pan(&g_and_default_session, phase, finger_count, tx, ty, vx, vy);
}

void burin_android_host_set_window_insets(
    float   safe_top,
    float   safe_right,
    float   safe_bottom,
    float   safe_left,
    float   ime_bottom,
    uint8_t ime_visible
) {
    burin_android_session_set_window_insets(
        &g_and_default_session,
        safe_top,
        safe_right,
        safe_bottom,
        safe_left,
        ime_bottom,
        ime_visible
    );
}

int burin_android_host_on_ime_preedit(const uint8_t *utf8, uint32_t len, uint32_t cursor_offset) {
    return burin_android_session_on_ime_preedit(&g_and_default_session, utf8, len, cursor_offset);
}

int burin_android_host_on_ime_commit(const uint8_t *utf8, uint32_t len) {
    return burin_android_session_on_ime_commit(&g_and_default_session, utf8, len);
}

void burin_android_host_on_ime_delete(uint32_t before_count, uint32_t after_count, uint8_t is_code_points) {
    burin_android_session_on_ime_delete(&g_and_default_session, before_count, after_count, is_code_points);
}

void burin_android_host_on_lifecycle(uint8_t lifecycle_state) {
    burin_android_session_on_lifecycle(&g_and_default_session, lifecycle_state);
}

void burin_android_host_get_usable_viewport(float *out_x, float *out_y, float *out_w, float *out_h) {
    burin_android_session_get_usable_viewport(&g_and_default_session, out_x, out_y, out_w, out_h);
}

int burin_android_host_copy_argb8888(uint32_t *out_argb, uint32_t max_pixels, uint32_t *out_w, uint32_t *out_h) {
    return burin_android_session_copy_argb8888(&g_and_default_session, out_argb, max_pixels, out_w, out_h);
}

const uint8_t *burin_android_host_framebuffer_rgba(uint32_t *out_byte_len) {
    return burin_android_session_framebuffer_rgba(&g_and_default_session, out_byte_len);
}

const BurinInstance *burin_android_host_instances(uint32_t *out_count) {
    return burin_android_session_instances(&g_and_default_session, out_count);
}

const BurinMobileRuntime *burin_android_host_runtime_state(void) {
    return burin_android_session_runtime_state(&g_and_default_session);
}

int burin_android_host_set_gpu_mode(uint8_t enabled) {
    return burin_android_session_set_gpu_mode(&g_and_default_session, enabled);
}

BurinAtlasHandle *burin_android_host_atlas(void) {
    return burin_android_session_atlas(&g_and_default_session);
}

int burin_android_host_set_image_atlas(const BurinImageAtlasHandle *images) {
    return burin_android_session_set_image_atlas(&g_and_default_session, images);
}

int burin_android_host_load_ttf(uint8_t weight, const uint8_t *ttf_bytes, uint32_t ttf_len) {
    return burin_android_session_load_ttf(&g_and_default_session, weight, ttf_bytes, ttf_len);
}

int burin_android_host_load_system_fonts(void) {
    return burin_android_load_system_fonts(burin_android_session_atlas(&g_and_default_session));
}

BurinActionSurfaceHandle *burin_android_host_action_surface(void) {
    return burin_android_session_action_surface(&g_and_default_session);
}

int burin_android_host_publish_actions(const BurinActionDesc *actions, size_t action_count) {
    return burin_android_session_publish_actions(&g_and_default_session, actions, action_count);
}

int burin_android_host_poll_action(BurinActionEvent *out_event) {
    return burin_android_session_poll_action(&g_and_default_session, out_event);
}

int burin_android_host_replay_command_log(
    const uint8_t *wire_bytes,
    size_t         wire_len,
    uint32_t      *out_commands_applied,
    uint32_t      *out_frames_ticked,
    uint64_t      *out_state_hash
) {
    return burin_android_session_replay_command_log(
        &g_and_default_session,
        wire_bytes,
        wire_len,
        out_commands_applied,
        out_frames_ticked,
        out_state_hash
    );
}


#ifdef BURIN_ANDROID_HAS_JNI

static BurinAndroidSession *burin_android_from_jlong(jlong handle) {
    if (handle == 0) return NULL;
    return (BurinAndroidSession *)(intptr_t)handle;
}

static jlong burin_android_create_for_view(jint width, jint height, jfloat scale_factor, jboolean gpu_instanced) {
    if (width <= 0 || height <= 0) return 0;
    BurinMobileConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.width        = (uint32_t)width;
    cfg.height       = (uint32_t)height;
    cfg.scale_factor = (float)scale_factor;
    cfg.render_mode = gpu_instanced ? BURIN_MOBILE_RENDER_GPU_INSTANCED : BURIN_MOBILE_RENDER_CPU_FB;
    if (g_and_has_default_cb) {
        cfg.user_data = g_and_default_user_data;
    }
    const BurinMobileCallbacks *cb_ptr = g_and_has_default_cb ? &g_and_default_cb : NULL;
    BurinAndroidSession *session = burin_android_session_create(&cfg, cb_ptr);
    return (jlong)(intptr_t)session;
}

JNIEXPORT jlong JNICALL Java_dev_burin_host_BurinHostView_nativeCreate(
    JNIEnv *env, jobject thiz, jint width, jint height, jfloat scale_factor
) {
    (void)env;
    (void)thiz;
    return burin_android_create_for_view(width, height, scale_factor, JNI_FALSE);
}

JNIEXPORT jlong JNICALL Java_dev_burin_host_BurinHostView_nativeCreateWithMode(
    JNIEnv *env, jobject thiz, jint width, jint height, jfloat scale_factor, jboolean gpu_instanced
) {
    (void)env;
    (void)thiz;
    return burin_android_create_for_view(width, height, scale_factor, gpu_instanced);
}

JNIEXPORT void JNICALL Java_dev_burin_host_BurinHostView_nativeDestroy(
    JNIEnv *env,
    jobject thiz,
    jlong handle
) {
    (void)env;
    (void)thiz;
    burin_android_session_destroy(burin_android_from_jlong(handle));
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeSurfaceAttach(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jint width,
    jint height,
    jfloat scale_factor
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s || width <= 0 || height <= 0) return -1;
    return (jint)burin_android_session_attach_surface(s, (uint32_t)width, (uint32_t)height, (float)scale_factor);
}

JNIEXPORT void JNICALL Java_dev_burin_host_BurinHostView_nativeSurfaceDetach(
    JNIEnv *env,
    jobject thiz,
    jlong handle
) {
    (void)env;
    (void)thiz;
    burin_android_session_detach_surface(burin_android_from_jlong(handle));
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeResize(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jint width,
    jint height,
    jfloat scale_factor,
    jint orientation
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s || width <= 0 || height <= 0 || orientation < 0 || orientation > 3) return -1;
    return (jint)burin_android_session_resize(
        s,
        (uint32_t)width,
        (uint32_t)height,
        (float)scale_factor,
        (uint8_t)orientation
    );
}

JNIEXPORT jboolean JNICALL Java_dev_burin_host_BurinHostView_nativeTakeDamage(
    JNIEnv *env, jobject thiz, jlong handle, jboolean requested
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    return s && burin_android_take_damage(s, requested) ? JNI_TRUE : JNI_FALSE;
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeStepFrame(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jlong dt_ns
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s) return -1;
    uint64_t safe_dt = (dt_ns > 0) ? (uint64_t)dt_ns : 0U;
    return (jint)burin_android_session_step_frame(s, safe_dt);
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeCopyFramebufferArgb(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jintArray out_pixels,
    jintArray out_dims
) {
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!env || !s || !out_pixels) return -1;
    if (!s->initialized || !s->rgba) return -1;
    uint32_t w, h;
    size_t bytes = burin_android_cpu_size(s, &w, &h);
    if (!bytes || bytes > s->rgba_cap) return -1;
    if (out_dims && (*env)->GetArrayLength(env, out_dims) >= 2) {
        jint dims[2] = { (jint)w, (jint)h };
        (*env)->SetIntArrayRegion(env, out_dims, 0, 2, dims);
        if ((*env)->ExceptionCheck(env)) return -1;
    }
    jsize cap = (*env)->GetArrayLength(env, out_pixels);
    if ((size_t)cap < bytes / 4U) return -2;
    jint *dst = (*env)->GetIntArrayElements(env, out_pixels, NULL);
    if (!dst) return -1;
    int copied = burin_android_session_copy_argb8888(s, (uint32_t *)dst, (uint32_t)cap, NULL, NULL);
    (*env)->ReleaseIntArrayElements(env, out_pixels, dst, (copied > 0) ? 0 : JNI_ABORT);
    return (jint)copied;
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeOnTouch(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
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
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s || phase < 0 || phase > 3) return -1;
    return (jint)burin_android_session_on_touch(
        s,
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
    jlong handle,
    jint phase,
    jfloat focal_x,
    jfloat focal_y,
    jfloat scale,
    jfloat velocity
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s || phase < 0 || phase > 3) return -1;
    return (jint)burin_android_session_on_pinch(
        s,
        (uint8_t)phase,
        (float)focal_x,
        (float)focal_y,
        (float)scale,
        (float)velocity
    );
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeOnPan(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jint phase,
    jint finger_count,
    jfloat tx,
    jfloat ty,
    jfloat vx,
    jfloat vy
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s || phase < 0 || phase > 3) return -1;
    uint8_t fingers = (finger_count <= 0) ? 0U : (finger_count > 10 ? 10U : (uint8_t)finger_count);
    return (jint)burin_android_session_on_pan(
        s,
        (uint8_t)phase,
        fingers,
        (float)tx,
        (float)ty,
        (float)vx,
        (float)vy
    );
}

JNIEXPORT void JNICALL Java_dev_burin_host_BurinHostView_nativeSetWindowInsets(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jfloat safe_top,
    jfloat safe_right,
    jfloat safe_bottom,
    jfloat safe_left,
    jfloat ime_bottom,
    jint ime_visible
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s) return;
    burin_android_session_set_window_insets(
        s,
        (float)safe_top,
        (float)safe_right,
        (float)safe_bottom,
        (float)safe_left,
        (float)ime_bottom,
        ime_visible ? 1U : 0U
    );
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeOnImePreedit(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jbyteArray utf8,
    jint cursor_byte_offset
) {
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!env || !s || !utf8) return -1;
    jsize len = (*env)->GetArrayLength(env, utf8);
    if (len < 0) return -1;
    uint32_t safe_cursor = (cursor_byte_offset > 0) ? (uint32_t)cursor_byte_offset : 0U;
    if (len == 0) {
        return (jint)burin_android_session_on_ime_preedit(s, NULL, 0U, safe_cursor);
    }
    jbyte *bytes = (*env)->GetByteArrayElements(env, utf8, NULL);
    if (!bytes) return -1;
    int rc = burin_android_session_on_ime_preedit(s, (const uint8_t *)bytes, (uint32_t)len, safe_cursor);
    (*env)->ReleaseByteArrayElements(env, utf8, bytes, JNI_ABORT);
    return (jint)rc;
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeOnImeCommit(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jbyteArray utf8
) {
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!env || !s || !utf8) return -1;
    jsize len = (*env)->GetArrayLength(env, utf8);
    if (len <= 0) return 0;
    jbyte *bytes = (*env)->GetByteArrayElements(env, utf8, NULL);
    if (!bytes) return -1;
    int rc = burin_android_session_on_ime_commit(s, (const uint8_t *)bytes, (uint32_t)len);
    (*env)->ReleaseByteArrayElements(env, utf8, bytes, JNI_ABORT);
    return (jint)rc;
}

JNIEXPORT void JNICALL Java_dev_burin_host_BurinHostView_nativeOnImeDelete(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jint before_count,
    jint after_count,
    jint is_code_points
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s) return;
    uint32_t b = (before_count > 0) ? (uint32_t)before_count : 0U;
    uint32_t a = (after_count > 0) ? (uint32_t)after_count : 0U;
    burin_android_session_on_ime_delete(s, b, a, is_code_points ? 1U : 0U);
}

JNIEXPORT void JNICALL Java_dev_burin_host_BurinHostView_nativeOnLifecycle(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jint lifecycle_state
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s || lifecycle_state < 0 || lifecycle_state > 3) return;
    burin_android_session_on_lifecycle(s, (uint8_t)lifecycle_state);
}


JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeSetGpuMode(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jboolean enabled
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s) return -1;
    return (jint)burin_android_session_set_gpu_mode(s, enabled ? 1U : 0U);
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeIsGpuMode(
    JNIEnv *env,
    jobject thiz,
    jlong handle
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s) return 0;
    return (jint)burin_android_session_is_gpu_mode(s);
}

JNIEXPORT jstring JNICALL Java_dev_burin_host_BurinHostView_nativeGetGles3VertexShader(
    JNIEnv *env,
    jobject thiz
) {
    (void)thiz;
    if (!env) return NULL;
    uint32_t len = 0U;
    const uint8_t *src = burin_shader_gles3_vertex(&len);
    if (!src || len == 0U) return NULL;
    return (*env)->NewStringUTF(env, (const char *)src);
}

JNIEXPORT jstring JNICALL Java_dev_burin_host_BurinHostView_nativeGetGles3FragmentShader(
    JNIEnv *env,
    jobject thiz
) {
    (void)thiz;
    if (!env) return NULL;
    uint32_t len = 0U;
    const uint8_t *src = burin_shader_gles3_fragment(&len);
    if (!src || len == 0U) return NULL;
    return (*env)->NewStringUTF(env, (const char *)src);
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeCopyInstancesBytes(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jobject out_direct_buf
) {
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!env || !s || !out_direct_buf) return -1;
    uint32_t count = 0U;
    const BurinInstance *insts = burin_android_session_instances(s, &count);
    if (!insts || count == 0U) return 0;
    jlong cap = (*env)->GetDirectBufferCapacity(env, out_direct_buf);
    void *dst = (*env)->GetDirectBufferAddress(env, out_direct_buf);
    if (!dst || cap <= 0) return -1;
    uint32_t supported = 0U;
    (void)burin_android_filter_gpu_instances(insts, count, NULL, 0U, &supported);
    if (supported == 0U) return 0;
    size_t cap_items = (size_t)cap / sizeof(BurinInstance);
    if (cap_items < (size_t)supported) {
        size_t needed = (size_t)supported * sizeof(BurinInstance);
        return (needed <= (size_t)INT32_MAX) ? -(jint)needed : -1;
    }
    uint32_t copied = burin_android_filter_gpu_instances(
        insts, count, (BurinInstance *)dst, supported, NULL);
    return (jint)copied;
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeCopyAtlasR8IfChanged(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jint last_gen,
    jobject out_direct_buf,
    jintArray out_meta
) {
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!env || !s || !out_direct_buf) return -1;
    uint32_t w = 0U, h = 0U, gen = 0U;
    const uint8_t *px = burin_atlas_pixels_r8(burin_android_session_atlas(s), &w, &h, &gen);
    if (!px || w == 0U || h == 0U) return -1;
    if ((jint)gen == last_gen) return 0;
    size_t needed = (size_t)w * (size_t)h;
    jlong cap = (*env)->GetDirectBufferCapacity(env, out_direct_buf);
    void *dst = (*env)->GetDirectBufferAddress(env, out_direct_buf);
    if (!dst || cap < (jlong)needed) return -2;
    memcpy(dst, px, needed);
    if (out_meta && (*env)->GetArrayLength(env, out_meta) >= 3) {
        jint meta[3] = { (jint)w, (jint)h, (jint)gen };
        (*env)->SetIntArrayRegion(env, out_meta, 0, 3, meta);
    }
    return 1;
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeSetImageAtlas(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jlong image_atlas
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s) return -1;
    return (jint)burin_android_session_set_image_atlas(
        s, (const BurinImageAtlasHandle *)(intptr_t)image_atlas);
}

/* Returns the serial of this bind (1..UINT32_MAX), which the view passes back on release, or -1. */
JNIEXPORT jlong JNICALL Java_dev_burin_host_BurinHostView_nativeBindImageAtlas(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jlong image_atlas
) {
    (void)env;
    (void)thiz;
    return (jlong)burin_android_view_bind_image_atlas(
        burin_android_from_jlong(handle), (const BurinImageAtlasHandle *)(intptr_t)image_atlas);
}

/* Returns 1 with out_meta = {width, height, generation, binding} (width 0 = unbound), 0 if unchanged,
 * -1 on invalid input, or -BURIN_ANDROID_IMAGE_ATLAS_BYTES when out_direct_buf is NULL or too small. */
/* Unbinds only the bind that returned `binding`: the embedder or another view may have rebound since. */
JNIEXPORT void JNICALL Java_dev_burin_host_BurinHostView_nativeReleaseImageAtlas(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jlong expected,
    jlong binding
) {
    (void)env;
    (void)thiz;
    if (binding <= 0 || binding > (jlong)UINT32_MAX) return;
    burin_android_view_release_image_atlas(
        burin_android_from_jlong(handle), (const BurinImageAtlasHandle *)(intptr_t)expected, (uint32_t)binding);
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeCopyImageAtlasIfChanged(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jint last_binding,
    jint last_gen,
    jobject out_direct_buf,
    jintArray out_meta
) {
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!env || !s || !out_meta || (*env)->GetArrayLength(env, out_meta) < 4) return -1;
    uint8_t *dst = NULL;
    size_t cap = 0U;
    if (out_direct_buf) {
        jlong c = (*env)->GetDirectBufferCapacity(env, out_direct_buf);
        void *p = (*env)->GetDirectBufferAddress(env, out_direct_buf);
        if (p && c > 0) {
            dst = (uint8_t *)p;
            cap = (size_t)c;
        }
    }
    uint32_t meta[4] = { 0U, 0U, 0U, 0U };
    int rc = burin_android_copy_image_atlas_if_changed(
        s, (uint32_t)last_binding, (uint32_t)last_gen, dst, cap, meta);
    if (rc == -2) return -(jint)BURIN_ANDROID_IMAGE_ATLAS_BYTES;
    if (rc == 1) {
        jint jmeta[4] = { (jint)meta[0], (jint)meta[1], (jint)meta[2], (jint)meta[3] };
        (*env)->SetIntArrayRegion(env, out_meta, 0, 4, jmeta);
    }
    return (jint)rc;
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeLoadSystemFonts(
    JNIEnv *env,
    jobject thiz,
    jlong handle
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s) return -1;
    return (jint)burin_android_load_system_fonts(burin_android_session_atlas(s));
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeLoadTtf(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jint weight,
    jbyteArray ttf_bytes
) {
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!env || !s || !ttf_bytes || weight < 0 || weight > 3) return -1;
    jsize len = (*env)->GetArrayLength(env, ttf_bytes);
    if (len <= 0) return -1;
    jbyte *bytes = (*env)->GetByteArrayElements(env, ttf_bytes, NULL);
    if (!bytes) return -1;
    int rc = burin_android_session_load_ttf(s, (uint8_t)weight, (const uint8_t *)bytes, (uint32_t)len);
    (*env)->ReleaseByteArrayElements(env, ttf_bytes, bytes, JNI_ABORT);
    return (jint)rc;
}


JNIEXPORT jlong JNICALL Java_dev_burin_host_BurinHostView_nativeA11yGetGeneration(
    JNIEnv *env,
    jobject thiz,
    jlong handle
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    BurinActionSurfaceHandle *surf = burin_android_session_action_surface(s);
    if (!surf) return 0;
    return (jlong)burin_action_surface_generation(surf);
}

JNIEXPORT jlong JNICALL Java_dev_burin_host_BurinHostView_nativeA11yGetContentHash(
    JNIEnv *env,
    jobject thiz,
    jlong handle
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!s) return 0;
    return (jlong)burin_android_a11y_content_hash(s);
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeA11yGetCount(
    JNIEnv *env,
    jobject thiz,
    jlong handle
) {
    (void)env;
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    BurinActionSurfaceHandle *surf = burin_android_session_action_surface(s);
    if (!surf) return 0;
    size_t count = burin_action_surface_count(surf);
    return (count > (size_t)INT32_MAX) ? INT32_MAX : (jint)count;
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeA11yGetItemMeta(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jint index,
    jint view_px_w,
    jint view_px_h,
    jintArray out_meta
) {
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    BurinActionSurfaceHandle *surf = burin_android_session_action_surface(s);
    if (!env || !s || !surf || index < 0 || !out_meta) return -1;
    if ((*env)->GetArrayLength(env, out_meta) < 8) return -1;

    BurinActionItem item;
    if (burin_action_surface_get_item(surf, (size_t)index, &item) != 1) return 0;
    if (item.action_id == 0U) return 0;

    int32_t left = 0, top = 0, right = 0, bottom = 0;
    if (burin_android_a11y_project_rect(
            &item, s->rt.width, s->rt.height, (int32_t)view_px_w, (int32_t)view_px_h,
            &left, &top, &right, &bottom) != 0) {
        return 0;
    }

    jint meta[8] = {
        (jint)item.action_id,
        (jint)item.enabled,
        (jint)item.focused,
        (jint)item.checked,
        (jint)left,
        (jint)top,
        (jint)right,
        (jint)bottom
    };
    (*env)->SetIntArrayRegion(env, out_meta, 0, 8, meta);
    return 1;
}

JNIEXPORT jbyteArray JNICALL Java_dev_burin_host_BurinHostView_nativeA11yGetItemLabelUtf8(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jint index
) {
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    BurinActionSurfaceHandle *surf = burin_android_session_action_surface(s);
    if (!env || !surf || index < 0) return NULL;
    BurinActionItem item;
    if (burin_action_surface_get_item(surf, (size_t)index, &item) != 1) return NULL;
    size_t len = (size_t)item.label_len;
    if (len > sizeof(item.label_utf8)) len = sizeof(item.label_utf8);
    jbyteArray arr = (*env)->NewByteArray(env, (jsize)len);
    if (!arr) return NULL;
    if (len > 0U) {
        (*env)->SetByteArrayRegion(env, arr, 0, (jsize)len, (const jbyte *)item.label_utf8);
    }
    return arr;
}

JNIEXPORT jstring JNICALL Java_dev_burin_host_BurinHostView_nativeA11yGetItemIdString(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jint index
) {
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    BurinActionSurfaceHandle *surf = burin_android_session_action_surface(s);
    if (!env || !surf || index < 0) return NULL;
    BurinActionItem item;
    if (burin_action_surface_get_item(surf, (size_t)index, &item) != 1) return NULL;
    char id_buf[32];
    if (burin_android_a11y_format_id(item.action_id, id_buf, sizeof(id_buf)) <= 0) return NULL;
    return (*env)->NewStringUTF(env, id_buf);
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeA11yPerformAction(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jlong action_id,
    jint android_action,
    jlong expected_generation,
    jbyteArray text_utf8
) {
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!env || !s || action_id < 0 || action_id > 0xFFFFFFFFLL) return -1;
    uint32_t aid = (uint32_t)action_id;
    uint64_t gen = (uint64_t)expected_generation;
    if (text_utf8) {
        jsize len = (*env)->GetArrayLength(env, text_utf8);
        if (len < 0) return -1;
        if (len > 0) {
            jbyte *bytes = (*env)->GetByteArrayElements(env, text_utf8, NULL);
            if (!bytes) return -1;
            int rc = burin_android_a11y_perform_action(
                s, aid, (int32_t)android_action, gen, (const uint8_t *)bytes, (uint32_t)len);
            (*env)->ReleaseByteArrayElements(env, text_utf8, bytes, JNI_ABORT);
            return (jint)rc;
        }
    }
    return (jint)burin_android_a11y_perform_action(s, aid, (int32_t)android_action, gen, NULL, 0U);
}

JNIEXPORT jint JNICALL Java_dev_burin_host_BurinHostView_nativeReplayCommandLog(
    JNIEnv *env,
    jobject thiz,
    jlong handle,
    jbyteArray wire_bytes,
    jlongArray out_summary
) {
    (void)thiz;
    BurinAndroidSession *s = burin_android_from_jlong(handle);
    if (!env || !s || !wire_bytes) return -1;
    jsize len = (*env)->GetArrayLength(env, wire_bytes);
    if (len < 0) return -1;
    static const uint8_t empty_wire_byte = 0U;
    jbyte *bytes = NULL;
    const uint8_t *wire_ptr = &empty_wire_byte;
    if (len > 0) {
        bytes = (*env)->GetByteArrayElements(env, wire_bytes, NULL);
        if (!bytes) return -1;
        wire_ptr = (const uint8_t *)bytes;
    }
    uint32_t cmds = 0U, ticks = 0U;
    uint64_t hash = 0ULL;
    int rc = burin_android_session_replay_command_log(
        s,
        wire_ptr,
        (size_t)len,
        &cmds,
        &ticks,
        &hash
    );
    if (bytes) {
        (*env)->ReleaseByteArrayElements(env, wire_bytes, bytes, JNI_ABORT);
    }
    if (rc == 0 && out_summary) {
        jsize slen = (*env)->GetArrayLength(env, out_summary);
        if (slen >= 3) {
            jlong vals[3] = { (jlong)cmds, (jlong)ticks, (jlong)hash };
            (*env)->SetLongArrayRegion(env, out_summary, 0, 3, vals);
        }
    }
    return (jint)rc;
}

#endif /* BURIN_ANDROID_HAS_JNI */
