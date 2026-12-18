#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "burin_android_host.h"
static unsigned raster_calls;
static const BurinImageAtlasHandle *raster_images;
#define burin_rasterize_instances_rgba_for_display(...) \
    (++raster_calls, burin_rasterize_instances_rgba_for_display(__VA_ARGS__))
#define burin_rasterize_instances_rgba_for_display_with_atlases(insts, count, glyphs, images, ...) \
    (++raster_calls, raster_images = (images),                                                   \
     burin_rasterize_instances_rgba_for_display_with_atlases(insts, count, glyphs, images, __VA_ARGS__))
#include "burin_android_jni.c"
#undef burin_rasterize_instances_rgba_for_display
#undef burin_rasterize_instances_rgba_for_display_with_atlases
#include "burin_android_text_measure.c"

#define BURIN_CHECK(cond)                                                                    \
    do {                                                                                     \
        if (!(cond)) {                                                                       \
            fprintf(stderr, "BURIN_CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            return 1;                                                                        \
        }                                                                                    \
    } while (0)

typedef struct {
    BurinAndroidSession *session;
    BurinInstance        insts[2];
    int                  saw_null_fb;
    int                  switch_to_gpu_in_frame;
    int                  switch_to_cpu_in_frame;
    int                  switch_to_cpu_result;
    int                  safe_calls, keyboard_calls;
    float                safe_top, keyboard_bottom;
    int                  calls;
} AndroidGpuCtx;

static void android_gpu_on_frame(
    void                 *user_data,
    uint32_t              surface_id,
    uint32_t              width,
    uint32_t              height,
    float                 scale_factor,
    uint64_t              dt_ns,
    uint8_t              *out_rgba_or_bgra,
    const BurinInstance **out_instances,
    uint32_t             *out_instance_count
) {
    (void)surface_id;
    (void)width;
    (void)height;
    (void)scale_factor;
    (void)dt_ns;
    AndroidGpuCtx *ctx = (AndroidGpuCtx *)user_data;
    ctx->calls++;
    if (out_rgba_or_bgra == NULL) {
        ctx->saw_null_fb = 1;
    }
    if (ctx->switch_to_gpu_in_frame && ctx->session) {
        (void)burin_android_session_set_gpu_mode(ctx->session, 1U);
    }
    if (ctx->switch_to_cpu_in_frame && ctx->session) {
        ctx->switch_to_cpu_in_frame = 0;
        ctx->switch_to_cpu_result = burin_android_session_set_gpu_mode(ctx->session, 0U);
    }
    *out_instances      = ctx->insts;
    *out_instance_count = 2U;
}


static void android_transition_safe(void *ud, const BurinSafeAreaInsets *insets, uint8_t orientation, float scale) {
    (void)orientation; (void)scale;
    AndroidGpuCtx *ctx = ud;
    ctx->safe_calls++;
    ctx->safe_top = insets->top;
}
static void android_transition_keyboard(void *ud, float bottom, uint8_t visible) {
    (void)visible;
    AndroidGpuCtx *ctx = ud;
    ctx->keyboard_calls++;
    ctx->keyboard_bottom = bottom;
}

static int32_t android_test_measure_text_cb(
    void          *user_data,
    const uint8_t *text_ptr,
    uint32_t       text_len,
    float          max_width_pt,
    float          font_size_pt,
    uint8_t        weight,
    float         *out_width_pt,
    float         *out_height_pt
) {
    (void)text_ptr;
    int *fail = (int *)user_data;
    if (fail && *fail) return -2;
    float char_w = font_size_pt * (weight >= 2U ? 0.80f : 0.70f);
    float raw_w  = (float)text_len * char_w;
    float lines  = (max_width_pt > 0.0f) ? ceilf(raw_w / max_width_pt) : 1.0f;
    if (lines < 1.0f) lines = 1.0f;
    *out_width_pt  = (max_width_pt > 0.0f && raw_w > max_width_pt) ? max_width_pt : ceilf(raw_w);
    *out_height_pt = ceilf(lines * font_size_pt * 1.45f);
    return 0;
}

typedef struct {
    char committed[128];
    uint32_t commit_calls;
} AndroidA11yImeCtx;

static void android_a11y_on_ime_commit(void *user_data, const uint8_t *utf8, uint32_t len) {
    AndroidA11yImeCtx *ctx = (AndroidA11yImeCtx *)user_data;
    if (!ctx || !utf8) return;
    uint32_t n = (len < sizeof(ctx->committed) - 1U) ? len : (uint32_t)(sizeof(ctx->committed) - 1U);
    memcpy(ctx->committed, utf8, n);
    ctx->committed[n] = '\0';
    ctx->commit_calls += 1U;
}

typedef struct ReplayCbTracker {
    uint32_t safe_area_calls;
    uint32_t keyboard_calls;
    uint32_t touch_calls;
    uint32_t lifecycle_calls;
} ReplayCbTracker;

static void on_replay_safe_area(void *ud, const BurinSafeAreaInsets *insets, uint8_t orient, float scale) {
    (void)insets; (void)orient; (void)scale;
    ((ReplayCbTracker *)ud)->safe_area_calls++;
}
static void on_replay_keyboard(void *ud, float bottom_pt, uint8_t visible) {
    (void)bottom_pt; (void)visible;
    ((ReplayCbTracker *)ud)->keyboard_calls++;
}
static void on_replay_touch(void *ud, const BurinTouchPoint *pt) {
    (void)pt;
    ((ReplayCbTracker *)ud)->touch_calls++;
}
static void on_replay_lifecycle(void *ud, uint8_t lc) {
    (void)lc;
    ((ReplayCbTracker *)ud)->lifecycle_calls++;
}

typedef struct {
    const BurinFrame *frames;
    uint32_t count;
    uint32_t calls;
    int mismatch;
} ImeTracker;

static void on_ime_commit(void *ud, const uint8_t *text, uint32_t len) {
    ImeTracker *tracker = (ImeTracker *)ud;
    if (tracker->calls >= tracker->count) {
        tracker->mismatch = 1;
        return;
    }
    const BurinFrame *frame = &tracker->frames[tracker->calls++];
    if (len != frame->payload[28] || memcmp(text, frame->payload + 29, len) != 0) {
        tracker->mismatch = 1;
    }
}

static int test_ime_replay(BurinAndroidSession *s, uint32_t count, int with_callback) {
    /* A, ten 51-byte commits, then a three-byte UTF-8 commit across the queue limit. */
    BurinFrame log[1 + 12 + BURIN_MOBILE_MAX_TOUCH_POINTS] = {0};
    BurinFrame *frames = log + 1;
    BURIN_CHECK(count == 1U || count == 12U);
    const uint32_t commit_tag = 0x4D494D43U; /* MIMC */
    for (uint32_t i = 0; i < count; ++i) {
        BurinFrame *f = &frames[i];
        f->header.magic   = BURIN_ETCH_MAGIC;
        f->header.version = BURIN_ETCH_VERSION;
        f->header.opcode  = BURIN_OP_FORWARD_INPUT;
        f->header.seq     = i + 1U;
        f->payload[4]     = BURIN_INPUT_TEXT;
        memcpy(f->payload + 24, &commit_tag, sizeof(commit_tag));
        f->payload[28] = i == 0U ? 1U : i == 11U ? 3U : 51U;
        if (i == 11U) memcpy(f->payload + 29, "\xE6\x97\xA5", 3U);
        else memset(f->payload + 29, 'A' + (int)i, f->payload[28]);
        f->header.checksum = burin_android_crc32c_frame((const uint8_t *)f);
    }

    ImeTracker tracker = { .frames = frames, .count = count };
    BurinMobileCallbacks cb = {0};
    if (with_callback) cb.on_ime_commit = on_ime_commit;
    burin_android_session_set_callbacks(s, &cb, &tracker);
    BurinMobileHandle *mobile = burin_android_session_mobile(s);
    BURIN_CHECK(burin_mobile_reset_baseline(mobile) == 0);
    for (uint32_t i = 0; i < count; ++i) {
        const uint8_t *payload = frames[i].payload;
        BURIN_CHECK(burin_android_session_on_ime_commit(s, payload + 29, payload[28]) == 0);
    }
    const uint32_t calls = with_callback ? count : 0U;
    BURIN_CHECK(tracker.calls == calls && !tracker.mismatch);
    uint64_t live_hash = burin_mobile_state_hash(mobile);
    uint8_t live[BURIN_MOBILE_MAX_IME_BYTES], replay[BURIN_MOBILE_MAX_IME_BYTES];
    int32_t pending = burin_mobile_consume_committed_ime(mobile, live, sizeof(live));
    BURIN_CHECK(pending == (with_callback ? 0 : count == 1U ? 1 : 511));

    const uint8_t *wire = (const uint8_t *)frames;
    const size_t bytes = count * sizeof(BurinFrame);
    for (int pass = 0; pass < 2; ++pass) {
        tracker.calls = 0U;
        uint32_t commands = 0U, ticks = 1U;
        uint64_t hash = 0U;
        BURIN_CHECK(burin_android_session_replay_command_log(s, wire, bytes, &commands, &ticks, &hash) == 0);
        BURIN_CHECK(commands == count && ticks == 0U && tracker.calls == calls && !tracker.mismatch);
        BURIN_CHECK(hash == live_hash && hash == burin_mobile_state_hash(mobile));
        BURIN_CHECK(burin_mobile_consume_committed_ime(mobile, replay, sizeof(replay)) == pending);
        BURIN_CHECK(memcmp(live, replay, (size_t)pending) == 0);
    }

    if (count == 12U) {
        /* One touch before the commits must still occupy a slot after them. */
        for (uint32_t i = 0; i <= BURIN_MOBILE_MAX_TOUCH_POINTS; ++i) {
            BurinTouchPoint touch = { .touch_id = i + 1U, .phase = BURIN_TOUCH_PHASE_BEGAN };
            uint32_t slot = i == 0U ? 0U : count + i;
            BURIN_CHECK(burin_mobile_trace_encode_touch(slot, &touch, (uint8_t *)&log[slot]) == 0);
        }
        const uint8_t *mixed = (const uint8_t *)log;
        uint64_t before = burin_mobile_state_hash(mobile);
        tracker.calls = 0U;
        BURIN_CHECK(burin_android_session_replay_command_log(s, mixed, sizeof(log), NULL, NULL, NULL) == -2);
        BURIN_CHECK(tracker.calls == 0U && burin_mobile_state_hash(mobile) == before);
        BURIN_CHECK(burin_android_session_replay_command_log(
            s, mixed, sizeof(log) - sizeof(BurinFrame), NULL, NULL, NULL) == 0);
        BURIN_CHECK(tracker.calls == calls && !tracker.mismatch);
    }

    /* Even after overflow, a checksummed but malformed tail rejects the entire log. */
    BurinFrame *last = &frames[count];
    *last = frames[count - 1U];
    last->header.seq++;
    last->payload[29] = 0xFFU;
    last->header.checksum = burin_android_crc32c_frame((const uint8_t *)last);
    tracker.calls = 0U;
    uint64_t before = burin_mobile_state_hash(mobile);
    BURIN_CHECK(burin_android_session_replay_command_log(s, wire, bytes + sizeof(*last), NULL, NULL, NULL) == -2);
    BURIN_CHECK(tracker.calls == 0U && burin_mobile_state_hash(mobile) == before);
    burin_android_session_set_callbacks(s, NULL, NULL);
    return 0;
}

static int check_physical_framebuffer(void) {
    BURIN_CHECK(burin_android_framebuffer_size(2048, 512, 4, NULL, NULL) == 64U * 1024U * 1024U);
    BURIN_CHECK(burin_android_framebuffer_size(2048, 513, 4, NULL, NULL) == 0U);
    BURIN_CHECK(burin_android_framebuffer_size(2049, 1, 4, NULL, NULL) == 0U);
    BURIN_CHECK(burin_android_framebuffer_size(1, 1, 0.5f, NULL, NULL) == 4U);
    BURIN_CHECK(burin_android_framebuffer_size(1, 1, NAN, NULL, NULL) == 0U);
    AndroidGpuCtx ctx = {0};
    ctx.insts[0].rect[0] = 4.25f;
    ctx.insts[0].rect[1] = 2.5f;
    ctx.insts[0].rect[2] = 0.75f;
    ctx.insts[0].rect[3] = 8.25f;
    ctx.insts[0].fill_rgba[0] = ctx.insts[0].fill_rgba[3] = 1.0f;
    ctx.insts[1] = ctx.insts[0];
    BurinMobileConfig cfg = {.width = 2048, .height = 513, .scale_factor = 4, .user_data = &ctx};
    BurinMobileCallbacks callbacks = {.on_frame = android_gpu_on_frame};
    BURIN_CHECK(burin_android_session_create(&cfg, &callbacks) == NULL);
    cfg.width = 3840; cfg.height = 2160; cfg.scale_factor = 2;
    BURIN_CHECK(burin_android_session_create(&cfg, &callbacks) == NULL);
    cfg.render_mode = BURIN_MOBILE_RENDER_GPU_INSTANCED;
    BurinAndroidSession *large_gpu = burin_android_session_create(&cfg, &callbacks);
    BURIN_CHECK(large_gpu && large_gpu->gpu_instanced && large_gpu->rgba == NULL);
    burin_android_session_destroy(large_gpu);
    cfg.render_mode = BURIN_MOBILE_RENDER_CPU_FB;
    cfg.width = 40; cfg.height = 20; cfg.scale_factor = 1;
    BurinAndroidSession *s = burin_android_session_create(&cfg, &callbacks);
    BURIN_CHECK(s);
    const float scales[] = {1.0f, 2.625f, 3.0f, 0.5f};
    uint32_t argb[120 * 60], bytes, pw, ph;
    uint8_t expected[sizeof(argb)];
    for (size_t i = 0; i < sizeof(scales) / sizeof(scales[0]); i++) {
        float d = scales[i];
        uint32_t w = i == 2 ? 20 : 40, h = i == 2 ? 40 : 20;
        BURIN_CHECK(burin_android_session_resize(s, w, h, d, w > h ? 1 : 0) == 0);
        BURIN_CHECK(burin_android_session_step_frame(s, 16666667U) == 2);
        uint32_t fw = (uint32_t)roundf(w * d), fh = (uint32_t)roundf(h * d);
        const uint8_t *pixels = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(pixels && bytes == fw * fh * 4U);
        BURIN_CHECK(burin_rasterize_instances_rgba(ctx.insts, 2, s->atlas, expected, fw, fh, d,
                                                   0.067f, 0.075f, 0.090f, 1.0f) != 0);
        BURIN_CHECK(!memcmp(pixels, expected, bytes));
        BURIN_CHECK(burin_android_session_copy_argb8888(s, argb, fw * fh - 1U, NULL, NULL) == -2);
        BURIN_CHECK(burin_android_session_copy_argb8888(s, argb, fw * fh, &pw, &ph) == (int)(fw * fh));
        BURIN_CHECK(pw == fw && ph == fh && argb[0] == 0xff111317U);
        BURIN_CHECK(s->rt.width == w && s->rt.height == h && s->rt.scale_factor == d);
    }
    BURIN_CHECK(burin_android_session_resize(s, 40, 20, 3, 1) == 0);
    BURIN_CHECK(burin_android_session_on_touch(s, 1, BURIN_TOUCH_PHASE_BEGAN, 1, 4.5f, 5, 1, 1) == 0);
    BURIN_CHECK(s->rt.touches[0].logical_x == 4.5f && s->rt.touches[0].logical_y == 5);
    uint8_t *old = s->rgba;
    BURIN_CHECK(burin_android_session_resize(s, 2048, 513, 4, 1) < 0);
    BURIN_CHECK(s->rgba == old && s->rt.width == 40 && s->rt.scale_factor == 3);
    BurinSafeAreaInsets safe = {0};
    uint8_t wire[256];
    BURIN_CHECK(burin_mobile_trace_encode_resize(1, 2048, 513, 1, 1, wire) == 0);
    BURIN_CHECK(burin_mobile_trace_encode_safe_area(2, &safe, 1, 4, wire + 128) == 0);
    BURIN_CHECK(burin_android_session_replay_command_log(s, wire, sizeof wire, NULL, NULL, NULL) == -2);
    BURIN_CHECK(s->rgba == old && s->rt.width == 40 && s->rt.scale_factor == 3);
    BURIN_CHECK(burin_mobile_trace_encode_safe_area(1, &safe, 1, 4, wire) == 0);
    BURIN_CHECK(burin_android_session_replay_command_log(s, wire, 128, NULL, NULL, NULL) == 0);
    BURIN_CHECK(burin_android_session_framebuffer_rgba(s, &bytes) && bytes == 160U * 80U * 4U);
    BURIN_CHECK(burin_android_session_set_gpu_mode(s, 1) == 0 && !s->rgba);
    BURIN_CHECK(burin_android_session_resize(s, 2048, 513, 4, 1) == 0);
    BURIN_CHECK(burin_android_session_set_gpu_mode(s, 0) < 0 && s->gpu_instanced && !s->rgba);
    BURIN_CHECK(burin_android_session_resize(s, 40, 20, 3, 1) == 0);
    BURIN_CHECK(burin_android_session_set_gpu_mode(s, 0) == 0);
    BURIN_CHECK(burin_android_session_framebuffer_rgba(s, &bytes) && bytes == 120U * 60U * 4U);
    /* Ordinary host calls allow omitted density. The wire protocol requires
     * an explicit finite density in [0.5,4] on every resize/safe-area event. */
    BURIN_CHECK(burin_android_session_resize(s, 40, 20, 0, 1) == 0);
    BURIN_CHECK(s->rt.scale_factor == 3);
    burin_android_session_apply_safe_area(s, &safe, 1, 0);
    BURIN_CHECK(s->rt.scale_factor == 3);
    BURIN_CHECK(burin_android_session_resize(s, 40, 20, NAN, 1) == -1);
    const float invalid_scales[] = {0, -1, 0.25f, 4.5f, NAN, INFINITY};
    for (size_t i = 0; i < sizeof invalid_scales / sizeof *invalid_scales; ++i) {
        BURIN_CHECK(burin_mobile_trace_encode_resize(1, 40, 20, invalid_scales[i], 1, wire) == -2);
        BURIN_CHECK(burin_mobile_trace_encode_safe_area(1, &safe, 1, invalid_scales[i], wire) == -2);
    }
    /* Exercise the decoder and replay entry point too, using real encoded
     * frames with only the density bytes changed to an omitted zero. */
    for (int kind = 0; kind < 2; ++kind) {
        float encoded_scale = 2.625f;
        BURIN_CHECK((kind
            ? burin_mobile_trace_encode_safe_area(1, &safe, 1, encoded_scale, wire)
            : burin_mobile_trace_encode_resize(1, 40, 20, encoded_scale, 1, wire)) == 0);
        BurinMobileTraceEvent decoded;
        BURIN_CHECK(burin_mobile_trace_decode_frame(wire, &decoded) == 0);
        BURIN_CHECK(decoded.scale_factor == encoded_scale);
        unsigned changed = 0;
        for (size_t off = 0; off + 4 <= 128; ++off) {
            if (!memcmp(wire + off, &encoded_scale, 4)) {
                memset(wire + off, 0, 4);
                ++changed;
            }
        }
        BURIN_CHECK(changed == 1);
        uint32_t checksum = burin_android_crc32c_frame(wire);
        memcpy(wire + 12, &checksum, sizeof checksum);
        BURIN_CHECK(burin_mobile_trace_decode_frame(wire, &decoded) == -2);
        uint64_t prior_hash = burin_mobile_state_hash(s->mobile);
        BURIN_CHECK(burin_android_session_replay_command_log(s, wire, 128, NULL, NULL, NULL) == -2);
        BURIN_CHECK(burin_mobile_state_hash(s->mobile) == prior_hash);
        BURIN_CHECK(s->rt.width == 40 && s->rt.height == 20 && s->rt.scale_factor == 3);
    }
    uint8_t scales_wire[3 * 128];
    safe.top = 2;
    BURIN_CHECK(burin_mobile_trace_encode_resize(1, 30, 40, 2, 1, scales_wire) == 0);
    BURIN_CHECK(burin_mobile_trace_encode_safe_area(2, &safe, 1, 3, scales_wire + 128) == 0);
    BURIN_CHECK(burin_mobile_trace_encode_resize(3, 20, 40, 0.5f, 0, scales_wire + 256) == 0);
    uint32_t commands = 0;
    BURIN_CHECK(burin_android_session_replay_command_log(s, scales_wire, sizeof scales_wire, &commands, NULL, NULL) == 0);
    BURIN_CHECK(commands == 3 && s->rt.width == 20 && s->rt.height == 40 && s->rt.scale_factor == 0.5f);
    BURIN_CHECK(s->rt.safe_area.top == 2);
    BURIN_CHECK(burin_android_session_framebuffer_rgba(s, &bytes) && bytes == 10U * 20U * 4U);
    /* GPU preflight cannot reserve for a CPU mode selected by a tick callback.
     * Resize and safe-area failures must still terminate replay at execution. */
    ctx.session = s;
    s->cb.on_safe_area_changed = android_transition_safe;
    s->cb.on_keyboard_inset = android_transition_keyboard;
    for (int kind = 0; kind < 3; ++kind) {
        BURIN_CHECK(burin_android_session_set_gpu_mode(s, 1) == 0);
        BURIN_CHECK(burin_android_session_resize(s, 2048, 513, 1, 1) == 0);
        burin_android_session_set_window_insets(s, 5, 0, 0, 0, 10, 1);
        ctx.safe_calls = ctx.keyboard_calls = 0;
        ctx.switch_to_cpu_in_frame = 1;
        ctx.switch_to_cpu_result = -99;
        BURIN_CHECK(burin_mobile_trace_encode_tick(1, 16666667, wire) == 0);
        if (kind == 1) {
            BURIN_CHECK(burin_mobile_trace_encode_safe_area(2, &safe, 1, 4, wire + 128) == 0);
        } else {
            BURIN_CHECK(burin_mobile_trace_encode_resize(2, kind ? 20 : 2048,
                                                        kind ? 10 : 513, kind ? 2 : 4, 1, wire + 128) == 0);
        }
        commands = 99;
        uint32_t ticks = 99;
        int rc = burin_android_session_replay_command_log(s, wire, sizeof wire, &commands, &ticks, NULL);
        BURIN_CHECK(ctx.switch_to_cpu_result == 0 && s->gpu_instanced == 0);
        BURIN_CHECK(ctx.safe_calls == 1 && ctx.safe_top == 0);
        BURIN_CHECK(ctx.keyboard_calls == 1 && ctx.keyboard_bottom == 0);
        if (kind < 2) {
            BURIN_CHECK(rc == -2 && commands == 99 && ticks == 99);
            BURIN_CHECK(s->rt.width == 2048 && s->rt.height == 513 && s->rt.scale_factor == 1);
            BURIN_CHECK(burin_android_session_framebuffer_rgba(s, &bytes) && bytes == 2048U * 513U * 4U);
        } else {
            BURIN_CHECK(rc == 0 && commands == 2 && ticks == 1);
            BURIN_CHECK(s->rt.width == 20 && s->rt.height == 10 && s->rt.scale_factor == 2);
            BURIN_CHECK(burin_android_session_framebuffer_rgba(s, &bytes) && bytes == 40U * 20U * 4U);
        }
    }
    /* A CPU session may enter GPU mode inside an earlier callback. */
    for (int kind = 0; kind < 3; ++kind) {
        BURIN_CHECK(burin_android_session_resize(s, 2048, 513, 1, 1) == 0);
        BURIN_CHECK(burin_android_session_set_gpu_mode(s, 0) == 0);
        ctx.switch_to_gpu_in_frame = kind != 2;
        BURIN_CHECK(burin_mobile_trace_encode_tick(1, 16666667, wire) == 0);
        if (kind == 1) {
            BURIN_CHECK(burin_mobile_trace_encode_safe_area(2, &safe, 1, 4, wire + 128) == 0);
        } else {
            BURIN_CHECK(burin_mobile_trace_encode_resize(2, 2048, 513, 4, 1, wire + 128) == 0);
        }
        int rc = burin_android_session_replay_command_log(s, wire, sizeof wire, &commands, NULL, NULL);
        if (kind != 2) BURIN_CHECK(rc == 0 && s->gpu_instanced && !s->rgba && s->rt.scale_factor == 4);
        else BURIN_CHECK(rc == -2 && !s->gpu_instanced && s->rt.scale_factor == 1);
    }
    ctx.switch_to_gpu_in_frame = 0;
    burin_android_session_destroy(s);
    return 0;
}

/* Exact 40x20 logical viewport at 2x: on_frame width/height stay 40x20 in both
 * modes. Default writers use 40-pixel rows and the host scales them 2x; opt-in
 * writers use 80-pixel rows from framebuffer_dimensions. */
typedef struct {
    BurinAndroidSession *session;
    unsigned calls;
    uint32_t row_w, row_h;
} AndroidQuadCtx;
static uint32_t android_quad_rgb(uint32_t x, uint32_t y, uint32_t w, uint32_t h) {
    static const uint32_t rgb[4] = {0xFF0000U, 0x00FF00U, 0x0000FFU, 0xFFFF00U};
    return rgb[(y >= h / 2) * 2 + (x >= w / 2)];
}
static void android_quad_frame(void *ud, uint32_t sid, uint32_t w, uint32_t h, float scale,
                               uint64_t dt, uint8_t *pixels, const BurinInstance **instances, uint32_t *count) {
    (void)sid; (void)dt;
    AndroidQuadCtx *ctx = ud;
    uint32_t rw = w, rh = h;
    if (ctx->session->physical_callback_framebuffer &&
        burin_android_session_framebuffer_dimensions(ctx->session, &rw, &rh)) abort();
    if (w != 40 || h != 20 || scale != 2.0f || !pixels) abort();
    for (uint32_t y = 0; y < rh; ++y) for (uint32_t x = 0; x < rw; ++x) {
        uint32_t c = android_quad_rgb(x, y, rw, rh);
        uint8_t *p = pixels + ((size_t)y * rw + x) * 4;
        p[0] = (uint8_t)(c >> 16); p[1] = (uint8_t)(c >> 8); p[2] = (uint8_t)c; p[3] = 255;
    }
    pixels[((size_t)1 * rw + 3) * 4 + 1] = 0x80; // single row-layout marker at (3, 1)
    ctx->row_w = rw;
    ctx->row_h = rh;
    ctx->calls++;
    *instances = NULL;
    *count = 0;
}
static int check_exact_2x_quadrants(void) {
    AndroidQuadCtx ctx = {0};
    BurinMobileConfig cfg = {.width = 40, .height = 20, .scale_factor = 2.0f, .user_data = &ctx};
    BurinMobileCallbacks cb = {.on_frame = android_quad_frame};
    ctx.session = burin_android_session_create(&cfg, &cb);
    BURIN_CHECK(ctx.session && !ctx.session->physical_callback_framebuffer);
    static uint32_t argb[80 * 40];
    for (int physical = 0; physical < 2; ++physical) {
        if (physical) BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(ctx.session, 1) == 0);
        BURIN_CHECK(burin_android_session_step_frame(ctx.session, 1) == 0);
        BURIN_CHECK(ctx.calls == (unsigned)physical + 1U);
        BURIN_CHECK(ctx.row_w == (physical ? 80U : 40U) && ctx.row_h == (physical ? 40U : 20U));
        uint32_t fw = 0, fh = 0, aw = 0, ah = 0;
        BURIN_CHECK(burin_android_session_framebuffer_dimensions(ctx.session, &fw, &fh) == 0);
        BURIN_CHECK(fw == 80 && fh == 40);
        BURIN_CHECK(burin_android_session_copy_argb8888(ctx.session, argb, 80 * 40, &aw, &ah) == 80 * 40);
        BURIN_CHECK(aw == 80 && ah == 40);
        for (uint32_t y = 0; y < 40; ++y) for (uint32_t x = 0; x < 80; ++x) {
            /* Logical marker covers physical 2x2 block (6..7, 2..3); physical marker one pixel. */
            int marked = physical ? (x == 3 && y == 1) : (x / 2 == 3 && y / 2 == 1);
            uint32_t want = 0xFF000000U | android_quad_rgb(x, y, 80, 40);
            if (marked) want = (want & 0xFFFF00FFU) | 0x8000U;
            BURIN_CHECK(argb[(size_t)y * 80 + x] == want);
        }
    }
    burin_android_session_set_callbacks(ctx.session, &cb, &ctx);
    BURIN_CHECK(!ctx.session->physical_callback_framebuffer);
    BURIN_CHECK(burin_android_session_step_frame(ctx.session, 1) == 0);
    BURIN_CHECK(ctx.row_w == 40 && ctx.row_h == 20);
    burin_android_session_destroy(ctx.session);
    return 0;
}

typedef struct {
    BurinAndroidSession *session;
    unsigned calls;
    int physical;
} AndroidRawCtx;
static void android_raw_frame(void *ud, uint32_t sid, uint32_t w, uint32_t h, float scale,
                              uint64_t dt, uint8_t *pixels, const BurinInstance **instances, uint32_t *count) {
    (void)sid; (void)scale; (void)dt;
    AndroidRawCtx *ctx = ud;
    uint32_t pw = w, ph = h;
    if (ctx->physical && burin_android_session_framebuffer_dimensions(ctx->session, &pw, &ph)) abort();
    if (w != 4 || h != 3 || !pixels) abort();
    // Verify the full logical/physical input was cleared on every frame.
    for (uint32_t i = 0; i < pw * ph; ++i)
        if (pixels[4*i] != 17 || pixels[4*i+1] != 19 || pixels[4*i+2] != 23 || pixels[4*i+3] != 255) abort();
    pixels[(pw * ph - 1) * 4] = 202;
    pixels[(pw + 1) * 4] = 200; // A second-row pixel reveals incorrect row stride.
    if (ctx->calls == 0) pixels[0] = 201;
    ctx->calls++;
    *instances = NULL;
    *count = 0;
}
static int check_raw_callback_stride(void) {
    const float scales[] = {0.5f, 1, 1.625f, 3};
    for (size_t d = 0; d < sizeof scales / sizeof *scales; ++d) {
        AndroidRawCtx ctx = {0};
        BurinMobileConfig cfg = {.width=4, .height=3, .scale_factor=scales[d], .user_data=&ctx};
        BurinMobileCallbacks cb = {.on_frame=android_raw_frame};
        ctx.session = burin_android_session_create(&cfg, &cb);
        BURIN_CHECK(ctx.session);
        for (int physical = 0; physical < 2; ++physical) {
            ctx.physical = physical;
            ctx.calls = 0;
            BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(ctx.session, physical) == 0);
            for (int frame = 0; frame < 2; ++frame) {
                BURIN_CHECK(burin_android_session_step_frame(ctx.session, 1) == 0);
                uint32_t pw, ph, bytes;
                BURIN_CHECK(burin_android_session_framebuffer_dimensions(ctx.session, &pw, &ph) == 0);
                const uint8_t *out = burin_android_session_framebuffer_rgba(ctx.session, &bytes);
                uint32_t argb[12 * 9], aw, ah;
                BURIN_CHECK(burin_android_session_copy_argb8888(ctx.session, argb, pw * ph, &aw, &ah) == (int)(pw * ph));
                BURIN_CHECK(aw == pw && ah == ph);
                BURIN_CHECK(burin_android_session_copy_argb8888(ctx.session, argb, pw * ph - 1, NULL, NULL) == -2);
                BURIN_CHECK(out && bytes == pw * ph * 4);
                for (uint32_t y = 0; y < ph; ++y) for (uint32_t x = 0; x < pw; ++x) {
                    uint32_t sx = physical ? x : x * 4 / pw, sy = physical ? y : y * 3 / ph;
                    uint8_t expected = sy == 1 && sx == 1 ? 200
                        : sy == (physical ? ph : 3) - 1 && sx == (physical ? pw : 4) - 1 ? 202
                        : frame == 0 && sx == 0 && sy == 0 ? 201 : 17;
                    BURIN_CHECK(out[((size_t)y * pw + x) * 4] == expected);
                }
            }
        }
        size_t physical_bytes = burin_android_cpu_size(ctx.session, NULL, NULL);
        BURIN_CHECK(ctx.session->rgba_cap == (physical_bytes > 48 ? physical_bytes : 48));
        burin_android_session_destroy(ctx.session);
    }
    return 0;
}

typedef struct {
    BurinAndroidSession *session;
    unsigned calls;
    int physical;
    unsigned keyboard_calls;
} AndroidAdmissionCtx;

static void android_context_touch(void *user, const BurinTouchPoint *point) {
    (void)point;
    ++*(int *)user;
}

static void android_admission_keyboard(void *ud, float bottom, uint8_t visible) {
    (void)bottom; (void)visible;
    ((AndroidAdmissionCtx *)ud)->keyboard_calls++;
}

static void android_admission_frame(void *ud, uint32_t sid, uint32_t w, uint32_t h, float scale,
                                    uint64_t dt, uint8_t *pixels, const BurinInstance **instances, uint32_t *count) {
    (void)sid; (void)scale; (void)dt;
    AndroidAdmissionCtx *ctx = ud;
    ctx->calls++;
    if (pixels) {
        if (ctx->physical && burin_android_session_framebuffer_dimensions(ctx->session, &w, &h)) abort();
        pixels[0] = 200;
        pixels[(size_t)w * h * 4 - 1] = 123;
    }
    *instances = NULL;
    *count = 0;
}

static int check_cpu_admission(void) {
    AndroidAdmissionCtx ctx = {0};
    BurinMobileConfig cfg = {.width=4096, .height=4097, .scale_factor=0.5f, .user_data=&ctx};
    BurinMobileCallbacks cb = {.on_frame=android_admission_frame};
    BURIN_CHECK(burin_android_framebuffer_size(4096, 4097, 0.5f, NULL, NULL) != 0);
    BURIN_CHECK(burin_android_framebuffer_size(4096, 4097, 1, NULL, NULL) == 0);
    BURIN_CHECK(burin_android_session_create(&cfg, &cb) == NULL);
    cfg.render_mode = BURIN_MOBILE_RENDER_GPU_INSTANCED;
    BurinAndroidSession *s = burin_android_session_create(&cfg, &cb);
    BURIN_CHECK(s);
    ctx.session = s;
    BURIN_CHECK(burin_android_session_set_gpu_mode(s, 0) < 0 && s->gpu_instanced && !s->rgba);
    ctx.physical = 1;
    BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1) == 0);
    BURIN_CHECK(burin_android_session_set_gpu_mode(s, 0) == 0);
    uint8_t *admitted = s->rgba;
    BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 0) < 0);
    BURIN_CHECK(s->physical_callback_framebuffer && s->rgba == admitted);
    BURIN_CHECK(burin_android_session_step_frame(s, 1) == 0 && ctx.calls == 1);
    uint32_t bytes = 0;
    const uint8_t *out = burin_android_session_framebuffer_rgba(s, &bytes);
    BURIN_CHECK(bytes == 2048U * 2049U * 4U && out[0] == 200 && out[bytes - 1] == 123);

    /* A replaced logical writer cannot fit until it ticks, yet inset-only safe-area replay
     * keeps the physical framebuffer and must still apply, in preflight and dispatch. */
    BurinMobileCallbacks inset_cb = {.on_frame = android_admission_frame};
    burin_android_session_set_callbacks(s, &inset_cb, &ctx);
    BURIN_CHECK(!s->physical_callback_framebuffer && s->rgba == admitted);
    uint8_t insets_wire[2 * 128];
    BurinSafeAreaInsets insets = {.top = 3};
    BURIN_CHECK(burin_mobile_trace_encode_safe_area(1, &insets, 0, 0.5f, insets_wire) == 0);
    BURIN_CHECK(burin_android_session_replay_command_log(s, insets_wire, 128, NULL, NULL, NULL) == 0);
    BURIN_CHECK(s->rt.safe_area.top == 3 && s->rt.scale_factor == 0.5f && s->rgba == admitted);
    BURIN_CHECK(ctx.calls == 1);
    /* A tick (or density change) still needs the writer's budget and fails atomically. */
    insets.top = 5;
    BURIN_CHECK(burin_mobile_trace_encode_safe_area(1, &insets, 0, 0.5f, insets_wire) == 0);
    BURIN_CHECK(burin_mobile_trace_encode_tick(2, 1, insets_wire + 128) == 0);
    uint64_t inset_hash = burin_mobile_state_hash(s->mobile);
    BURIN_CHECK(burin_android_session_replay_command_log(s, insets_wire, sizeof insets_wire, NULL, NULL, NULL) == -2);
    BURIN_CHECK(burin_mobile_state_hash(s->mobile) == inset_hash && s->rt.safe_area.top == 3 && ctx.calls == 1);
    BURIN_CHECK(burin_mobile_trace_encode_safe_area(1, &insets, 0, 0.625f, insets_wire) == 0);
    BURIN_CHECK(burin_android_framebuffer_size(4096, 4097, 0.625f, NULL, NULL) != 0);
    BURIN_CHECK(burin_android_session_replay_command_log(s, insets_wire, 128, NULL, NULL, NULL) == -2);
    BURIN_CHECK(burin_mobile_state_hash(s->mobile) == inset_hash && s->rt.scale_factor == 0.5f);
    BURIN_CHECK(s->rt.safe_area.top == 3 && s->rgba == admitted);
    /* A keyboard callback ends preflight, so dispatch applies the same inset-only rule. */
    inset_cb.on_keyboard_inset = android_admission_keyboard;
    burin_android_session_set_callbacks(s, &inset_cb, &ctx);
    BURIN_CHECK(burin_mobile_trace_encode_keyboard(1, 10, 1, insets_wire) == 0);
    BURIN_CHECK(burin_mobile_trace_encode_safe_area(2, &insets, 0, 0.5f, insets_wire + 128) == 0);
    BURIN_CHECK(burin_android_session_replay_command_log(s, insets_wire, sizeof insets_wire, NULL, NULL, NULL) == 0);
    BURIN_CHECK(ctx.keyboard_calls == 1 && s->rt.safe_area.top == 5 && s->rgba == admitted && ctx.calls == 1);
    /* Density changes are still rejected at dispatch. */
    BURIN_CHECK(burin_mobile_trace_encode_safe_area(2, &insets, 0, 0.625f, insets_wire + 128) == 0);
    BURIN_CHECK(burin_android_session_replay_command_log(s, insets_wire, sizeof insets_wire, NULL, NULL, NULL) == -2);
    BURIN_CHECK(s->rt.scale_factor == 0.5f && s->rgba == admitted && ctx.calls == 1);
    burin_android_session_set_callbacks(s, &cb, &ctx);

    BURIN_CHECK(burin_android_session_set_gpu_mode(s, 1) == 0);
    BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 0) == 0);
    BURIN_CHECK(burin_android_session_resize(s, 40, 20, 0.5f, 0) == 0);
    BURIN_CHECK(burin_android_session_set_gpu_mode(s, 0) == 0);
    ctx.physical = 0;
    admitted = s->rgba;
    BURIN_CHECK(burin_android_session_resize(s, 4096, 4097, 0.5f, 0) < 0);
    BURIN_CHECK(s->rt.width == 40 && s->rt.height == 20 && s->rgba == admitted);
    uint8_t wire[128];
    BURIN_CHECK(burin_mobile_trace_encode_resize(1, 4096, 4097, 0.5f, 0, wire) == 0);
    uint64_t prior = burin_mobile_state_hash(s->mobile);
    BURIN_CHECK(burin_android_session_replay_command_log(s, wire, sizeof wire, NULL, NULL, NULL) == -2);
    BURIN_CHECK(burin_mobile_state_hash(s->mobile) == prior && s->rt.width == 40);
    BURIN_CHECK(burin_android_session_step_frame(s, 1) == 0 && ctx.calls == 2);
    burin_android_session_destroy(s);

    // Kernel and explicitly physical callbacks can use the physical-only size.
    cfg.render_mode = BURIN_MOBILE_RENDER_CPU_FB;
    s = burin_android_session_create(&cfg, NULL);
    BURIN_CHECK(s && s->rgba_cap == 2048U * 2049U * 4U);
    ctx.session = s;
    int old_user = 0, new_user = 0;
    BurinMobileCallbacks replacement = {.on_touch = android_context_touch};
    burin_android_session_set_callbacks(s, &replacement, &old_user);
    /* Enabling/disabling physical opt-in without on_frame remains harmless,
     * and installing a new writer resets the flag back to logical layout. */
    BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1) == 0);
    BURIN_CHECK(s->physical_callback_framebuffer);
    BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 0) == 0);
    BURIN_CHECK(!s->physical_callback_framebuffer);
    BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1) == 0);
    BURIN_CHECK(s->physical_callback_framebuffer);
    replacement.on_frame = android_admission_frame;
    burin_android_session_set_callbacks(s, &replacement, &new_user);
    BURIN_CHECK(!s->physical_callback_framebuffer);
    BURIN_CHECK(burin_android_session_on_touch(s, 1, BURIN_TOUCH_PHASE_BEGAN, 1, 2, 3, 1, 1) == 0);
    BURIN_CHECK(old_user == 0 && new_user == 1);
    BURIN_CHECK(burin_android_session_step_frame(s, 1) == -2);
    BURIN_CHECK(s->cb.on_frame == android_admission_frame && s->cfg.user_data == &new_user);
    BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1) == 0);
    burin_android_session_set_callbacks(s, &cb, &ctx);
    BURIN_CHECK(s->cb.on_frame == android_admission_frame && !s->physical_callback_framebuffer);
    BURIN_CHECK(burin_android_session_step_frame(s, 1) == -2 && ctx.calls == 2);
    BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1) == 0);
    ctx.physical = 1;
    BURIN_CHECK(burin_android_session_step_frame(s, 1) == 0 && ctx.calls == 3);
    burin_android_session_destroy(s);

    // The exact legacy logical budget remains admissible.
    cfg.height = 4096;
    s = burin_android_session_create(&cfg, &cb);
    BURIN_CHECK(s && s->rgba_cap == 64U * 1024U * 1024U);
    burin_android_session_detach_surface(s);
    BURIN_CHECK(!s->surface_attached);
    BURIN_CHECK(burin_android_session_attach_surface(s, 4096U, 4097U, 1.0f) < 0);
    BURIN_CHECK(!s->surface_attached);
    BURIN_CHECK(burin_android_session_attach_surface(s, cfg.width, cfg.height, cfg.scale_factor) == 0);
    BURIN_CHECK(s->surface_attached);
    ctx.session = s;
    ctx.physical = 0;
    BURIN_CHECK(burin_android_session_step_frame(s, 1) == 0 && ctx.calls == 4);
    burin_android_session_destroy(s);
    return 0;
}

static int rgba_all_background(const uint8_t *rgba, uint32_t pixel_count) {
    if (!rgba) return 0;
    for (uint32_t i = 0U; i < pixel_count; ++i) {
        if (rgba[i * 4U + 0U] != 17U || rgba[i * 4U + 1U] != 19U ||
            rgba[i * 4U + 2U] != 23U || rgba[i * 4U + 3U] != 255U) {
            return 0;
        }
    }
    return 1;
}

typedef enum {
    ANDROID_CB_ACTION_NONE = 0,
    ANDROID_CB_ACTION_SWITCH_TO_CPU,
    ANDROID_CB_ACTION_CYCLE_GPU_CPU,
    ANDROID_CB_ACTION_RESIZE,
    ANDROID_CB_ACTION_NESTED_RESIZE,
    ANDROID_CB_ACTION_REPLAY,
    ANDROID_CB_ACTION_SWITCH_TO_GPU,
    ANDROID_CB_ACTION_OPT_OUT
} AndroidCbAction;

typedef struct {
    BurinAndroidSession *session;
    AndroidCbAction      action;
    int                  physical;
    int                  expect_null_fb;
    int                  verify_bg;
    int                  paint_pattern;
    int                  emit_instance;
    int                  write_after_action;
    const uint8_t       *replay_wire;
    size_t               replay_len;
    uint32_t             resize_w;
    uint32_t             resize_h;
    float                resize_scale;
    uint8_t              resize_orient;
    int                  action_rc;
    unsigned             calls;
    uint32_t             last_w;
    uint32_t             last_h;
    int                  bad_fb;
    BurinInstance        inst;
} AndroidCallbackEdgeCtx;

static void paint_edge_pattern(uint8_t *pixels, uint32_t w, uint32_t h) {
    for (uint32_t y = 0U; y < h; ++y) {
        for (uint32_t x = 0U; x < w; ++x) {
            size_t off = ((size_t)y * w + x) * 4U;
            pixels[off + 0U] = (uint8_t)(40U + y * 30U + x * 5U);
            pixels[off + 1U] = (uint8_t)(100U + y * 20U);
            pixels[off + 2U] = (uint8_t)(160U + x * 10U);
            pixels[off + 3U] = 255U;
        }
    }
}

static void android_callback_edge_frame(
    void                 *ud,
    uint32_t              sid,
    uint32_t              w,
    uint32_t              h,
    float                 scale,
    uint64_t              dt,
    uint8_t              *pixels,
    const BurinInstance **instances,
    uint32_t             *count
) {
    (void)sid; (void)scale;
    AndroidCallbackEdgeCtx *ctx = (AndroidCallbackEdgeCtx *)ud;
    ctx->calls++;
    ctx->last_w = w;
    ctx->last_h = h;
    uint32_t bw = 0U, bh = 0U;
    if (ctx->expect_null_fb) {
        if (pixels != NULL) ctx->bad_fb = 1;
    } else {
        bw = w;
        bh = h;
        if (ctx->physical && burin_android_session_framebuffer_dimensions(ctx->session, &bw, &bh) != 0) {
            ctx->bad_fb = 1;
            bw = bh = 0U;
        }
        if (!pixels || !bw || !bh) {
            ctx->bad_fb = 1;
            bw = bh = 0U;
        } else {
            if (ctx->verify_bg && !rgba_all_background(pixels, bw * bh)) {
                ctx->bad_fb = 1;
            }
            if (ctx->paint_pattern) paint_edge_pattern(pixels, bw, bh);
        }
    }

    if (ctx->action == ANDROID_CB_ACTION_SWITCH_TO_CPU) {
        ctx->action_rc = burin_android_session_set_gpu_mode(ctx->session, 0U);
    } else if (ctx->action == ANDROID_CB_ACTION_CYCLE_GPU_CPU) {
        int r1 = burin_android_session_set_gpu_mode(ctx->session, 1U);
        int r2 = burin_android_session_set_gpu_mode(ctx->session, 0U);
        ctx->action_rc = (r1 == 0 && r2 == 0) ? 0 : -1;
    } else if (ctx->action == ANDROID_CB_ACTION_RESIZE) {
        ctx->action_rc = burin_android_session_resize(
            ctx->session, ctx->resize_w, ctx->resize_h, ctx->resize_scale, ctx->resize_orient);
    } else if (ctx->action == ANDROID_CB_ACTION_NESTED_RESIZE) {
        /* The inner frame borrows the same buffer, then grows it by resizing. */
        ctx->action = ANDROID_CB_ACTION_RESIZE;
        int rc = burin_android_session_step_frame(ctx->session, dt);
        ctx->action = ANDROID_CB_ACTION_NESTED_RESIZE;
        if (rc < 0) ctx->action_rc = rc;
    } else if (ctx->action == ANDROID_CB_ACTION_REPLAY) {
        ctx->action_rc = burin_android_session_replay_command_log(
            ctx->session, ctx->replay_wire, ctx->replay_len, NULL, NULL, NULL);
    } else if (ctx->action == ANDROID_CB_ACTION_SWITCH_TO_GPU) {
        ctx->action_rc = burin_android_session_set_gpu_mode(ctx->session, 1U);
    } else if (ctx->action == ANDROID_CB_ACTION_OPT_OUT) {
        ctx->action_rc = burin_android_session_set_physical_callback_framebuffer(ctx->session, 0U);
    }
    /* The original pointer must stay writable until the callback returns. */
    if (ctx->write_after_action && bw && bh) paint_edge_pattern(pixels, bw, bh);

    if (ctx->emit_instance) {
        *instances = &ctx->inst;
        *count = 1U;
    } else {
        *instances = NULL;
        *count = 0U;
    }
}

static int check_callback_framebuffer_regressions(void) {
    BurinMobileCallbacks edge_cb = {.on_frame = android_callback_edge_frame};

    /* 1. Replacing callbacks clears physical opt-in so a new legacy raw writer
     *    always receives logical layout and sufficient backing storage (<1x, >1x, GPU). */
    {
        BurinMobileConfig cfg = {.width = 4U, .height = 3U, .scale_factor = 0.5f};
        BurinAndroidSession *s = burin_android_session_create(&cfg, NULL);
        BURIN_CHECK(s && s->rgba_cap == 16U);
        BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1U) == 0);
        BURIN_CHECK(s->physical_callback_framebuffer && s->rgba_cap == 16U);

        AndroidCallbackEdgeCtx phys_ctx = {
            .session = s, .physical = 1, .verify_bg = 1, .paint_pattern = 1
        };
        burin_android_session_set_callbacks(s, &edge_cb, &phys_ctx);
        BURIN_CHECK(!s->physical_callback_framebuffer);
        BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1U) == 0);
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !phys_ctx.bad_fb && s->rgba_cap == 16U);
        uint32_t bytes = 0U;
        const uint8_t *out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 16U);
        for (uint32_t y = 0U; y < 2U; ++y) {
            for (uint32_t x = 0U; x < 2U; ++x) {
                size_t off = ((size_t)y * 2U + x) * 4U;
                BURIN_CHECK(out[off + 0U] == (uint8_t)(40U + y * 30U + x * 5U));
                BURIN_CHECK(out[off + 1U] == (uint8_t)(100U + y * 20U));
                BURIN_CHECK(out[off + 2U] == (uint8_t)(160U + x * 10U));
                BURIN_CHECK(out[off + 3U] == 255U);
            }
        }

        AndroidCallbackEdgeCtx legacy_ctx = {
            .session = s, .physical = 0, .verify_bg = 1, .paint_pattern = 1
        };
        burin_android_session_set_callbacks(s, &edge_cb, &legacy_ctx);
        BURIN_CHECK(!s->physical_callback_framebuffer);
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !legacy_ctx.bad_fb && s->rgba_cap == 48U);
        out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 16U);
        for (uint32_t y = 0U; y < 2U; ++y) {
            for (uint32_t x = 0U; x < 2U; ++x) {
                uint32_t sx = x * 4U / 2U, sy = y * 3U / 2U;
                size_t off = ((size_t)y * 2U + x) * 4U;
                BURIN_CHECK(out[off + 0U] == (uint8_t)(40U + sy * 30U + sx * 5U));
                BURIN_CHECK(out[off + 1U] == (uint8_t)(100U + sy * 20U));
                BURIN_CHECK(out[off + 2U] == (uint8_t)(160U + sx * 10U));
                BURIN_CHECK(out[off + 3U] == 255U);
            }
        }

        /* Above 1x: replacement writer receives logical 4x3 stride, expanded to 8x6. */
        BURIN_CHECK(burin_android_session_resize(s, 4U, 3U, 2.0f, 1U) == 0);
        burin_android_session_set_callbacks(s, &edge_cb, &phys_ctx);
        BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1U) == 0);
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !phys_ctx.bad_fb);
        burin_android_session_set_callbacks(s, &edge_cb, &legacy_ctx);
        BURIN_CHECK(!s->physical_callback_framebuffer);
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !legacy_ctx.bad_fb);
        out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 8U * 6U * 4U);
        for (uint32_t y = 0U; y < 6U; ++y) {
            for (uint32_t x = 0U; x < 8U; ++x) {
                uint32_t sx = x * 4U / 8U, sy = y * 3U / 6U;
                size_t off = ((size_t)y * 8U + x) * 4U;
                BURIN_CHECK(out[off + 0U] == (uint8_t)(40U + sy * 30U + sx * 5U));
                BURIN_CHECK(out[off + 1U] == (uint8_t)(100U + sy * 20U));
                BURIN_CHECK(out[off + 2U] == (uint8_t)(160U + sx * 10U));
                BURIN_CHECK(out[off + 3U] == 255U);
            }
        }

        /* Clearing callbacks also clears physical opt-in; a kernel-only session can still
         * enable the flag harmlessly, and installing a new writer resets it to logical layout. */
        BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1U) == 0);
        burin_android_session_set_callbacks(s, NULL, NULL);
        BURIN_CHECK(!s->physical_callback_framebuffer);
        BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1U) == 0);
        BURIN_CHECK(s->physical_callback_framebuffer);
        burin_android_session_set_callbacks(s, &edge_cb, &legacy_ctx);
        BURIN_CHECK(!s->physical_callback_framebuffer);
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !legacy_ctx.bad_fb);
        burin_android_session_destroy(s);

        /* In GPU mode, replacing callbacks clears physical opt-in before switching to CPU. */
        BurinMobileConfig gpu_cfg = {
            .width = 4096U, .height = 4097U, .scale_factor = 0.5f,
            .render_mode = BURIN_MOBILE_RENDER_GPU_INSTANCED, .user_data = &phys_ctx
        };
        s = burin_android_session_create(&gpu_cfg, &edge_cb);
        BURIN_CHECK(s);
        BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1U) == 0);
        burin_android_session_set_callbacks(s, &edge_cb, &legacy_ctx);
        BURIN_CHECK(!s->physical_callback_framebuffer);
        BURIN_CHECK(burin_android_session_set_gpu_mode(s, 0U) < 0 && s->gpu_instanced && !s->rgba);
        burin_android_session_destroy(s);
    }

    /* 2. Physical callback entering in GPU mode and switching to CPU with no instances
     *    gets an opaque cleared framebuffer, while direct physical CPU writes are preserved. */
    {
        AndroidCallbackEdgeCtx ctx = {0};
        BurinMobileConfig cfg = {
            .width = 4U, .height = 3U, .scale_factor = 2.0f,
            .render_mode = BURIN_MOBILE_RENDER_GPU_INSTANCED, .user_data = &ctx
        };
        BurinAndroidSession *s = burin_android_session_create(&cfg, &edge_cb);
        BURIN_CHECK(s);
        ctx.session = s;
        BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1U) == 0);

        ctx.expect_null_fb = 1;
        ctx.action = ANDROID_CB_ACTION_SWITCH_TO_CPU;
        ctx.action_rc = -99;
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0);
        BURIN_CHECK(!ctx.bad_fb && ctx.action_rc == 0 && !burin_android_session_is_gpu_mode(s));
        uint32_t bytes = 0U, aw = 0U, ah = 0U;
        const uint8_t *out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 8U * 6U * 4U && rgba_all_background(out, 48U));
        uint32_t argb[48];
        BURIN_CHECK(burin_android_session_copy_argb8888(s, argb, 48U, &aw, &ah) == 48);
        BURIN_CHECK(aw == 8U && ah == 6U);
        for (uint32_t i = 0U; i < 48U; ++i) {
            BURIN_CHECK(argb[i] == 0xff111317U);
        }

        /* Next frame enters in CPU physical mode and writes physical pixels directly. */
        ctx.expect_null_fb = 0;
        ctx.physical = 1;
        ctx.verify_bg = 1;
        ctx.paint_pattern = 1;
        ctx.action = ANDROID_CB_ACTION_NONE;
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !ctx.bad_fb);
        out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 8U * 6U * 4U);
        for (uint32_t y = 0U; y < 6U; ++y) {
            for (uint32_t x = 0U; x < 8U; ++x) {
                size_t off = ((size_t)y * 8U + x) * 4U;
                BURIN_CHECK(out[off + 0U] == (uint8_t)(40U + y * 30U + x * 5U));
                BURIN_CHECK(out[off + 1U] == (uint8_t)(100U + y * 20U));
                BURIN_CHECK(out[off + 2U] == (uint8_t)(160U + x * 10U));
                BURIN_CHECK(out[off + 3U] == 255U);
            }
        }

        /* Cycling CPU -> GPU -> CPU inside physical on_frame replaces the buffer; clear to background. */
        ctx.action = ANDROID_CB_ACTION_CYCLE_GPU_CPU;
        ctx.action_rc = -99;
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !ctx.bad_fb && ctx.action_rc == 0);
        out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 8U * 6U * 4U && rgba_all_background(out, 48U));
        burin_android_session_destroy(s);
    }

    /* 3. Resizing inside raw CPU on_frame must not read or in-place resample obsolete geometry,
     *    even when the backing buffer is reused without reallocation (e.g. 4x3 -> 2x4). */
    {
        AndroidCallbackEdgeCtx ctx = {0};
        BurinMobileConfig cfg = {.width = 4U, .height = 3U, .scale_factor = 1.0f, .user_data = &ctx};
        BurinAndroidSession *s = burin_android_session_create(&cfg, &edge_cb);
        BURIN_CHECK(s && s->rgba_cap == 48U);
        ctx.session = s;
        ctx.verify_bg = 1;
        ctx.paint_pattern = 1;
        ctx.write_after_action = 1;
        ctx.action = ANDROID_CB_ACTION_RESIZE;
        ctx.resize_w = 2U;
        ctx.resize_h = 4U;
        ctx.resize_scale = 1.0f;
        ctx.resize_orient = 0U;
        ctx.action_rc = -99;

        uint8_t *before_ptr = s->rgba;
        uint64_t before_gen = s->rgba_generation;
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0);
        BURIN_CHECK(!ctx.bad_fb && ctx.action_rc == 0);
        BURIN_CHECK(s->rgba == before_ptr && s->rgba_generation == before_gen);
        uint32_t pw = 0U, ph = 0U, bytes = 0U;
        BURIN_CHECK(burin_android_session_framebuffer_dimensions(s, &pw, &ph) == 0 && pw == 2U && ph == 4U);
        const uint8_t *out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 2U * 4U * 4U && rgba_all_background(out, 8U));

        /* Normal subsequent frame at the resized 2x4 geometry paints cleanly. */
        ctx.action = ANDROID_CB_ACTION_NONE;
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !ctx.bad_fb);
        BURIN_CHECK(ctx.last_w == 2U && ctx.last_h == 4U);
        out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 8U * 4U);
        for (uint32_t y = 0U; y < 4U; ++y) {
            for (uint32_t x = 0U; x < 2U; ++x) {
                size_t off = ((size_t)y * 2U + x) * 4U;
                BURIN_CHECK(out[off + 0U] == (uint8_t)(40U + y * 30U + x * 5U));
                BURIN_CHECK(out[off + 1U] == (uint8_t)(100U + y * 20U));
                BURIN_CHECK(out[off + 2U] == (uint8_t)(160U + x * 10U));
                BURIN_CHECK(out[off + 3U] == 255U);
            }
        }

        /* Scale-only 2x -> 1x inside logical on_frame keeps the buffer and logical geometry,
         * so the written logical pixels stay valid at the current physical size. */
        BURIN_CHECK(burin_android_session_resize(s, 4U, 3U, 2.0f, 1U) == 0);
        before_ptr = s->rgba;
        before_gen = s->rgba_generation;
        ctx.action = ANDROID_CB_ACTION_RESIZE;
        ctx.resize_w = 4U;
        ctx.resize_h = 3U;
        ctx.resize_scale = 1.0f;
        ctx.action_rc = -99;
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !ctx.bad_fb && ctx.action_rc == 0);
        BURIN_CHECK(s->rgba == before_ptr && s->rgba_generation == before_gen);
        out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 4U * 3U * 4U);
        for (uint32_t y = 0U; y < 3U; ++y) {
            for (uint32_t x = 0U; x < 4U; ++x) {
                size_t off = ((size_t)y * 4U + x) * 4U;
                BURIN_CHECK(out[off + 0U] == (uint8_t)(40U + y * 30U + x * 5U));
                BURIN_CHECK(out[off + 1U] == (uint8_t)(100U + y * 20U));
                BURIN_CHECK(out[off + 2U] == (uint8_t)(160U + x * 10U));
                BURIN_CHECK(out[off + 3U] == 255U);
            }
        }

        /* 1x -> 2x reusing the now-large-enough buffer resamples logical pixels to 8x6. */
        ctx.resize_scale = 2.0f;
        ctx.action_rc = -99;
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !ctx.bad_fb && ctx.action_rc == 0);
        BURIN_CHECK(s->rgba == before_ptr && s->rgba_generation == before_gen);
        out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 8U * 6U * 4U);
        for (uint32_t y = 0U; y < 6U; ++y) {
            for (uint32_t x = 0U; x < 8U; ++x) {
                uint32_t sx = x * 4U / 8U, sy = y * 3U / 6U;
                size_t off = ((size_t)y * 8U + x) * 4U;
                BURIN_CHECK(out[off + 0U] == (uint8_t)(40U + sy * 30U + sx * 5U));
                BURIN_CHECK(out[off + 1U] == (uint8_t)(100U + sy * 20U));
                BURIN_CHECK(out[off + 2U] == (uint8_t)(160U + sx * 10U));
                BURIN_CHECK(out[off + 3U] == 255U);
            }
        }

        /* Growing resize inside on_frame (reallocating buffer) must not read dangling callback pointer. */
        before_gen = s->rgba_generation;
        ctx.resize_w = 16U;
        ctx.resize_h = 16U;
        ctx.resize_scale = 2.0f;
        ctx.action_rc = -99;
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !ctx.bad_fb && ctx.action_rc == 0);
        BURIN_CHECK(s->rgba_generation != before_gen);
        out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 32U * 32U * 4U && rgba_all_background(out, 32U * 32U));

        /* Physical on_frame resizing 4x3 -> 2x4 while reusing buffer also clears obsolete geometry. */
        BURIN_CHECK(burin_android_session_resize(s, 4U, 3U, 1.0f, 1U) == 0);
        BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 1U) == 0);
        before_ptr = s->rgba;
        before_gen = s->rgba_generation;
        ctx.physical = 1;
        ctx.resize_w = 2U;
        ctx.resize_h = 4U;
        ctx.resize_scale = 1.0f;
        ctx.action_rc = -99;
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !ctx.bad_fb && ctx.action_rc == 0);
        BURIN_CHECK(s->rgba == before_ptr && s->rgba_generation == before_gen);
        out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 2U * 4U * 4U && rgba_all_background(out, 8U));

        /* A physical writer's row stride is obsolete after a density-only change in the same buffer. */
        before_ptr = s->rgba;
        before_gen = s->rgba_generation;
        ctx.resize_scale = 0.5f;
        ctx.action_rc = -99;
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !ctx.bad_fb && ctx.action_rc == 0);
        BURIN_CHECK(s->rgba == before_ptr && s->rgba_generation == before_gen);
        out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 1U * 2U * 4U && rgba_all_background(out, 2U));

        /* Resizing 4x3 -> 2x4 inside on_frame while returning instances rasterizes at new 2x4 geometry. */
        ctx.resize_scale = 1.0f;
        BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, 0U) == 0);
        BURIN_CHECK(burin_android_session_resize(s, 4U, 3U, 1.0f, 1U) == 0);
        ctx.physical = 0;
        ctx.emit_instance = 1;
        memset(&ctx.inst, 0, sizeof(ctx.inst));
        ctx.inst.rect[2] = 2.0f;
        ctx.inst.rect[3] = 4.0f;
        ctx.inst.fill_rgba[0] = 1.0f;
        ctx.inst.fill_rgba[3] = 1.0f;
        ctx.action_rc = -99;
        BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 1 && !ctx.bad_fb && ctx.action_rc == 0);
        out = burin_android_session_framebuffer_rgba(s, &bytes);
        BURIN_CHECK(out && bytes == 2U * 4U * 4U && !rgba_all_background(out, 8U));
        uint8_t expected_inst[2U * 4U * 4U];
        BURIN_CHECK(burin_rasterize_instances_rgba(&ctx.inst, 1U, s->atlas, expected_inst, 2U, 4U, 1.0f,
                                                   0.067f, 0.075f, 0.090f, 1.0f) != 0);
        BURIN_CHECK(memcmp(out, expected_inst, bytes) == 0);

        burin_android_session_destroy(s);
    }

    /* 4. The buffer lent to on_frame stays writable until the callback returns, even when
     *    the callback grows (density-only 40x20 1x -> 2x, nested, replay, opt-out) or releases
     *    it (GPU switch). The generation check then drops the obsolete pixels. */
    {
        uint8_t replay_wire[128];
        BurinSafeAreaInsets insets = {0};
        BURIN_CHECK(burin_mobile_trace_encode_safe_area(1, &insets, 1, 2.0f, replay_wire) == 0);
        const AndroidCbAction actions[] = {
            ANDROID_CB_ACTION_RESIZE, ANDROID_CB_ACTION_NESTED_RESIZE, ANDROID_CB_ACTION_REPLAY,
            ANDROID_CB_ACTION_SWITCH_TO_GPU, ANDROID_CB_ACTION_OPT_OUT
        };
        for (size_t i = 0; i < sizeof actions / sizeof *actions; ++i) {
            const int opt_out = actions[i] == ANDROID_CB_ACTION_OPT_OUT;
            const int to_gpu = actions[i] == ANDROID_CB_ACTION_SWITCH_TO_GPU;
            AndroidCallbackEdgeCtx ctx = {
                .action = actions[i], .physical = opt_out, .paint_pattern = 1, .write_after_action = 1,
                .resize_w = 40U, .resize_h = 20U, .resize_scale = 2.0f, .resize_orient = 1U,
                .replay_wire = replay_wire, .replay_len = sizeof replay_wire, .action_rc = -99
            };
            BurinMobileConfig cfg = {
                .width = 40U, .height = 20U, .scale_factor = opt_out ? 0.5f : 1.0f, .user_data = &ctx
            };
            BurinAndroidSession *s = burin_android_session_create(&cfg, NULL);
            BURIN_CHECK(s);
            ctx.session = s;
            burin_android_session_set_callbacks(s, &edge_cb, &ctx);
            BURIN_CHECK(burin_android_session_set_physical_callback_framebuffer(s, (uint8_t)opt_out) == 0);
            BURIN_CHECK(s->rgba_cap == (opt_out ? 20U * 10U * 4U : 40U * 20U * 4U));
            uint64_t before_gen = s->rgba_generation;
            BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0);
            BURIN_CHECK(!ctx.bad_fb && ctx.action_rc == 0 && !s->rgba_loans);
            BURIN_CHECK(ctx.calls == (actions[i] == ANDROID_CB_ACTION_NESTED_RESIZE ? 2U : 1U));
            BURIN_CHECK(s->rgba_generation != before_gen);
            uint32_t bytes = 0U;
            const uint8_t *out = burin_android_session_framebuffer_rgba(s, &bytes);
            if (to_gpu) {
                BURIN_CHECK(s->gpu_instanced && !s->rgba && !out);
                BURIN_CHECK(burin_android_session_set_gpu_mode(s, 0U) == 0);
            } else if (opt_out) {
                BURIN_CHECK(!s->physical_callback_framebuffer);
                BURIN_CHECK(out && bytes == 20U * 10U * 4U && rgba_all_background(out, 200U));
            } else {
                BURIN_CHECK(s->rt.scale_factor == 2.0f);
                BURIN_CHECK(out && bytes == 80U * 40U * 4U && rgba_all_background(out, 3200U));
            }

            /* The next ordinary frame paints logical pixels into the replacement buffer. */
            ctx.action = ANDROID_CB_ACTION_NONE;
            ctx.physical = 0;
            ctx.write_after_action = 0;
            BURIN_CHECK(burin_android_session_step_frame(s, 1U) == 0 && !ctx.bad_fb);
            out = burin_android_session_framebuffer_rgba(s, &bytes);
            BURIN_CHECK(out && out[0] == 40U && out[1] == 100U && out[2] == 160U && out[3] == 255U);
            burin_android_session_destroy(s);
        }
    }

    return 0;
}

static int check_sparse_redraw(void) {
    AndroidGpuCtx ctx = {0};
    ctx.insts[0].rect[2] = ctx.insts[0].rect[3] = 16;
    ctx.insts[0].fill_rgba[3] = 1;
    BurinMobileCallbacks cb = {.on_frame = android_gpu_on_frame};
    BurinMobileConfig cfg = {.width = 96, .height = 64, .scale_factor = 1, .user_data = &ctx};
    BurinAndroidSession *cpu = burin_android_session_create(&cfg, NULL);
    cfg.render_mode = BURIN_MOBILE_RENDER_GPU_INSTANCED;
    BurinAndroidSession *gpu = burin_android_session_create(&cfg, &cb);
    BURIN_CHECK(cpu && gpu);
    BurinInstance snapshot[2];
    unsigned copies = 0;
    for (int i = 0; i <= 120; ++i) {
        BURIN_CHECK(burin_android_session_step_frame(cpu, 16666667) >= 0);
        BURIN_CHECK(burin_android_session_step_frame(gpu, 16666667) == 2);
        BURIN_CHECK(burin_android_take_damage(cpu, 0) == (i == 0));
        if (burin_android_take_damage(gpu, 0)) {
            BURIN_CHECK(burin_android_filter_gpu_instances(gpu->last_instances, 2, snapshot, 2, NULL) == 2);
            copies++;
        }
        if (!i) {
            BURIN_CHECK(copies == 1 && raster_calls == 1);
            copies = raster_calls = 0;
        }
    }
    fprintf(stderr, "idle 120: raster=%u gpu copies=%u callbacks=%d\n", raster_calls, copies, ctx.calls - 1);
    BURIN_CHECK(!copies && !raster_calls && ctx.calls == 121);
    /* An explicit request re-presents unchanged pixels exactly once. */
    BURIN_CHECK(burin_android_take_damage(cpu, 1));
    BURIN_CHECK(!burin_android_take_damage(cpu, 0));
    /* Feed the kernel directly, outside the view's event handlers. */
    BurinFrame node = {0};
    node.header.magic = BURIN_ETCH_MAGIC;
    node.header.version = BURIN_ETCH_VERSION;
    node.header.opcode = BURIN_OP_UPSERT_NODE;
    node.header.seq = 2;
    node.payload[0] = 1;
    float size = 32, alpha = 1;
    memcpy(node.payload + 8, &size, 4);
    memcpy(node.payload + 12, &size, 4);
    memcpy(node.payload + 60, &alpha, 4);
    node.header.checksum = burin_android_crc32c_frame((const uint8_t *)&node);
    BURIN_CHECK(burin_kernel_ingest(cpu->kernel, (const uint8_t *)&node) == 0);
    BURIN_CHECK(burin_android_session_step_frame(cpu, 16666667) == 1);
    BURIN_CHECK(burin_android_take_damage(cpu, 0));
    BurinFrame spring = {0};
    spring.header = node.header;
    spring.header.opcode = BURIN_OP_SET_SPRING_TARGET;
    spring.header.seq++;
    spring.payload[0] = 1;
    spring.payload[4] = BURIN_SPRING_FILL_R;
    float duration = 0.3f;
    memcpy(spring.payload + 8, &alpha, 4);
    memcpy(spring.payload + 12, &duration, 4);
    spring.header.checksum = burin_android_crc32c_frame((const uint8_t *)&spring);
    BURIN_CHECK(burin_kernel_ingest(cpu->kernel, (const uint8_t *)&spring) == 0);
    uint8_t oracle[96 * 64 * 4], displayed[sizeof(oracle)];
    memcpy(displayed, cpu->rgba, sizeof(displayed));
    raster_calls = 0;
    for (int i = 0; i < 120; ++i) {
        BURIN_CHECK(burin_android_session_step_frame(cpu, 16666667) == 1);
        int changed = burin_android_take_damage(cpu, 0);
        if (changed) memcpy(displayed, cpu->rgba, sizeof(displayed));
        if (i == 119) BURIN_CHECK(!changed);
        burin_kernel_rasterize_rgba(cpu->kernel, oracle, 96, 64);
        BURIN_CHECK(memcmp(displayed, oracle, sizeof(oracle)) == 0);
    }
    BURIN_CHECK(raster_calls > 1 && raster_calls < 120);
    BURIN_CHECK(cpu->last_instances[0].fill_rgba[0] == 1);
    fprintf(stderr, "spring 120: raster=%u\n", raster_calls);
    BURIN_CHECK(burin_android_session_on_touch(gpu, 1, BURIN_TOUCH_PHASE_BEGAN, 1, 2, 3, 1, 1) == 0);
    BURIN_CHECK(burin_android_session_on_touch(gpu, 1, BURIN_TOUCH_PHASE_ENDED, 1, 2, 3, 0, 1) == 0);
    BURIN_CHECK(burin_android_session_on_ime_preedit(gpu, (const uint8_t *)"a", 1, 1) == 0);
    BURIN_CHECK(burin_android_session_on_ime_commit(gpu, (const uint8_t *)"a", 1) == 0);
    burin_android_session_on_ime_delete(gpu, 1, 0, 0);
    burin_android_session_on_lifecycle(gpu, BURIN_MOBILE_LIFECYCLE_BACKGROUND);
    BURIN_CHECK(burin_android_session_step_frame(gpu, 16666667) == 0 && ctx.calls == 121);
    burin_android_session_on_lifecycle(gpu, BURIN_MOBILE_LIFECYCLE_FOREGROUND);
    BURIN_CHECK(burin_android_session_step_frame(gpu, 16666667) == 2);
    BURIN_CHECK(burin_android_take_damage(gpu, 0));
    BURIN_CHECK(burin_android_session_resize(gpu, 100, 70, 1, 0) == 0);
    BURIN_CHECK(burin_android_session_step_frame(gpu, 16666667) == 2);
    BURIN_CHECK(burin_android_take_damage(gpu, 0));
    ctx.insts[0].fill_rgba[1] = 1;
    BURIN_CHECK(burin_android_session_step_frame(gpu, 16666667) == 2);
    /* Model BUSY admission followed by READY on an unchanged tick. */
    int pending = burin_android_take_damage(gpu, 0);
    BURIN_CHECK(pending);
    BURIN_CHECK(burin_android_session_step_frame(gpu, 16666667) == 2);
    BURIN_CHECK(burin_android_take_damage(gpu, pending));
    BURIN_CHECK(burin_android_filter_gpu_instances(gpu->last_instances, 2, snapshot, 2, NULL) == 2);
    BURIN_CHECK(memcmp(snapshot, ctx.insts, sizeof(snapshot)) == 0);
    BURIN_CHECK(!burin_android_take_damage(gpu, 0));
    const uint8_t coverage = 255;
    BURIN_CHECK(burin_atlas_upload_glyph(gpu->atlas, 'Q', 16, 0, 1, 1, 1, &coverage, 1) == 0);
    BURIN_CHECK(burin_android_session_step_frame(gpu, 16666667) == 2);
    BURIN_CHECK(burin_android_take_damage(gpu, 0));
    BURIN_CHECK(burin_android_session_step_frame(gpu, 16666667) == 2);
    BURIN_CHECK(!burin_android_take_damage(gpu, 0));
    /* Scale-only changes and atlas edits also invalidate the retained CPU image. */
    BurinSafeAreaInsets insets = {0};
    uint8_t safe[128];
    BURIN_CHECK(burin_mobile_trace_encode_safe_area(1, &insets, 0, 2.5f, safe) == 0);
    BURIN_CHECK(burin_android_session_replay_command_log(cpu, safe, sizeof safe, NULL, NULL, NULL) == 0);
    BURIN_CHECK(burin_android_session_step_frame(cpu, 16666667) == 1);
    BURIN_CHECK(burin_android_take_damage(cpu, 0));
    uint8_t scaled[240 * 160 * 4];
    BURIN_CHECK(burin_rasterize_instances_rgba(cpu->last_instances, 1, cpu->atlas, scaled,
        240, 160, 2.5f, 0.067f, 0.075f, 0.090f, 1.0f) != 0);
    BURIN_CHECK(memcmp(cpu->rgba, scaled, sizeof(scaled)) == 0);
    BURIN_CHECK(burin_android_session_step_frame(cpu, 16666667) == 1);
    BURIN_CHECK(!burin_android_take_damage(cpu, 0));
    BURIN_CHECK(burin_atlas_upload_glyph(cpu->atlas, 'Q', 16, 0, 1, 1, 1, &coverage, 1) == 0);
    BURIN_CHECK(burin_android_session_step_frame(cpu, 16666667) == 1);
    BURIN_CHECK(burin_android_take_damage(cpu, 0));
    burin_android_session_destroy(cpu);
    burin_android_session_destroy(gpu);
    return 0;
}

typedef struct {
    BurinInstance insts[2];
} AndroidImageCtx;

static void android_image_on_frame(void *ud, uint32_t sid, uint32_t w, uint32_t h, float scale,
                                   uint64_t dt, uint8_t *pixels, const BurinInstance **instances, uint32_t *count) {
    (void)sid; (void)w; (void)h; (void)scale; (void)dt; (void)pixels;
    AndroidImageCtx *ctx = ud;
    *instances = ctx->insts;
    *count = 2U;
}

static void android_fill_texels(uint8_t *px, uint32_t count, uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    for (uint32_t i = 0; i < count; ++i) {
        px[i * 4U + 0U] = r;
        px[i * 4U + 1U] = g;
        px[i * 4U + 2U] = b;
        px[i * 4U + 3U] = a;
    }
}

static void android_image_quad(BurinInstance *inst, float x, const BurinImageRegion *r) {
    memset(inst, 0, sizeof(*inst));
    inst->rect[0] = x;
    inst->rect[1] = 8.0f;
    inst->rect[2] = 16.0f;
    inst->rect[3] = 16.0f;
    inst->radii[0] = (float)r->x;
    inst->radii[1] = (float)r->y;
    inst->radii[2] = (float)(r->x + r->w);
    inst->radii[3] = (float)(r->y + r->h);
    for (int i = 0; i < 4; ++i) inst->fill_rgba[i] = 1.0f;
    inst->kind = BURIN_INSTANCE_KIND_IMAGE;
}

static int android_rgba_at(const BurinAndroidSession *s, uint32_t x, uint32_t y, uint8_t out[4]) {
    uint32_t len = 0U, w = 0U, h = 0U;
    const uint8_t *fb = burin_android_session_framebuffer_rgba(s, &len);
    if (!fb || burin_android_session_framebuffer_dimensions(s, &w, &h) != 0 || x >= w || y >= h) return -1;
    size_t off = ((size_t)y * w + x) * 4U;
    if (off + 4U > len) return -1;
    memcpy(out, fb + off, 4U);
    return 0;
}

/* Bilinear sampling of a uniform region may round one step either way. */
static int android_near(const uint8_t a[4], const uint8_t b[4]) {
    for (int i = 0; i < 4; ++i)
        if (a[i] > b[i] + 1 || b[i] > a[i] + 1) return 0;
    return 1;
}

static int test_image_atlas_binding(void) {
    static uint8_t snapshot[BURIN_ANDROID_IMAGE_ATLAS_BYTES];
    static uint8_t scratch[BURIN_ANDROID_IMAGE_ATLAS_BYTES];
    uint8_t red[4 * 4 * 4], blue[4 * 4 * 4], green[4 * 4 * 4];
    android_fill_texels(red, 16U, 255U, 0U, 0U, 255U);
    android_fill_texels(blue, 16U, 0U, 0U, 255U, 128U);
    android_fill_texels(green, 16U, 0U, 255U, 0U, 255U);

    BurinImageAtlasHandle *a = burin_image_atlas_create();
    BurinImageAtlasHandle *b = burin_image_atlas_create();
    BURIN_CHECK(a != NULL && b != NULL);
    BurinImageRegion ra = {0}, rb = {0}, rg = {0}, again = {0};
    BURIN_CHECK(burin_image_atlas_upload_rgba(a, 4U, 4U, red, sizeof(red), &ra) == 0);
    BURIN_CHECK(burin_image_atlas_upload_rgba(a, 4U, 4U, blue, sizeof(blue), &rb) == 0);
    BURIN_CHECK(burin_image_atlas_upload_rgba(b, 4U, 4U, green, sizeof(green), &rg) == 0);
    BURIN_CHECK(rg.x == ra.x && rg.y == ra.y);

    /* 16x16 logical quads at 2x are 32x32 px over 4x4 texels; centers sample interior texels only. */
    AndroidImageCtx ctx;
    android_image_quad(&ctx.insts[0], 8.0f, &ra);
    android_image_quad(&ctx.insts[1], 32.0f, &rb);
    BurinMobileConfig cfg = {.width = 64U, .height = 32U, .scale_factor = 2.0f, .user_data = &ctx};
    BurinMobileCallbacks cb = {.on_frame = android_image_on_frame};
    BurinAndroidSession *s = burin_android_session_create(&cfg, &cb);
    BURIN_CHECK(s != NULL && burin_android_session_is_gpu_mode(s) == 0U);
    uint32_t pw = 0U, ph = 0U;
    BURIN_CHECK(burin_android_session_framebuffer_dimensions(s, &pw, &ph) == 0 && pw == 128U && ph == 64U);
    BURIN_CHECK(burin_android_session_set_image_atlas(NULL, a) == -1);

    uint8_t px[4], bg[4];
    const uint8_t clear[4] = { 17U, 19U, 23U, 255U };
    const uint8_t white[4] = { 255U, 255U, 255U, 255U };
    const uint8_t opaque_red[4] = { 255U, 0U, 0U, 255U };
    const uint8_t opaque_green[4] = { 0U, 255U, 0U, 255U };

    /* Unbound sessions keep the legacy path: image quads draw their white tint. */
    BURIN_CHECK(burin_android_session_step_frame(s, 16666667ULL) == 2);
    BURIN_CHECK(android_rgba_at(s, 32U, 32U, px) == 0 && memcmp(px, white, 4) == 0);

    BURIN_CHECK(burin_android_session_set_image_atlas(s, a) == 0);
    BURIN_CHECK(burin_android_session_step_frame(s, 16666667ULL) == 2);
    BURIN_CHECK(android_rgba_at(s, 2U, 2U, bg) == 0 && memcmp(bg, clear, 4) == 0);
    BURIN_CHECK(android_rgba_at(s, 32U, 32U, px) == 0 && android_near(px, opaque_red));
    /* Straight alpha 128 blue composited over the opaque clear color. */
    BURIN_CHECK(android_rgba_at(s, 80U, 32U, px) == 0);
    BURIN_CHECK(px[2] >= 130U && px[2] <= 150U && px[0] <= 12U && px[3] == 255U);

    uint32_t key[4] = { 0U, 0U, 0U, 0U };
    BURIN_CHECK(burin_android_copy_image_atlas_if_changed(s, 0U, 0U, snapshot, sizeof(snapshot), key) == 1);
    BURIN_CHECK(key[0] == BURIN_IMAGE_ATLAS_W && key[1] == BURIN_IMAGE_ATLAS_H && key[3] != 0U);
    const size_t red_off = ((size_t)(ra.y + 1U) * BURIN_IMAGE_ATLAS_W + ra.x + 1U) * 4U;
    BURIN_CHECK(memcmp(snapshot + red_off, opaque_red, 4) == 0);
    /* Unchanged frames never reach the copy: no buffer is needed. */
    BURIN_CHECK(burin_android_copy_image_atlas_if_changed(s, key[3], key[2], NULL, 0U, key) == 0);

    /* Rebinding the same handle keeps the generation but is a new identity. */
    uint32_t rebound[4] = { 0U, 0U, 0U, 0U };
    BURIN_CHECK(burin_android_session_set_image_atlas(s, a) == 0);
    BURIN_CHECK(burin_android_copy_image_atlas_if_changed(s, key[3], key[2], NULL, 0U, rebound) == -2);
    BURIN_CHECK(burin_android_copy_image_atlas_if_changed(s, key[3], key[2], scratch, sizeof(scratch), rebound) == 1);
    BURIN_CHECK(rebound[2] == key[2] && rebound[3] != key[3]);

    /* Reset with unchanged instances: the next frame and the GPU key both see it. */
    burin_image_atlas_reset(a);
    BURIN_CHECK(burin_android_copy_image_atlas_if_changed(s, rebound[3], rebound[2], NULL, 0U, rebound) == -2);
    BURIN_CHECK(burin_android_session_step_frame(s, 16666667ULL) == 2);
    BURIN_CHECK(android_rgba_at(s, 32U, 32U, px) == 0 && memcmp(px, bg, 4) == 0);
    BURIN_CHECK(burin_image_atlas_upload_rgba(a, 4U, 4U, red, sizeof(red), &again) == 0);
    BURIN_CHECK(again.x == ra.x && again.y == ra.y);
    BURIN_CHECK(burin_android_session_step_frame(s, 16666667ULL) == 2);
    BURIN_CHECK(android_rgba_at(s, 32U, 32U, px) == 0 && android_near(px, opaque_red));

    /* A different handle under identical instances, detected even against its own generation. */
    uint32_t gen_b = 0U;
    BURIN_CHECK(burin_image_atlas_pixels_rgba(b, NULL, NULL, &gen_b) != NULL);
    BURIN_CHECK(burin_android_session_set_image_atlas(s, b) == 0);
    BURIN_CHECK(burin_android_session_step_frame(s, 16666667ULL) == 2);
    BURIN_CHECK(android_rgba_at(s, 32U, 32U, px) == 0 && android_near(px, opaque_green));
    BURIN_CHECK(burin_android_copy_image_atlas_if_changed(s, rebound[3], gen_b, NULL, 0U, rebound) == -2);

    /* A replacement presenter (EGL loss) starts from (0, 0) and must re-upload. A failed copy
     * leaves the caller's key untouched, so the next attempt still sees the change. */
    uint32_t lost[4] = { 7U, 7U, 7U, 7U };
    BURIN_CHECK(burin_android_copy_image_atlas_if_changed(s, 0U, 0U, scratch, sizeof(scratch) - 1U, lost) == -2);
    BURIN_CHECK(lost[0] == 7U && lost[1] == 7U && lost[2] == 7U && lost[3] == 7U);
    BURIN_CHECK(burin_android_copy_image_atlas_if_changed(s, 0U, 0U, scratch, sizeof(scratch), lost) == 1);
    BURIN_CHECK(lost[2] == gen_b && memcmp(scratch + red_off, opaque_green, 4) == 0);

    /* Unbind publishes an empty texture without bytes, then settles. */
    uint32_t empty[4] = { 7U, 7U, 7U, 7U };
    BURIN_CHECK(burin_android_session_set_image_atlas(s, NULL) == 0);
    BURIN_CHECK(burin_android_copy_image_atlas_if_changed(s, lost[3], lost[2], NULL, 0U, empty) == 1);
    BURIN_CHECK(empty[0] == 0U && empty[1] == 0U && empty[2] == 0U && empty[3] != lost[3]);
    BURIN_CHECK(burin_android_copy_image_atlas_if_changed(s, empty[3], 0U, NULL, 0U, empty) == 0);

    /* Caller-owned atlases may be destroyed once unbound; copied snapshots stay intact. */
    burin_image_atlas_destroy(a);
    burin_image_atlas_destroy(b);
    BURIN_CHECK(burin_android_session_step_frame(s, 16666667ULL) == 2);
    BURIN_CHECK(android_rgba_at(s, 32U, 32U, px) == 0 && memcmp(px, white, 4) == 0);
    BURIN_CHECK(memcmp(snapshot + red_off, opaque_red, 4) == 0);
    BURIN_CHECK(memcmp(scratch + red_off, opaque_green, 4) == 0);
    burin_android_session_destroy(s);
    return 0;
}

/* Each view bind returns its own serial; a release unbinds only while handle and serial both match. */
static int test_view_image_atlas_release(void) {
    BurinImageAtlasHandle *a = burin_image_atlas_create();
    BurinImageAtlasHandle *b = burin_image_atlas_create();
    BURIN_CHECK(a != NULL && b != NULL);
    BurinMobileConfig cfg = {.width = 16U, .height = 16U, .scale_factor = 1.0f};
    BurinAndroidSession *s = burin_android_session_create(&cfg, NULL);
    BURIN_CHECK(s != NULL);

    /* Two views share one session and bind the same handle in turn. The first view's late
     * release must not clear the second view's bind; the second view's release does. */
    const int64_t first = burin_android_view_bind_image_atlas(s, a);
    const int64_t second = burin_android_view_bind_image_atlas(s, a);
    BURIN_CHECK(first > 0 && second > 0 && first != second && s->image_atlas_binding == (uint32_t)second);
    burin_android_view_release_image_atlas(s, a, (uint32_t)first);
    BURIN_CHECK(s->image_atlas == a && s->image_atlas_binding == (uint32_t)second);
    burin_android_view_release_image_atlas(s, a, (uint32_t)second);
    BURIN_CHECK(s->image_atlas == NULL);
    /* A repeated release, or the first view's after the unbind, changes nothing. */
    const uint32_t unbound = s->image_atlas_binding;
    burin_android_view_release_image_atlas(s, a, (uint32_t)second);
    burin_android_view_release_image_atlas(s, a, (uint32_t)first);
    BURIN_CHECK(s->image_atlas == NULL && s->image_atlas_binding == unbound);

    /* The second view replaces, unbinds and rebinds the handle; only its latest serial releases. */
    const int64_t replaced = burin_android_view_bind_image_atlas(s, b);
    const int64_t cleared = burin_android_view_bind_image_atlas(s, NULL);
    const int64_t rebound = burin_android_view_bind_image_atlas(s, a);
    BURIN_CHECK(replaced > 0 && cleared > 0 && rebound > 0 && s->image_atlas == a);
    burin_android_view_release_image_atlas(s, b, (uint32_t)replaced);
    burin_android_view_release_image_atlas(s, a, (uint32_t)replaced);
    burin_android_view_release_image_atlas(s, b, (uint32_t)rebound);
    BURIN_CHECK(s->image_atlas == a && s->image_atlas_binding == (uint32_t)rebound);

    /* The embedder rebinding the same handle, or replacing and returning to it, is not the view's. */
    BURIN_CHECK(burin_android_session_set_image_atlas(s, a) == 0);
    burin_android_view_release_image_atlas(s, a, (uint32_t)rebound);
    BURIN_CHECK(s->image_atlas == a);
    const int64_t mine = burin_android_view_bind_image_atlas(s, a);
    BURIN_CHECK(mine > 0);
    BURIN_CHECK(burin_android_session_set_image_atlas(s, b) == 0 && burin_android_session_set_image_atlas(s, a) == 0);
    burin_android_view_release_image_atlas(s, a, (uint32_t)mine);
    BURIN_CHECK(s->image_atlas == a);
    /* Likewise an embedder unbind followed by a rebind of the same handle. */
    const int64_t again = burin_android_view_bind_image_atlas(s, a);
    BURIN_CHECK(again > 0);
    BURIN_CHECK(burin_android_session_set_image_atlas(s, NULL) == 0 && burin_android_session_set_image_atlas(s, a) == 0);
    const uint32_t owner_binding = s->image_atlas_binding;
    burin_android_view_release_image_atlas(s, a, (uint32_t)again);
    BURIN_CHECK(s->image_atlas == a && s->image_atlas_binding == owner_binding);

    /* Rejected binds and releases leave the session unchanged; serial 0 never matches. */
    BURIN_CHECK(burin_android_view_bind_image_atlas(NULL, a) == -1);
    burin_android_view_release_image_atlas(NULL, a, owner_binding);
    burin_android_view_release_image_atlas(s, NULL, owner_binding);
    burin_android_view_release_image_atlas(s, a, 0U);
    BURIN_CHECK(s->image_atlas == a && s->image_atlas_binding == owner_binding);

    /* The serial wraps past UINT32_MAX to 1, never 0, and still identifies the latest bind. */
    s->image_atlas_binding = UINT32_MAX - 1U;
    const int64_t top = burin_android_view_bind_image_atlas(s, a);
    const int64_t wrapped = burin_android_view_bind_image_atlas(s, a);
    BURIN_CHECK(top == (int64_t)UINT32_MAX && wrapped == 1);
    burin_android_view_release_image_atlas(s, a, (uint32_t)top);
    BURIN_CHECK(s->image_atlas == a);
    burin_android_view_release_image_atlas(s, a, (uint32_t)wrapped);
    BURIN_CHECK(s->image_atlas == NULL);

    /* A reset advances the serial, so a bind made before it can no longer release. */
    const int64_t stale = burin_android_view_bind_image_atlas(s, a);
    BURIN_CHECK(stale > 0);
    burin_android_session_reset_fields(s);
    BURIN_CHECK(burin_android_session_init_in_place(s, &cfg, NULL) == 0);
    BURIN_CHECK(s->image_atlas == NULL && s->image_atlas_binding != (uint32_t)stale);
    BURIN_CHECK(burin_android_session_set_image_atlas(s, a) == 0);
    burin_android_view_release_image_atlas(s, a, (uint32_t)stale);
    BURIN_CHECK(s->image_atlas == a);
    burin_android_session_destroy(s);
    burin_image_atlas_destroy(a);
    burin_image_atlas_destroy(b);
    return 0;
}

static int test_image_atlas_damage(void) {
    uint8_t red[4 * 4 * 4], green[4 * 4 * 4];
    android_fill_texels(red, 16U, 255U, 0U, 0U, 255U);
    android_fill_texels(green, 16U, 0U, 255U, 0U, 255U);
    BurinImageAtlasHandle *c = burin_image_atlas_create();
    BURIN_CHECK(c != NULL);
    BurinImageRegion rc = {0};
    BURIN_CHECK(burin_image_atlas_upload_rgba(c, 4U, 4U, red, sizeof(red), &rc) == 0);

    /* GPU on_frame sessions: image-only changes damage with byte-identical instances. */
    AndroidImageCtx ctx;
    android_image_quad(&ctx.insts[0], 8.0f, &rc);
    android_image_quad(&ctx.insts[1], 32.0f, &rc);
    BurinMobileConfig cfg = {.width = 64U, .height = 32U, .scale_factor = 2.0f, .user_data = &ctx,
                             .render_mode = BURIN_MOBILE_RENDER_GPU_INSTANCED};
    BurinMobileCallbacks cb = {.on_frame = android_image_on_frame};
    BurinAndroidSession *gs = burin_android_session_create(&cfg, &cb);
    BURIN_CHECK(gs && gs->gpu_instanced);
    BURIN_CHECK(burin_android_session_step_frame(gs, 16666667ULL) == 2 && burin_android_take_damage(gs, 0));
    BURIN_CHECK(burin_android_session_step_frame(gs, 16666667ULL) == 2 && !burin_android_take_damage(gs, 0));
    BURIN_CHECK(burin_android_session_set_image_atlas(gs, c) == 0);
    BURIN_CHECK(burin_android_session_step_frame(gs, 16666667ULL) == 2 && burin_android_take_damage(gs, 0));
    BURIN_CHECK(burin_android_session_step_frame(gs, 16666667ULL) == 2 && !burin_android_take_damage(gs, 0));
    BURIN_CHECK(burin_image_atlas_upload_rgba(c, 4U, 4U, green, sizeof(green), &rc) == 0);
    BURIN_CHECK(burin_android_session_step_frame(gs, 16666667ULL) == 2 && burin_android_take_damage(gs, 0));
    BURIN_CHECK(burin_android_session_step_frame(gs, 16666667ULL) == 2 && !burin_android_take_damage(gs, 0));
    BURIN_CHECK(burin_android_session_set_image_atlas(gs, c) == 0);
    BURIN_CHECK(burin_android_session_step_frame(gs, 16666667ULL) == 2 && burin_android_take_damage(gs, 0));
    /* A binding change while backgrounded produces no frame or damage until foreground. */
    burin_android_session_on_lifecycle(gs, BURIN_MOBILE_LIFECYCLE_BACKGROUND);
    BURIN_CHECK(burin_android_session_set_image_atlas(gs, NULL) == 0);
    BURIN_CHECK(burin_android_session_step_frame(gs, 16666667ULL) == 0 && !burin_android_take_damage(gs, 0));
    burin_android_session_on_lifecycle(gs, BURIN_MOBILE_LIFECYCLE_FOREGROUND);
    BURIN_CHECK(burin_android_session_step_frame(gs, 16666667ULL) == 2 && burin_android_take_damage(gs, 0));
    /* An explicit view request still survives an image-driven frame. */
    BURIN_CHECK(burin_android_session_set_image_atlas(gs, c) == 0);
    BURIN_CHECK(burin_android_session_step_frame(gs, 16666667ULL) == 2 && burin_android_take_damage(gs, 1));
    BURIN_CHECK(!burin_android_take_damage(gs, 0));
    /* Teardown with a live binding releases nothing the caller owns. */
    burin_android_session_destroy(gs);
    BURIN_CHECK(burin_image_atlas_upload_rgba(c, 4U, 4U, red, sizeof(red), &rc) == 0);

    /* Kernel sessions rasterize through the bound atlas and re-rasterize only on image changes. */
    BurinMobileConfig kcfg = {.width = 32U, .height = 16U, .scale_factor = 2.0f};
    BurinAndroidSession *ks = burin_android_session_create(&kcfg, NULL);
    BURIN_CHECK(ks && !ks->cb.on_frame && ks->rgba);
    BURIN_CHECK(burin_android_session_step_frame(ks, 16666667ULL) >= 0 && burin_android_take_damage(ks, 0));
    raster_calls = 0U;
    BURIN_CHECK(burin_android_session_step_frame(ks, 16666667ULL) >= 0 && !burin_android_take_damage(ks, 0));
    BURIN_CHECK(raster_calls == 0U);
    BURIN_CHECK(burin_android_session_set_image_atlas(ks, c) == 0);
    BURIN_CHECK(burin_android_session_step_frame(ks, 16666667ULL) >= 0 && burin_android_take_damage(ks, 0));
    BURIN_CHECK(raster_calls == 1U && raster_images == c);
    BURIN_CHECK(burin_android_session_step_frame(ks, 16666667ULL) >= 0 && !burin_android_take_damage(ks, 0));
    BURIN_CHECK(raster_calls == 1U);
    burin_image_atlas_reset(c);
    BURIN_CHECK(burin_android_session_step_frame(ks, 16666667ULL) >= 0 && burin_android_take_damage(ks, 0));
    BURIN_CHECK(raster_calls == 2U && raster_images == c);
    BURIN_CHECK(burin_android_session_set_image_atlas(ks, NULL) == 0);
    BURIN_CHECK(burin_android_session_step_frame(ks, 16666667ULL) >= 0 && burin_android_take_damage(ks, 0));
    BURIN_CHECK(raster_calls == 3U && raster_images == NULL);
    BURIN_CHECK(burin_android_session_set_image_atlas(ks, c) == 0);
    burin_android_session_destroy(ks);

    /* Re-initializing or shutting down the default session drops the binding under a new identity. */
    BurinMobileConfig def_cfg = {.width = 64U, .height = 32U, .scale_factor = 1.0f};
    BURIN_CHECK(burin_android_host_init(&def_cfg, NULL) == 0);
    BURIN_CHECK(burin_android_host_set_image_atlas(c) == 0);
    const uint32_t bound = g_and_default_session.image_atlas_binding;
    BURIN_CHECK(burin_android_host_init(&def_cfg, NULL) == 0);
    BURIN_CHECK(g_and_default_session.image_atlas == NULL && g_and_default_session.image_atlas_binding != bound);
    BURIN_CHECK(burin_android_host_set_image_atlas(c) == 0);
    burin_android_host_shutdown();
    BURIN_CHECK(g_and_default_session.image_atlas == NULL);
    BURIN_CHECK(burin_android_host_set_image_atlas(c) == -1);
    BURIN_CHECK(burin_image_atlas_upload_rgba(c, 4U, 4U, green, sizeof(green), &rc) == 0);
    burin_image_atlas_destroy(c);
    raster_calls = 0U;
    return 0;
}

int main(void) {
    BURIN_CHECK(test_image_atlas_binding() == 0);
    BURIN_CHECK(test_view_image_atlas_release() == 0);
    BURIN_CHECK(test_image_atlas_damage() == 0);
    BURIN_CHECK(check_sparse_redraw() == 0);
    BURIN_CHECK(check_physical_framebuffer() == 0);
    BURIN_CHECK(check_raw_callback_stride() == 0);
    BURIN_CHECK(check_exact_2x_quadrants() == 0);
    BURIN_CHECK(check_cpu_admission() == 0);
    BURIN_CHECK(check_callback_framebuffer_regressions() == 0);
    /* Legacy/unzeroed render_mode defaults safely to CPU FB mode */
    BurinMobileConfig legacy_cfg = {0};
    legacy_cfg.width       = 412;
    legacy_cfg.height      = 915;
    legacy_cfg.render_mode = 99U;
    BurinAndroidSession *legacy_s = burin_android_session_create(&legacy_cfg, NULL);
    BURIN_CHECK(legacy_s != NULL);
    BURIN_CHECK(burin_android_session_is_gpu_mode(legacy_s) == 0U);
    burin_android_session_destroy(legacy_s);

    /* GPU instanced mode: zero CPU framebuffer allocation */
    AndroidGpuCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.insts[0].rect[2] = 380.0f;
    ctx.insts[0].rect[3] = 56.0f;
    ctx.insts[0].fill_rgba[3] = 1.0f;
    ctx.insts[1] = ctx.insts[0];

    BurinMobileConfig gpu_cfg = {0};
    gpu_cfg.width        = 412;
    gpu_cfg.height       = 915;
    gpu_cfg.scale_factor = 3.0f;
    gpu_cfg.render_mode  = (uint8_t)BURIN_MOBILE_RENDER_GPU_INSTANCED;
    gpu_cfg.user_data    = &ctx;

    BurinMobileCallbacks gpu_cb = {0};
    gpu_cb.on_frame = android_gpu_on_frame;

    BurinAndroidSession *s = burin_android_session_create(&gpu_cfg, &gpu_cb);
    BURIN_CHECK(s != NULL);
    BURIN_CHECK(burin_android_session_is_gpu_mode(s) == 1U);

    uint32_t fb_bytes = 999U;
    BURIN_CHECK(burin_android_session_framebuffer_rgba(s, &fb_bytes) == NULL && fb_bytes == 0U);
    BURIN_CHECK(burin_android_session_resize(s, 480, 960, 3.0f, BURIN_ORIENTATION_PORTRAIT) == 0);
    BURIN_CHECK(burin_android_session_framebuffer_rgba(s, &fb_bytes) == NULL && fb_bytes == 0U);

    BURIN_CHECK(burin_android_session_step_frame(s, 8333333ULL) == 2);
    BURIN_CHECK(ctx.calls == 1 && ctx.saw_null_fb == 1);
    uint32_t icount = 0U;
    const BurinInstance *insts = burin_android_session_instances(s, &icount);
    BURIN_CHECK(insts == ctx.insts && icount == 2U);

    /* Atlas R8 pixel readout + generation counter + TTF validation */
    BurinAtlasHandle *atlas = burin_android_session_atlas(s);
    BURIN_CHECK(atlas != NULL);
    uint32_t aw = 0, ah = 0, agen0 = 0, agen1 = 0;
    const uint8_t *apx = burin_atlas_pixels_r8(atlas, &aw, &ah, &agen0);
    BURIN_CHECK(apx != NULL && aw == 1024U && ah == 1024U && agen0 > 0U);

    BurinInstance glyphs[64];
    uint32_t gcount = 0U;
    const char *sample = "Android \xE2\x80\xA6 GLES3";
    BURIN_CHECK(burin_atlas_emit_text(
        atlas, glyphs, 64U, &gcount, (const uint8_t *)sample, (uint32_t)strlen(sample),
        8.0f, 16.0f, 16U, BURIN_FONT_REGULAR, 1.0f, 1.0f, 1.0f, 1.0f) == 0);
    BURIN_CHECK(gcount > 0U);
    BURIN_CHECK(burin_atlas_pixels_r8(atlas, NULL, NULL, &agen1) == apx && agen1 != agen0);

    const uint8_t bad_ttf[4] = { 0x00, 0x01, 0x02, 0x03 };
    BURIN_CHECK(burin_android_session_load_ttf(s, BURIN_FONT_REGULAR, bad_ttf, sizeof(bad_ttf)) == -3);
    BURIN_CHECK(burin_android_session_load_ttf(s, BURIN_FONT_REGULAR, NULL, 0U) == -1);

    /* Toggle CPU fallback -> GPU instanced */
    BURIN_CHECK(burin_android_session_set_gpu_mode(s, 0U) == 0);
    BURIN_CHECK(burin_android_session_is_gpu_mode(s) == 0U);
    BURIN_CHECK(burin_android_session_framebuffer_rgba(s, &fb_bytes) != NULL && fb_bytes > 0U);
    BURIN_CHECK(burin_android_session_set_gpu_mode(s, 1U) == 0);
    BURIN_CHECK(burin_android_session_is_gpu_mode(s) == 1U);
    BURIN_CHECK(burin_android_session_framebuffer_rgba(s, &fb_bytes) == NULL && fb_bytes == 0U);

    /* Embedded GLES3 uber-shader export sanity */
    uint32_t vs_len = 0U, fs_len = 0U;
    const uint8_t *vs = burin_shader_gles3_vertex(&vs_len);
    const uint8_t *fs = burin_shader_gles3_fragment(&fs_len);
    BURIN_CHECK(vs != NULL && vs_len > 256U && vs[vs_len] == 0U);
    BURIN_CHECK(fs != NULL && fs_len > 512U && fs[fs_len] == 0U);
    BURIN_CHECK(strstr((const char *)vs, "#version 300 es") != NULL);
    BURIN_CHECK(strstr((const char *)fs, "u_glyph_atlas") != NULL);

    /* Switching CPU -> GPU inside on_frame must not use-after-free freed CPU framebuffer */
    BURIN_CHECK(burin_android_session_set_gpu_mode(s, 0U) == 0);
    ctx.session = s;
    ctx.switch_to_gpu_in_frame = 1;
    BURIN_CHECK(burin_android_session_step_frame(s, 8333333ULL) == 2);
    BURIN_CHECK(burin_android_session_is_gpu_mode(s) == 1U);
    ctx.switch_to_gpu_in_frame = 0;

    /* GPU instance filter excludes bezier_glyph (7) and unknown kinds (>8) */
    BurinInstance mixed[4];
    memset(mixed, 0, sizeof(mixed));
    mixed[0].kind = 0U;  /* rect - keep */
    mixed[1].kind = 7U;  /* bezier_glyph - skip */
    mixed[2].kind = 99U; /* unknown - skip */
    mixed[3].kind = 1U;  /* glyph - keep */
    BurinInstance filtered[4];
    uint32_t total_supported = 0U;
    uint32_t copied = burin_android_filter_gpu_instances(mixed, 4U, filtered, 4U, &total_supported);
    BURIN_CHECK(total_supported == 2U && copied == 2U);
    BURIN_CHECK(filtered[0].kind == 0U && filtered[1].kind == 1U);

    burin_android_session_destroy(s);
    /* Native text measurement callback contract & deterministic fallback */
    {
        BurinMobileHandle *mh = burin_mobile_create(412, 915, 3.0f);
        BURIN_CHECK(mh != NULL);

        const char *copy = "Android StaticLayout multi-line card height parity test across widths";
        float def_w = 0.0f, def_h = 0.0f;
        BURIN_CHECK(burin_android_measure_text(
            mh, (const uint8_t *)copy, (uint32_t)strlen(copy), 180.0f, 15.0f, 2U, &def_w, &def_h) == 0);
        BURIN_CHECK(def_w > 0.0f && def_w <= 180.0f && def_h > 30.0f);

        int fail = 0;
        BURIN_CHECK(burin_android_register_text_measurer(mh, android_test_measure_text_cb, &fail) == 0);
        float cb_w = 0.0f, cb_h = 0.0f;
        BURIN_CHECK(burin_android_measure_text(
            mh, (const uint8_t *)copy, (uint32_t)strlen(copy), 180.0f, 15.0f, 2U, &cb_w, &cb_h) == 0);
        BURIN_CHECK(cb_h > def_h);

        fail = 1;
        float fb_w = 0.0f, fb_h = 0.0f;
        BURIN_CHECK(burin_android_measure_text(
            mh, (const uint8_t *)copy, (uint32_t)strlen(copy), 180.0f, 15.0f, 2U, &fb_w, &fb_h) == 0);
        BURIN_CHECK(fabsf(fb_w - def_w) < 0.01f && fabsf(fb_h - def_h) < 0.01f);

        BURIN_CHECK(burin_android_register_text_measurer(mh, NULL, NULL) == 0);
        burin_mobile_destroy(mh);

        /* Session-typed Android measurer bridge forwards safely to session->mobile */
        BurinMobileConfig tm_cfg = {0};
        tm_cfg.width = 412;
        tm_cfg.height = 915;
        tm_cfg.scale_factor = 3.0f;
        BurinAndroidSession *ts = burin_android_session_create(&tm_cfg, NULL);
        BURIN_CHECK(ts != NULL && burin_android_session_mobile(ts) != NULL);
        fail = 0;
        BURIN_CHECK(burin_android_session_register_text_measurer(ts, android_test_measure_text_cb, &fail) == 0);
        BURIN_CHECK(burin_android_session_measure_text(
            ts, (const uint8_t *)copy, (uint32_t)strlen(copy), 180.0f, 15.0f, 2U, &cb_w, &cb_h) == 0);
        BURIN_CHECK(cb_h > def_h);
        BURIN_CHECK(burin_android_session_register_text_measurer(ts, NULL, NULL) == 0);
        burin_android_session_destroy(ts);
    }

    /* Android AccessibilityNodeProvider projection & ActionSurface contract tests */
    {
        char id_buf[32];
        BURIN_CHECK(burin_android_a11y_format_id(101U, id_buf, sizeof(id_buf)) == 14);
        BURIN_CHECK(strcmp(id_buf, "burin.node.101") == 0);
        BURIN_CHECK(burin_android_a11y_format_id(0U, id_buf, sizeof(id_buf)) == -1);
        BURIN_CHECK(burin_android_a11y_format_id(101U, id_buf, 10U) == -1);

        BurinActionItem item;
        memset(&item, 0, sizeof(item));
        item.action_id = 101U;
        item.enabled   = 1U;
        item.x         = 10.0f;
        item.y         = 20.0f;
        item.width     = 100.0f;
        item.height    = 48.0f;

        int32_t l = 0, t = 0, r = 0, b = 0;
        /* 3x pixel density projection: 400x800 dp -> 1200x2400 px */
        BURIN_CHECK(burin_android_a11y_project_rect(&item, 400U, 800U, 1200, 2400, &l, &t, &r, &b) == 0);
        BURIN_CHECK(l == 30 && t == 60 && r == 330 && b == 204);

        /* Off-screen and NaN rects rejected */
        item.x = 500.0f;
        BURIN_CHECK(burin_android_a11y_project_rect(&item, 400U, 800U, 1200, 2400, &l, &t, &r, &b) == -1);
        item.x = NAN;
        BURIN_CHECK(burin_android_a11y_project_rect(&item, 400U, 800U, 1200, 2400, &l, &t, &r, &b) == -1);

        AndroidA11yImeCtx ime_ctx;
        memset(&ime_ctx, 0, sizeof(ime_ctx));
        BurinMobileConfig a11y_cfg = {0};
        a11y_cfg.width        = 412;
        a11y_cfg.height       = 915;
        a11y_cfg.scale_factor = 3.0f;
        a11y_cfg.user_data    = &ime_ctx;
        BurinMobileCallbacks a11y_cb = {0};
        a11y_cb.on_ime_commit = android_a11y_on_ime_commit;

        BurinAndroidSession *as = burin_android_session_create(&a11y_cfg, &a11y_cb);
        BURIN_CHECK(as != NULL);
        BurinActionSurfaceHandle *surf = burin_android_session_action_surface(as);
        BURIN_CHECK(surf != NULL);

        const char *lbl_ok  = "Submit";
        const char *lbl_dis = "Locked";
        BurinActionDesc actions[2];
        memset(actions, 0, sizeof(actions));
        actions[0].action_id = 101U;
        actions[0].enabled   = 1U;
        actions[0].checked   = 1U;
        actions[0].x         = 20.0f;
        actions[0].y         = 40.0f;
        actions[0].width     = 140.0f;
        actions[0].height    = 48.0f;
        actions[0].label_utf8 = lbl_ok;

        actions[1].action_id = 102U;
        actions[1].enabled   = 0U;
        actions[1].x         = 20.0f;
        actions[1].y         = 100.0f;
        actions[1].width     = 140.0f;
        actions[1].height    = 48.0f;
        actions[1].label_utf8 = lbl_dis;

        BURIN_CHECK(burin_android_session_publish_actions(as, actions, 2U) == 0);
        uint64_t gen1 = burin_action_surface_generation(surf);
        BURIN_CHECK(gen1 > 0ULL && burin_action_surface_count(surf) == 2U);

        /* Input focus is separate from accessibility focus */
        BURIN_CHECK(burin_android_a11y_perform_action(as, 101U, BURIN_ANDROID_A11Y_ACTION_FOCUS, gen1, NULL, 0U) == 1);
        BURIN_CHECK(burin_action_surface_focused_id(surf) == 101U);
        BURIN_CHECK(burin_android_a11y_focused_action_id(as) == 0U);

        /* Accessibility focus succeeds on disabled control without mutating input focus */
        BURIN_CHECK(burin_android_a11y_perform_action(as, 102U, BURIN_ANDROID_A11Y_ACTION_ACCESSIBILITY_FOCUS, gen1, NULL, 0U) == 1);
        BURIN_CHECK(burin_android_a11y_focused_action_id(as) == 102U);
        BURIN_CHECK(burin_action_surface_focused_id(surf) == 101U);

        /* Clear accessibility focus rejects mismatched id and clears matching id */
        BURIN_CHECK(burin_android_a11y_perform_action(as, 101U, BURIN_ANDROID_A11Y_ACTION_CLEAR_ACCESSIBILITY_FOCUS, gen1, NULL, 0U) == 0);
        BURIN_CHECK(burin_android_a11y_perform_action(as, 102U, BURIN_ANDROID_A11Y_ACTION_CLEAR_ACCESSIBILITY_FOCUS, gen1, NULL, 0U) == 1);
        BURIN_CHECK(burin_android_a11y_focused_action_id(as) == 0U);
        BURIN_CHECK(burin_action_surface_focused_id(surf) == 101U);

        /* Click and clear input focus */
        BURIN_CHECK(burin_android_a11y_perform_action(as, 101U, BURIN_ANDROID_A11Y_ACTION_CLICK, gen1, NULL, 0U) == 1);
        BurinActionEvent ev;
        memset(&ev, 0, sizeof(ev));
        BURIN_CHECK(burin_android_session_poll_action(as, &ev) == 1);
        BURIN_CHECK(ev.action_id == 101U && ev.source == 2U);

        BURIN_CHECK(burin_android_a11y_perform_action(as, 101U, BURIN_ANDROID_A11Y_ACTION_CLEAR_FOCUS, gen1, NULL, 0U) == 1);
        BURIN_CHECK(burin_action_surface_focused_id(surf) == 0U);

        /* ACTION_SET_TEXT routes UTF-8 payload to IME commit on enabled node */
        const char *typed = "hello talkback";
        BURIN_CHECK(burin_android_a11y_perform_action(
            as, 101U, BURIN_ANDROID_A11Y_ACTION_SET_TEXT, gen1, (const uint8_t *)typed, (uint32_t)strlen(typed)) == 1);
        BURIN_CHECK(ime_ctx.commit_calls == 1U && strcmp(ime_ctx.committed, "hello talkback") == 0);

        /* Disabled node click/input-focus/set-text and stale generation rejected */
        BURIN_CHECK(burin_android_a11y_perform_action(as, 102U, BURIN_ANDROID_A11Y_ACTION_FOCUS, gen1, NULL, 0U) == 0);
        BURIN_CHECK(burin_android_a11y_perform_action(as, 102U, BURIN_ANDROID_A11Y_ACTION_CLICK, gen1, NULL, 0U) == 0);
        BURIN_CHECK(burin_android_a11y_perform_action(
            as, 102U, BURIN_ANDROID_A11Y_ACTION_SET_TEXT, gen1, (const uint8_t *)typed, (uint32_t)strlen(typed)) == 0);
        BURIN_CHECK(burin_android_a11y_perform_action(as, 101U, BURIN_ANDROID_A11Y_ACTION_CLICK, gen1 + 1ULL, NULL, 0U) == 0);

        /* Non-structural metadata update (label/checked/rect) changes content hash without bumping generation */
        uint64_t hash1 = burin_android_a11y_content_hash(as);
        BURIN_CHECK(hash1 != 0ULL);
        actions[0].label_utf8 = "Submit Now";
        actions[0].checked    = 0U;
        actions[0].x          = 28.0f;
        BURIN_CHECK(burin_android_session_publish_actions(as, actions, 2U) == 0);
        BURIN_CHECK(burin_action_surface_generation(surf) == gen1);
        uint64_t hash2 = burin_android_a11y_content_hash(as);
        BURIN_CHECK(hash2 != hash1);

        /* High-bit uint32_t action IDs (> INT32_MAX) work across format, a11y focus, and click */
        const uint32_t high_id = 0x80000001U;
        BURIN_CHECK(burin_android_a11y_format_id(high_id, id_buf, sizeof(id_buf)) > 0);
        BURIN_CHECK(strcmp(id_buf, "burin.node.2147483649") == 0);
        BurinActionDesc high_desc;
        memset(&high_desc, 0, sizeof(high_desc));
        high_desc.action_id  = high_id;
        high_desc.enabled    = 1U;
        high_desc.x          = 10.0f;
        high_desc.y          = 10.0f;
        high_desc.width      = 80.0f;
        high_desc.height     = 40.0f;
        high_desc.label_utf8 = "HighBit";
        BURIN_CHECK(burin_android_session_publish_actions(as, &high_desc, 1U) == 0);
        uint64_t gen2 = burin_action_surface_generation(surf);
        BURIN_CHECK(gen2 > gen1);
        /* Removed previous a11y focus is cleared on republish */
        BURIN_CHECK(burin_android_a11y_focused_action_id(as) == 0U);
        BURIN_CHECK(burin_android_a11y_perform_action(as, high_id, BURIN_ANDROID_A11Y_ACTION_ACCESSIBILITY_FOCUS, gen2, NULL, 0U) == 1);
        BURIN_CHECK(burin_android_a11y_focused_action_id(as) == high_id);
        BURIN_CHECK(burin_android_a11y_perform_action(as, high_id, BURIN_ANDROID_A11Y_ACTION_CLICK, gen2, NULL, 0U) == 1);
        memset(&ev, 0, sizeof(ev));
        BURIN_CHECK(burin_android_session_poll_action(as, &ev) == 1);
        BURIN_CHECK(ev.action_id == high_id && ev.source == 2U);

        burin_android_session_destroy(as);
    }

    {
        /* Unified CommandLog trace replay & harvested OS reality fixture parity on Android host session */
        uint8_t wire[16384];
        for (uint8_t fid = 0U; fid < 4U; ++fid) {
            size_t written = 0U;
            BURIN_CHECK(burin_mobile_trace_encode_fixture(fid, wire, sizeof(wire), &written) == 0);
            BURIN_CHECK(written >= 128U && (written % 128U) == 0U);

            BurinMobileConfig cfg;
            memset(&cfg, 0, sizeof(cfg));
            cfg.width        = 390U;
            cfg.height       = 844U;
            cfg.scale_factor = 3.0f;
            cfg.orientation  = BURIN_ORIENTATION_PORTRAIT;
            BurinAndroidSession *rs = burin_android_session_create(&cfg, NULL);
            BURIN_CHECK(rs != NULL);

            uint32_t and_cmds = 0U, and_ticks = 0U;
            uint64_t and_hash = 0ULL;
            BURIN_CHECK(burin_android_session_replay_command_log(rs, wire, written, &and_cmds, &and_ticks, &and_hash) == 0);
            BURIN_CHECK(and_cmds > 0U && and_hash != 0ULL);

            BurinMobileHandle *ref = burin_mobile_create(390U, 844U, 3.0f);
            BURIN_CHECK(ref != NULL);
            uint32_t ref_cmds = 0U, ref_ticks = 0U;
            uint64_t ref_hash = 0ULL;
            BURIN_CHECK(burin_mobile_trace_replay_bytes(ref, wire, written, &ref_cmds, &ref_ticks, &ref_hash) == 0);
            BURIN_CHECK(and_cmds == ref_cmds && and_ticks == ref_ticks && and_hash == ref_hash);

            /* Verify Android runtime state & framebuffer synchronized with final fixture geometry. */
            const BurinMobileRuntime *rt = burin_android_session_runtime_state(rs);
            BURIN_CHECK(rt != NULL);
            uint32_t fb_bytes = 0U;
            const uint8_t *fb = burin_android_session_framebuffer_rgba(rs, &fb_bytes);
            BURIN_CHECK(fb != NULL);
            BURIN_CHECK(fb_bytes == (uint32_t)roundf(rt->width * rt->scale_factor) *
                                    (uint32_t)roundf(rt->height * rt->scale_factor) * 4U);
            if (fid == (uint8_t)BURIN_REALITY_IPHONE_SE_KEYBOARD_SPRING) {
                BURIN_CHECK(rt->width == 375U && rt->height == 667U && fabsf(rt->scale_factor - 2.0f) < 0.01f);
            } else if (fid == (uint8_t)BURIN_REALITY_IPHONE_PRO_DYNAMIC_ISLAND_ROTATE) {
                BURIN_CHECK(rt->width == 852U && rt->height == 393U && rt->orientation == BURIN_ORIENTATION_LANDSCAPE_LEFT);
            } else if (fid == (uint8_t)BURIN_REALITY_IPAD_SPLIT_VIEW_IME) {
                BURIN_CHECK(rt->width == 320U && rt->height == 1024U);
            } else if (fid == (uint8_t)BURIN_REALITY_ANDROID_GESTURE_NAV_FOLDABLE) {
                BURIN_CHECK(rt->width == 717U && rt->height == 841U && rt->lifecycle_state == BURIN_MOBILE_LIFECYCLE_FOREGROUND);
            }

            burin_mobile_destroy(ref);
            burin_android_session_destroy(rs);
        }

        /* Verify callbacks, ActionSurface invoke/focus, 0-frame no-op, NULL rejection, and no-mutation on error. */
        ReplayCbTracker tracker;
        memset(&tracker, 0, sizeof(tracker));
        BurinMobileConfig cfg;
        memset(&cfg, 0, sizeof(cfg));
        cfg.width        = 390U;
        cfg.height       = 844U;
        cfg.scale_factor = 3.0f;
        cfg.orientation  = BURIN_ORIENTATION_PORTRAIT;
        cfg.user_data    = &tracker;
        BurinMobileCallbacks cb;
        memset(&cb, 0, sizeof(cb));
        cb.on_safe_area_changed = on_replay_safe_area;
        cb.on_keyboard_inset    = on_replay_keyboard;
        cb.on_touch             = on_replay_touch;
        cb.on_lifecycle         = on_replay_lifecycle;
        BurinAndroidSession *cs = burin_android_session_create(&cfg, &cb);
        BURIN_CHECK(cs != NULL);

        BurinActionDesc act;
        memset(&act, 0, sizeof(act));
        act.action_id  = 501U;
        act.enabled    = 1U;
        act.x          = 16.0f;
        act.y          = 80.0f;
        act.width      = 120.0f;
        act.height     = 44.0f;
        act.label_utf8 = "Confirm";
        BURIN_CHECK(burin_android_session_publish_actions(cs, &act, 1U) == 0);

        uint8_t custom[6 * 128];
        BurinSafeAreaInsets sa = { 48.0f, 0.0f, 24.0f, 0.0f };
        BurinTouchPoint tp;
        memset(&tp, 0, sizeof(tp));
        tp.touch_id = 1U; tp.surface_id = 1U; tp.phase = BURIN_TOUCH_PHASE_BEGAN; tp.is_primary = 1U;
        tp.logical_x = 40.0f; tp.logical_y = 90.0f; tp.pressure = 0.5f; tp.radius_px = 10.0f;
        BURIN_CHECK(burin_mobile_trace_encode_resize(1U, 412U, 915U, 2.625f, BURIN_ORIENTATION_PORTRAIT, custom + 0 * 128) == 0);
        BURIN_CHECK(burin_mobile_trace_encode_safe_area(2U, &sa, BURIN_ORIENTATION_PORTRAIT, 2.625f, custom + 1 * 128) == 0);
        BURIN_CHECK(burin_mobile_trace_encode_keyboard(3U, 280.0f, 1U, custom + 2 * 128) == 0);
        BURIN_CHECK(burin_mobile_trace_encode_touch(4U, &tp, custom + 3 * 128) == 0);
        BURIN_CHECK(burin_mobile_trace_encode_invoke(5U, 501U, 1U, 0, custom + 4 * 128) == 0); /* focus */
        BURIN_CHECK(burin_mobile_trace_encode_invoke(6U, 501U, 0U, 0, custom + 5 * 128) == 0); /* click */

        uint32_t c_cmds = 0U, c_ticks = 0U;
        uint64_t c_hash = 0ULL;
        BURIN_CHECK(burin_android_session_replay_command_log(cs, custom, sizeof(custom), &c_cmds, &c_ticks, &c_hash) == 0);
        BURIN_CHECK(c_cmds == 6U && c_ticks == 0U && c_hash != 0ULL);
        BURIN_CHECK(tracker.safe_area_calls == 1U && tracker.keyboard_calls == 1U && tracker.touch_calls == 1U);
        const BurinMobileRuntime *crt = burin_android_session_runtime_state(cs);
        BURIN_CHECK(crt->width == 412U && crt->height == 915U && crt->keyboard_visible == 1U && fabsf(crt->keyboard_inset_bottom - 280.0f) < 0.01f);
        BURIN_CHECK(burin_action_surface_focused_id(burin_android_session_action_surface(cs)) == 501U);
        BurinActionEvent aev;
        memset(&aev, 0, sizeof(aev));
        BURIN_CHECK(burin_android_session_poll_action(cs, &aev) == 1 && aev.action_id == 501U);

        /* NULL wire_bytes rejected even when len == 0; non-NULL len == 0 is a state-preserving no-op. */
        BURIN_CHECK(burin_android_session_replay_command_log(cs, NULL, 0U, NULL, NULL, NULL) == -1);
        uint32_t z_cmds = 99U, z_ticks = 99U;
        uint64_t z_hash = 0ULL;
        BURIN_CHECK(burin_android_session_replay_command_log(cs, custom, 0U, &z_cmds, &z_ticks, &z_hash) == 0);
        BURIN_CHECK(z_cmds == 0U && z_ticks == 0U && z_hash == c_hash && crt->width == 412U && crt->keyboard_visible == 1U);

        /* Corrupted frame leaves session untouched. */
        custom[2 * 128 + 10] ^= 0xFFU;
        BURIN_CHECK(burin_android_session_replay_command_log(cs, custom, sizeof(custom), NULL, NULL, NULL) == -2);
        BURIN_CHECK(burin_mobile_state_hash(burin_android_session_mobile(cs)) == c_hash && crt->width == 412U);

        /* Non-empty tick-only trace resets visible keyboard & safe area and notifies callbacks. */
        uint8_t tick_only[128];
        BURIN_CHECK(burin_mobile_trace_encode_tick(1U, 16666667ULL, tick_only) == 0);
        uint32_t t_cmds = 0U, t_ticks = 0U;
        BURIN_CHECK(burin_android_session_replay_command_log(cs, tick_only, sizeof(tick_only), &t_cmds, &t_ticks, NULL) == 0);
        BURIN_CHECK(t_cmds == 1U && t_ticks == 1U);
        BURIN_CHECK(crt->keyboard_visible == 0U && fabsf(crt->keyboard_inset_bottom) < 0.01f);
        BURIN_CHECK(tracker.keyboard_calls == 2U && tracker.safe_area_calls == 2U);

        BURIN_CHECK(test_ime_replay(cs, 1U, 1) == 0);
        BURIN_CHECK(test_ime_replay(cs, 1U, 0) == 0);
        BURIN_CHECK(test_ime_replay(cs, 12U, 1) == 0);
        BURIN_CHECK(test_ime_replay(cs, 12U, 0) == 0);
        burin_android_session_destroy(cs);
    }

    printf("Android host GPU/TTF tests PASSED\n");
    return 0;
}
