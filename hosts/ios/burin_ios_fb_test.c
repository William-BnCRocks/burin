#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "burin_ios_host.h"
#define BURIN_IOS_FB_TEST 1
static unsigned ios_image_raster_calls;
static const BurinImageAtlasHandle *ios_raster_images;
#define burin_rasterize_instances_bgra_premul_with_atlases(insts, count, glyphs, images, ...) \
    (++ios_image_raster_calls, ios_raster_images = (images),                                \
     burin_rasterize_instances_bgra_premul_with_atlases(insts, count, glyphs, images, __VA_ARGS__))
#include "burin_ios.m"
#undef burin_rasterize_instances_bgra_premul_with_atlases
#include "burin_ios_text_measure.m"

#define BURIN_CHECK(cond)                                                           \
    do {                                                                            \
        if (!(cond)) {                                                              \
            fprintf(stderr, "BURIN_CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            return 1;                                                               \
        }                                                                           \
    } while (0)

typedef struct {
    BurinInstance insts[2];
    int           saw_null_fb;
    int           calls;
} GpuTestCtx;

static void gpu_test_on_frame(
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
    GpuTestCtx *ctx = (GpuTestCtx *)user_data;
    ctx->calls++;
    if (out_rgba_or_bgra == NULL) {
        ctx->saw_null_fb = 1;
    }
    *out_instances      = ctx->insts;
    *out_instance_count = 2U;
}


static int32_t ios_test_measure_text_cb(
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
    int *mode = (int *)user_data;
    if (mode && *mode == 1) return -3;
    if (mode && *mode == 2) {
        *out_width_pt  = NAN;
        *out_height_pt = 42.0f;
        return 0;
    }
    float char_w = font_size_pt * (weight >= 2U ? 0.82f : 0.72f);
    float raw_w  = (float)text_len * char_w;
    float lines  = (max_width_pt > 0.0f) ? ceilf(raw_w / max_width_pt) : 1.0f;
    if (lines < 1.0f) lines = 1.0f;
    *out_width_pt  = (max_width_pt > 0.0f && raw_w > max_width_pt) ? max_width_pt : ceilf(raw_w);
    *out_height_pt = ceilf(lines * font_size_pt * 1.45f);
    return 0;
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

static int test_ime_replay(BurinIOSSession *s, uint32_t count, int with_callback) {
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
        f->header.checksum = burin_ios_crc32c_frame((const uint8_t *)f);
    }

    ImeTracker tracker = { .frames = frames, .count = count };
    BurinMobileCallbacks cb = {0};
    if (with_callback) cb.on_ime_commit = on_ime_commit;
    burin_ios_session_set_callbacks(s, &cb, &tracker);
    BurinMobileHandle *mobile = burin_ios_session_mobile(s);
    BURIN_CHECK(burin_mobile_reset_baseline(mobile) == 0);
    for (uint32_t i = 0; i < count; ++i) {
        const uint8_t *payload = frames[i].payload;
        burin_ios_session_set_ime_commit(s, payload + 29, payload[28]);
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
        BURIN_CHECK(burin_ios_session_replay_command_log(s, wire, bytes, &commands, &ticks, &hash) == 0);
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
        BURIN_CHECK(burin_ios_session_replay_command_log(s, mixed, sizeof(log), NULL, NULL, NULL) == -2);
        BURIN_CHECK(tracker.calls == 0U && burin_mobile_state_hash(mobile) == before);
        BURIN_CHECK(burin_ios_session_replay_command_log(
            s, mixed, sizeof(log) - sizeof(BurinFrame), NULL, NULL, NULL) == 0);
        BURIN_CHECK(tracker.calls == calls && !tracker.mismatch);
    }

    /* Even after overflow, a checksummed but malformed tail rejects the entire log. */
    BurinFrame *last = &frames[count];
    *last = frames[count - 1U];
    last->header.seq++;
    last->payload[29] = 0xFFU;
    last->header.checksum = burin_ios_crc32c_frame((const uint8_t *)last);
    tracker.calls = 0U;
    uint64_t before = burin_mobile_state_hash(mobile);
    BURIN_CHECK(burin_ios_session_replay_command_log(s, wire, bytes + sizeof(*last), NULL, NULL, NULL) == -2);
    BURIN_CHECK(tracker.calls == 0U && burin_mobile_state_hash(mobile) == before);
    burin_ios_session_set_callbacks(s, NULL, NULL);
    return 0;
}

typedef struct {
    BurinIOSSession *session;
    BurinInstance rect;
    unsigned calls;
    unsigned remaining;
    int clear;
} DemandTest;

static void demand_frame(void *user, uint32_t sid, uint32_t w, uint32_t h, float scale,
                         uint64_t dt, uint8_t *pixels, const BurinInstance **instances,
                         uint32_t *count) {
    (void)sid; (void)w; (void)h; (void)scale; (void)dt; (void)pixels;
    DemandTest *ctx = user;
    ctx->calls++;
    if (ctx->remaining) {
        ctx->rect.rect[0] += 2.0f;
        if (--ctx->remaining) burin_ios_session_request_frame(ctx->session);
    }
    *instances = ctx->clear ? NULL : &ctx->rect;
    *count = ctx->clear ? 0U : 1U;
}

static int test_on_demand(uint8_t gpu) {
    DemandTest ctx = {0};
    ctx.rect.rect[2] = ctx.rect.rect[3] = 16.0f;
    ctx.rect.fill_rgba[0] = ctx.rect.fill_rgba[3] = 1.0f;
    BurinMobileConfig cfg = {0};
    cfg.width = 96U;
    cfg.height = 64U;
    cfg.scale_factor = 1.0f;
    cfg.user_data = &ctx;
    cfg.render_mode = gpu ? BURIN_MOBILE_RENDER_GPU_INSTANCED : BURIN_MOBILE_RENDER_CPU_FB;
    BurinMobileCallbacks cb = {0};
    cb.on_frame = demand_frame;
    BurinIOSSession *s = ctx.session = burin_ios_session_create(&cfg, &cb);
    BURIN_CHECK(s && burin_ios_session_needs_frame(s));
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 1);
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 1 && ctx.calls == 2);
    ctx.remaining = 3;
    burin_ios_session_set_render_on_demand(s, 1);
    for (int i = 0; i < 3; i++) {
        BURIN_CHECK(burin_ios_session_needs_frame(s));
        BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 1);
        BURIN_CHECK(burin_ios_can_idle_after_present(s, 1) == (i == 2));
    }
    uint8_t settled[96 * 64 * 4];
    if (!gpu) memcpy(settled, s->rgba, sizeof(settled));
    for (int i = 0; i < 100; i++) {
        BURIN_CHECK(!burin_ios_session_needs_frame(s));
        BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 0);
    }
    uint32_t count = 0;
    BURIN_CHECK(ctx.calls == 5 && ctx.rect.rect[0] == 6.0f);
    BURIN_CHECK(burin_ios_session_instances(s, &count) == &ctx.rect && count == 1U);
    if (!gpu) BURIN_CHECK(memcmp(settled, s->rgba, sizeof(settled)) == 0);

    /* Empty frames must still present, including after transient backpressure. */
    ctx.clear = 1;
    burin_ios_session_request_frame(s);
    burin_ios_session_request_frame(s);
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 0 && ctx.calls == 6);
    BURIN_CHECK(!burin_ios_can_idle_after_present(s, 0));
    BURIN_CHECK(burin_ios_session_needs_frame(s));
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 0 && ctx.calls == 7);
    BURIN_CHECK(burin_ios_can_idle_after_present(s, 1));
    BURIN_CHECK(!burin_ios_session_needs_frame(s));
    if (!gpu) BURIN_CHECK(memcmp(settled, s->rgba, sizeof(settled)) != 0);
    ctx.clear = 0;

#define EXPECT_WAKE(event) do { \
    event; \
    BURIN_CHECK(burin_ios_session_needs_frame(s)); \
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 1); \
    BURIN_CHECK(!burin_ios_session_needs_frame(s)); \
} while (0)
    BurinTouchPoint point = {0};
    point.touch_id = 1;
    point.surface_id = s->rt.surface_id;
    EXPECT_WAKE(burin_ios_session_inject_touch(s, &point));
    EXPECT_WAKE(burin_ios_session_set_ime_preedit(s, (const uint8_t *)"a", 1, 1));
    EXPECT_WAKE(burin_ios_session_set_ime_commit(s, (const uint8_t *)"a", 1));
    EXPECT_WAKE(burin_ios_session_delete_committed_ime(s, 1, 1));
    EXPECT_WAKE(burin_ios_session_set_keyboard_inset(s, 20, 1));
    EXPECT_WAKE(burin_ios_session_set_safe_area_insets(s, 1, 2, 3, 4, 0, 1));
    EXPECT_WAKE(burin_ios_session_resize(s, 100, 72, 1, 0));
    EXPECT_WAKE(burin_ios_session_set_gpu_mode(s, !gpu));
    burin_ios_session_set_lifecycle(s, BURIN_MOBILE_LIFECYCLE_BACKGROUND);
    burin_ios_session_request_frame(s);
    burin_ios_session_set_lifecycle(s, BURIN_MOBILE_LIFECYCLE_LOW_MEMORY);
    BURIN_CHECK(!burin_ios_session_needs_frame(s));
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 0);
    EXPECT_WAKE(burin_ios_session_set_lifecycle(s, BURIN_MOBILE_LIFECYCLE_FOREGROUND));
#undef EXPECT_WAKE
    burin_ios_session_set_render_on_demand(s, 0);
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 1 && burin_ios_session_needs_frame(s));
    burin_ios_session_destroy(s);
    return 0;
}

static int test_present_completion(void) {
    BurinMobileConfig cfg = {.width = 64, .height = 64, .scale_factor = 1};
    BurinIOSSession *s = burin_ios_session_create(&cfg, NULL);
    BURIN_CHECK(s);
    burin_ios_session_set_render_on_demand(s, 1);
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) >= 0);
    BURIN_CHECK(!burin_ios_session_needs_frame(s));
    BurinIOSPresentState state = {0};
    burin_ios_present_bind(&state);
    uint64_t generation = state.generation;
    uint64_t old = ++state.submitted;
    uint64_t latest = ++state.submitted;
    /* Older failures must not wake a session with newer work in flight. */
    BURIN_CHECK(!burin_ios_present_complete(&state, generation, old, 1));
    BURIN_CHECK(!burin_ios_session_needs_frame(s) && !state.retries);
    for (unsigned i = 0; i < 3; ++i) {
        BURIN_CHECK(burin_ios_present_complete(&state, generation, latest, 1));
        burin_ios_session_request_frame(s);
        BURIN_CHECK(burin_ios_session_needs_frame(s) && state.retries == i + 1);
        BURIN_CHECK(burin_ios_session_step_frame(s, 1) >= 0);
        BURIN_CHECK(!burin_ios_session_needs_frame(s));
        latest = ++state.submitted;
    }
    /* Failed retry submissions eventually sleep instead of spinning forever. */
    BURIN_CHECK(!burin_ios_present_complete(&state, generation, latest, 1));
    BURIN_CHECK(!burin_ios_session_needs_frame(s));
    BURIN_CHECK(!burin_ios_present_complete(&state, generation, old, 0));
    BURIN_CHECK(state.retries == 3);
    /* A succeeds while newer B is pending. That real GPU recovery must reset
     * the exhausted budget so B's later failure can request another frame. */
    uint64_t a = ++state.submitted;
    uint64_t b = ++state.submitted;
    BURIN_CHECK(!burin_ios_present_complete(&state, generation, a, 0));
    BURIN_CHECK(!state.retries);
    BURIN_CHECK(burin_ios_present_complete(&state, generation, b, 1));
    BURIN_CHECK(state.retries == 1);
    /* Duplicate callbacks cannot grant another retry or reset its budget. */
    BURIN_CHECK(!burin_ios_present_complete(&state, generation, b, 1));
    BURIN_CHECK(!burin_ios_present_complete(&state, generation, a, 0));
    BURIN_CHECK(state.retries == 1);
    a = ++state.submitted;
    b = ++state.submitted;
    BURIN_CHECK(burin_ios_present_complete(&state, generation, b, 1));
    BURIN_CHECK(state.retries == 2);
    /* A success that arrives after a newer failure is stale. */
    BURIN_CHECK(!burin_ios_present_complete(&state, generation, a, 0));
    BURIN_CHECK(!burin_ios_present_complete(&state, generation, b + 1, 0));
    BURIN_CHECK(!burin_ios_present_complete(&state, generation + 1, b, 0));
    BURIN_CHECK(state.retries == 2);
    latest = ++state.submitted;
    BURIN_CHECK(!burin_ios_present_complete(&state, generation, latest, 0));
    BURIN_CHECK(!state.retries);
    /* Detach/rebind invalidates a queued completion even if ticket IDs repeat. */
    burin_ios_present_bind(&state);
    state.submitted = latest;
    BURIN_CHECK(!burin_ios_present_complete(&state, generation, latest, 1));
    BURIN_CHECK(!burin_ios_session_needs_frame(s) && !state.retries);
    BURIN_CHECK(burin_ios_present_complete(&state, state.generation, latest, 1));
    BURIN_CHECK(!burin_ios_present_complete(&state, generation, latest, 0));
    BURIN_CHECK(state.retries == 1);
    burin_ios_session_destroy(s);
    return 0;
}

static int test_clear_accessibility_focus_wakes_idle(void) {
    BurinMobileConfig cfg = {.width = 64, .height = 64, .scale_factor = 1};
    BurinIOSSession *s = burin_ios_session_create(&cfg, NULL);
    BURIN_CHECK(s);
    burin_ios_session_set_render_on_demand(s, 1);
    BurinActionDesc action = {0};
    action.action_id = 10;
    action.enabled = 1;
    action.width = action.height = 20;
    action.label_utf8 = "Save";
    BURIN_CHECK(burin_ios_session_publish_actions(s, &action, 1) == 0);
    uint64_t generation = burin_action_surface_generation(s->action_surface);
    BURIN_CHECK(burin_ios_a11y_focus(s, 10, generation) == 1);
    /* Model a settled on-demand view while retaining the published surface. */
    s->frame_requested = 0;
    BURIN_CHECK(!burin_ios_session_needs_frame(s));
    BURIN_CHECK(burin_ios_a11y_focus(s, 0, generation + 1) == 0);
    BURIN_CHECK(burin_action_surface_focused_id(s->action_surface) == 10);
    BURIN_CHECK(!burin_ios_session_needs_frame(s));
    BURIN_CHECK(burin_ios_a11y_focus(s, 999, generation) == 0);
    BURIN_CHECK(!burin_ios_session_needs_frame(s));
    BURIN_CHECK(burin_ios_a11y_focus(s, 0, generation) == 0);
    BURIN_CHECK(burin_action_surface_focused_id(s->action_surface) == 0);
    BURIN_CHECK(burin_ios_session_needs_frame(s));
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) >= 0);
    BURIN_CHECK(!burin_ios_session_needs_frame(s));
    burin_ios_session_destroy(s);
    return 0;
}

typedef struct {
    BurinInstance insts[2];
} IosImageCtx;

static void ios_image_on_frame(void *ud, uint32_t sid, uint32_t w, uint32_t h, float scale,
                               uint64_t dt, uint8_t *pixels, const BurinInstance **instances, uint32_t *count) {
    (void)sid; (void)w; (void)h; (void)scale; (void)dt; (void)pixels;
    IosImageCtx *ctx = ud;
    *instances = ctx->insts;
    *count = 2U;
}

static void ios_fill_texels(uint8_t *px, uint32_t count, uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    for (uint32_t i = 0; i < count; ++i) {
        px[i * 4U + 0U] = r;
        px[i * 4U + 1U] = g;
        px[i * 4U + 2U] = b;
        px[i * 4U + 3U] = a;
    }
}

static void ios_image_quad(BurinInstance *inst, float x, const BurinImageRegion *r) {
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

static int ios_bgra_at(const BurinIOSSession *s, uint32_t x, uint32_t y, uint8_t out[4]) {
    uint32_t w = 0U, h = 0U;
    size_t cap = 0U;
    const uint8_t *fb = burin_ios_session_framebuffer_bgra(s, &w, &h, &cap);
    size_t off = ((size_t)y * w + x) * 4U;
    if (!fb || x >= w || y >= h || off + 4U > cap) return -1;
    memcpy(out, fb + off, 4U);
    return 0;
}

/* Bilinear sampling of a uniform region may round one step either way. */
static int ios_near(const uint8_t a[4], const uint8_t b[4]) {
    for (int i = 0; i < 4; ++i)
        if (a[i] > b[i] + 1 || b[i] > a[i] + 1) return 0;
    return 1;
}

static int test_image_atlas_binding(void) {
    uint8_t red[4 * 4 * 4], blue[4 * 4 * 4], green[4 * 4 * 4];
    ios_fill_texels(red, 16U, 255U, 0U, 0U, 255U);
    ios_fill_texels(blue, 16U, 0U, 0U, 255U, 128U);
    ios_fill_texels(green, 16U, 0U, 255U, 0U, 255U);

    BurinImageAtlasHandle *a = burin_image_atlas_create();
    BurinImageAtlasHandle *b = burin_image_atlas_create();
    BURIN_CHECK(a != NULL && b != NULL);
    BurinImageRegion ra = {0}, rb = {0}, rg = {0}, again = {0};
    BURIN_CHECK(burin_image_atlas_upload_rgba(a, 4U, 4U, red, sizeof(red), &ra) == 0);
    BURIN_CHECK(burin_image_atlas_upload_rgba(a, 4U, 4U, blue, sizeof(blue), &rb) == 0);
    BURIN_CHECK(burin_image_atlas_upload_rgba(b, 4U, 4U, green, sizeof(green), &rg) == 0);
    BURIN_CHECK(rg.x == ra.x && rg.y == ra.y);

    /* 16x16 pt quads at 2x are 32x32 px over 4x4 texels; centers sample interior texels only. */
    IosImageCtx ctx;
    ios_image_quad(&ctx.insts[0], 8.0f, &ra);
    ios_image_quad(&ctx.insts[1], 32.0f, &rb);
    BurinMobileConfig cfg = {0};
    cfg.width        = 64U;
    cfg.height       = 32U;
    cfg.scale_factor = 2.0f;
    cfg.user_data    = &ctx;
    BurinMobileCallbacks cb = {0};
    cb.on_frame = ios_image_on_frame;
    BurinIOSSession *s = burin_ios_session_create(&cfg, &cb);
    BURIN_CHECK(s != NULL && burin_ios_session_is_gpu_mode(s) == 0U && s->fb_w == 128U && s->fb_h == 64U);
    BURIN_CHECK(burin_ios_session_set_image_atlas(NULL, a) == -1);

    uint8_t px[4], bg[4];
    const uint8_t clear[4] = { 23U, 19U, 17U, 255U };
    const uint8_t white[4] = { 255U, 255U, 255U, 255U };
    const uint8_t opaque_red[4] = { 0U, 0U, 255U, 255U };
    const uint8_t opaque_green[4] = { 0U, 255U, 0U, 255U };

    /* Unbound sessions keep the legacy path: image quads draw their white tint. */
    BURIN_CHECK(burin_ios_session_step_frame(s, 16666667ULL) == 2);
    BURIN_CHECK(ios_bgra_at(s, 32U, 32U, px) == 0 && memcmp(px, white, 4) == 0);

    BURIN_CHECK(burin_ios_session_set_image_atlas(s, a) == 0);
    BURIN_CHECK(burin_ios_session_step_frame(s, 16666667ULL) == 2);
    BURIN_CHECK(ios_bgra_at(s, 2U, 2U, bg) == 0 && memcmp(bg, clear, 4) == 0);
    BURIN_CHECK(ios_bgra_at(s, 32U, 32U, px) == 0 && ios_near(px, opaque_red));
    /* Straight alpha 128 blue composited over the opaque clear color, stored BGRA premultiplied. */
    BURIN_CHECK(ios_bgra_at(s, 80U, 32U, px) == 0);
    BURIN_CHECK(px[0] >= 130U && px[0] <= 150U && px[2] <= 12U && px[3] == 255U);

    /* Ring slots upload only on identity or generation change. */
    BurinIOSImageSlotKey slots[2];
    memset(slots, 0, sizeof(slots));
    const uint8_t *upx = NULL;
    uint32_t uw = 0U, uh = 0U, gen_a = 0U;
    BurinIOSImageSlotKey next = { 0U, 0U, 0U };
    const uint8_t *a_px = burin_image_atlas_pixels_rgba(a, NULL, NULL, &gen_a);
    BURIN_CHECK(burin_ios_image_slot_select(s, &slots[0], &upx, &uw, &uh, &next) == 1);
    BURIN_CHECK(upx == a_px && uw == BURIN_IMAGE_ATLAS_W && uh == BURIN_IMAGE_ATLAS_H && next.generation == gen_a);
    slots[0] = next;
    BURIN_CHECK(burin_ios_image_slot_select(s, &slots[0], &upx, &uw, &uh, &next) == 0);
    BURIN_CHECK(burin_ios_image_slot_select(s, &slots[1], &upx, &uw, &uh, &next) == 1);
    slots[1] = next;
    /* A bound atlas that cannot be selected is an error, never the unbound empty texture. */
    BURIN_CHECK(burin_ios_image_slot_select(s, NULL, &upx, &uw, &uh, &next) == -2);

    /* Same handle and generation rebound: a new identity for every slot. */
    BURIN_CHECK(burin_ios_session_set_image_atlas(s, a) == 0);
    BURIN_CHECK(burin_ios_image_slot_select(s, &slots[0], &upx, &uw, &uh, &next) == 1);
    BURIN_CHECK(next.generation == slots[0].generation && next.binding != slots[0].binding);
    slots[0] = next;
    slots[1] = next;

    /* Reset with unchanged instances: the next frame and both slots see it. */
    burin_image_atlas_reset(a);
    BURIN_CHECK(burin_ios_image_slot_select(s, &slots[0], &upx, &uw, &uh, &next) == 1);
    BURIN_CHECK(burin_ios_image_slot_select(s, &slots[1], &upx, &uw, &uh, &next) == 1);
    BURIN_CHECK(burin_ios_session_step_frame(s, 16666667ULL) == 2);
    BURIN_CHECK(ios_bgra_at(s, 32U, 32U, px) == 0 && memcmp(px, bg, 4) == 0);
    BURIN_CHECK(burin_image_atlas_upload_rgba(a, 4U, 4U, red, sizeof(red), &again) == 0);
    BURIN_CHECK(again.x == ra.x && again.y == ra.y);
    BURIN_CHECK(burin_ios_session_step_frame(s, 16666667ULL) == 2);
    BURIN_CHECK(ios_bgra_at(s, 32U, 32U, px) == 0 && ios_near(px, opaque_red));

    /* A different handle under identical instances, detected even against its own generation. */
    uint32_t gen_b = 0U;
    BURIN_CHECK(burin_image_atlas_pixels_rgba(b, NULL, NULL, &gen_b) != NULL);
    BURIN_CHECK(burin_ios_session_set_image_atlas(s, b) == 0);
    BURIN_CHECK(burin_ios_session_step_frame(s, 16666667ULL) == 2);
    BURIN_CHECK(ios_bgra_at(s, 32U, 32U, px) == 0 && ios_near(px, opaque_green));
    BurinIOSImageSlotKey stale = { slots[0].binding, gen_b, 1U };
    BURIN_CHECK(burin_ios_image_slot_select(s, &stale, &upx, &uw, &uh, &next) == 1);
    slots[0] = next;
    BURIN_CHECK(burin_ios_image_slot_select(s, &slots[0], &upx, &uw, &uh, &next) == 0);
    /* Texture reallocation, context loss or session replacement clears uploaded and re-uploads. */
    slots[0].uploaded = 0U;
    BURIN_CHECK(burin_ios_image_slot_select(s, &slots[0], &upx, &uw, &uh, &next) == 1);

    /* Unbind selects the empty texture; caller-owned atlases may then be destroyed. */
    BURIN_CHECK(burin_ios_session_set_image_atlas(s, NULL) == 0);
    BURIN_CHECK(burin_ios_image_slot_select(s, &slots[0], &upx, &uw, &uh, &next) == -1);
    burin_image_atlas_destroy(a);
    burin_image_atlas_destroy(b);
    BURIN_CHECK(burin_ios_session_step_frame(s, 16666667ULL) == 2);
    BURIN_CHECK(ios_bgra_at(s, 32U, 32U, px) == 0 && memcmp(px, white, 4) == 0);
    burin_ios_session_destroy(s);

    /* Re-initializing a session drops the borrowed atlas under a new identity. */
    BurinImageAtlasHandle *c = burin_image_atlas_create();
    BURIN_CHECK(c != NULL);
    BurinMobileConfig def_cfg = {0};
    def_cfg.width        = 64U;
    def_cfg.height       = 32U;
    def_cfg.scale_factor = 2.0f;
    BURIN_CHECK(burin_ios_host_init(&def_cfg, NULL) == 0);
    BURIN_CHECK(burin_ios_host_set_image_atlas(c) == 0);
    const uint32_t bound = g_ios_default_session.image_atlas_binding;
    BURIN_CHECK(burin_ios_host_init(&def_cfg, NULL) == 0);
    BURIN_CHECK(g_ios_default_session.image_atlas == NULL && g_ios_default_session.image_atlas_binding != bound);
    BURIN_CHECK(burin_ios_host_set_image_atlas(c) == 0);
    burin_ios_host_shutdown();
    BURIN_CHECK(g_ios_default_session.image_atlas == NULL);
    BURIN_CHECK(burin_image_atlas_upload_rgba(c, 4U, 4U, green, sizeof(green), &again) == 0);
    burin_image_atlas_destroy(c);
    return 0;
}

static int test_image_atlas_kernel(void) {
    uint8_t red[4 * 4 * 4];
    ios_fill_texels(red, 16U, 255U, 0U, 0U, 255U);
    BurinImageAtlasHandle *c = burin_image_atlas_create();
    BURIN_CHECK(c != NULL);
    BurinImageRegion rc = {0};
    BURIN_CHECK(burin_image_atlas_upload_rgba(c, 4U, 4U, red, sizeof(red), &rc) == 0);

    BurinMobileConfig cfg = {.width = 48U, .height = 32U, .scale_factor = 2.0f};
    BurinIOSSession *s = burin_ios_session_create(&cfg, NULL);
    BURIN_CHECK(s && !s->cb.on_frame && s->rgba && s->fb_w == 96U && s->fb_h == 64U);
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
    node.header.checksum = burin_ios_crc32c_frame((const uint8_t *)&node);
    BURIN_CHECK(burin_kernel_ingest(s->kernel, (const uint8_t *)&node) == 0);

    /* A bound kernel session rasterizes its own draw list through the image atlas,
     * pixel-identical to the kernel raster for non-image content. */
    static uint8_t oracle[96 * 64 * 4];
    BURIN_CHECK(burin_ios_session_set_image_atlas(s, c) == 0);
    ios_image_raster_calls = 0U;
    ios_raster_images = NULL;
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 1);
    BURIN_CHECK(ios_image_raster_calls == 1U && ios_raster_images == c);
    BURIN_CHECK(burin_kernel_rasterize_bgra_premul_with_atlas(s->kernel, s->atlas, oracle, 96U, 64U, 2.0f, 1.0f) != 0U);
    BURIN_CHECK(memcmp(s->rgba, oracle, sizeof(oracle)) == 0);

    BURIN_CHECK(burin_ios_session_set_image_atlas(s, NULL) == 0);
    ios_image_raster_calls = 0U;
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 1);
    BURIN_CHECK(ios_image_raster_calls == 0U && memcmp(s->rgba, oracle, sizeof(oracle)) == 0);

    /* Binding wakes a settled render-on-demand session exactly once. */
    burin_ios_session_set_render_on_demand(s, 1);
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 1 && !burin_ios_session_needs_frame(s));
    BURIN_CHECK(burin_ios_session_set_image_atlas(s, c) == 0 && burin_ios_session_needs_frame(s));
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 1 && !burin_ios_session_needs_frame(s));
    BURIN_CHECK(ios_raster_images == c);
    /* Backgrounded sessions stay asleep across a binding change. */
    burin_ios_session_set_lifecycle(s, BURIN_MOBILE_LIFECYCLE_BACKGROUND);
    BURIN_CHECK(burin_ios_session_set_image_atlas(s, NULL) == 0 && !burin_ios_session_needs_frame(s));
    BURIN_CHECK(burin_ios_session_step_frame(s, 1) == 0);

    /* Teardown with a live binding releases nothing the caller owns. */
    BURIN_CHECK(burin_ios_session_set_image_atlas(s, c) == 0);
    burin_ios_session_destroy(s);
    BURIN_CHECK(burin_image_atlas_upload_rgba(c, 2U, 2U, red, 16U, &rc) == 0);
    burin_image_atlas_destroy(c);
    return 0;
}

int main(void) {
    BURIN_CHECK(test_image_atlas_kernel() == 0);
    BURIN_CHECK(test_image_atlas_binding() == 0);
    BURIN_CHECK(test_clear_accessibility_focus_wakes_idle() == 0);
    BURIN_CHECK(test_present_completion() == 0);
    BURIN_CHECK(test_on_demand(0) == 0);
    BURIN_CHECK(test_on_demand(1) == 0);
    uint32_t pw = 0, ph = 0;
    size_t bytes = 0;

    /* Valid iPhone 16 Pro (393x852 @ 3x) fits comfortably */
    BURIN_CHECK(burin_ios_validate_framebuffer_budget(393, 852, 3.0f, &pw, &ph, &bytes) == 0);
    BURIN_CHECK(pw == 1179U && ph == 2556U);
    BURIN_CHECK(bytes == (size_t)1179U * (size_t)2556U * 4U);

    /* Exact 64 MiB boundary: 4096x4096 @ 1x = 67,108,864 bytes -> allowed */
    BURIN_CHECK(burin_ios_validate_framebuffer_budget(4096, 4096, 1.0f, &pw, &ph, &bytes) == 0);
    BURIN_CHECK(bytes == BURIN_IOS_MAX_FRAMEBUFFER_BYTES);

    /* Exact 8192 physical dimension boundary at integer scales (within 4096 logical cap) -> allowed */
    BURIN_CHECK(burin_ios_validate_framebuffer_budget(4096, 1, 2.0f, &pw, &ph, &bytes) == 0);
    BURIN_CHECK(pw == 8192U && ph == 2U);
    BURIN_CHECK(burin_ios_validate_framebuffer_budget(2048, 1, 4.0f, &pw, &ph, &bytes) == 0);
    BURIN_CHECK(pw == 8192U && ph == 4U);

    /* Just over 64 MiB: 4097x4096 @ 1x -> rejected */
    BURIN_CHECK(burin_ios_validate_framebuffer_budget(4097, 4096, 1.0f, &pw, &ph, &bytes) == -1);

    /* Scaled physical dimension over BURIN_IOS_MAX_PHYSICAL_DIM (8192): 3000 @ 3x = 9000 -> rejected */
    BURIN_CHECK(burin_ios_validate_framebuffer_budget(3000, 100, 3.0f, &pw, &ph, &bytes) == -1);

    /* Non-finite / out-of-range scale -> rejected */
    BURIN_CHECK(burin_ios_validate_framebuffer_budget(393, 852, NAN, &pw, &ph, &bytes) == -1);
    BURIN_CHECK(burin_ios_validate_framebuffer_budget(393, 852, INFINITY, &pw, &ph, &bytes) == -1);
    BURIN_CHECK(burin_ios_validate_framebuffer_budget(393, 852, 5.0f, &pw, &ph, &bytes) == -1);
    BURIN_CHECK(burin_ios_validate_framebuffer_budget(0, 852, 2.0f, &pw, &ph, &bytes) == -1);

    /* Session create rejects over-budget initial config cleanly */
    BurinMobileConfig bad_cfg = {0};
    bad_cfg.width = 4096;
    bad_cfg.height = 4096;
    bad_cfg.scale_factor = 3.0f;
    BURIN_CHECK(burin_ios_session_create(&bad_cfg, NULL) == NULL);

    /* Valid session preserves previous usable surface when an over-budget resize is rejected */
    BurinMobileConfig ok_cfg = {0};
    ok_cfg.width = 390;
    ok_cfg.height = 844;
    ok_cfg.scale_factor = 2.0f;
    BurinIOSSession *s = burin_ios_session_create(&ok_cfg, NULL);
    BURIN_CHECK(s != NULL);

    uint32_t fb_w = 0, fb_h = 0;
    size_t fb_cap = 0;
    const uint8_t *orig_fb = burin_ios_session_framebuffer_bgra(s, &fb_w, &fb_h, &fb_cap);
    BURIN_CHECK(orig_fb != NULL && fb_w == 780U && fb_h == 1688U && fb_cap == (size_t)780U * (size_t)1688U * 4U);

    /* Reject oversized resize (5000x5000 @ 2x) */
    BURIN_CHECK(burin_ios_session_resize(s, 5000, 5000, 2.0f, BURIN_ORIENTATION_PORTRAIT) == -1);

    /* Previous surface and runtime dimensions remain completely intact and usable */
    uint32_t after_w = 0, after_h = 0;
    size_t after_cap = 0;
    const uint8_t *after_fb = burin_ios_session_framebuffer_bgra(s, &after_w, &after_h, &after_cap);
    BURIN_CHECK(after_fb == orig_fb && after_w == 780U && after_h == 1688U && after_cap == fb_cap);
    const BurinMobileRuntime *rt = burin_ios_session_runtime_state(s);
    BURIN_CHECK(rt != NULL && rt->width == 390U && rt->height == 844U);
    BURIN_CHECK(burin_ios_session_step_frame(s, 16666667ULL) == 0);

    burin_ios_session_destroy(s);

    /* Budget clamping keeps over-budget Metal views within 64 MiB and 8192px physical bounds */
    {
        uint32_t cw = 0, ch = 0;
        float cscale = 0.0f;
        burin_ios_clamp_view_budget(3008, 1692, 2.0f, &cw, &ch, &cscale);
        BURIN_CHECK(burin_ios_validate_framebuffer_budget(cw, ch, cscale, &pw, &ph, &bytes) == 0);
        BURIN_CHECK(bytes <= BURIN_IOS_MAX_FRAMEBUFFER_BYTES && pw <= BURIN_IOS_MAX_PHYSICAL_DIM && ph <= BURIN_IOS_MAX_PHYSICAL_DIM);

        burin_ios_clamp_view_budget(6016, 3384, 1.0f, &cw, &ch, &cscale);
        BURIN_CHECK(burin_ios_validate_framebuffer_budget(cw, ch, cscale, &pw, &ph, &bytes) == 0);
        BURIN_CHECK(bytes <= BURIN_IOS_MAX_FRAMEBUFFER_BYTES && pw <= BURIN_IOS_MAX_PHYSICAL_DIM && ph <= BURIN_IOS_MAX_PHYSICAL_DIM);

        burin_ios_clamp_view_budget(16384, 16384, 3.0f, &cw, &ch, &cscale);
        BURIN_CHECK(burin_ios_validate_framebuffer_budget(cw, ch, cscale, &pw, &ph, &bytes) == 0);
        BURIN_CHECK(bytes <= BURIN_IOS_MAX_FRAMEBUFFER_BYTES && pw <= BURIN_IOS_MAX_PHYSICAL_DIM && ph <= BURIN_IOS_MAX_PHYSICAL_DIM);
    }

    /* Default singleton session preserves active state and callbacks when re-init is called with over-budget config */
    {
        int sentinel = 42;
        BurinMobileCallbacks dummy_cb = {0};
        ok_cfg.user_data = &sentinel;
        BURIN_CHECK(burin_ios_host_init(&ok_cfg, &dummy_cb) == 0);
        BURIN_CHECK(g_ios_has_default_cb == 1U && g_ios_default_user_data == &sentinel);
        BURIN_CHECK(burin_ios_host_init(&bad_cfg, NULL) == -1);
        BURIN_CHECK(g_ios_has_default_cb == 1U && g_ios_default_user_data == &sentinel);
        const BurinMobileRuntime *def_rt = burin_ios_host_runtime_state();
        BURIN_CHECK(def_rt != NULL && def_rt->width == 390U && def_rt->height == 844U);
        burin_ios_host_shutdown();
    }

    /* Tier 3 GPU instanced mode: zero CPU framebuffer allocation at iPhone 17 Pro 390x844 @ 3x */
    {
        GpuTestCtx ctx;
        memset(&ctx, 0, sizeof(ctx));
        ctx.insts[0].rect[0] = 16.0f;
        ctx.insts[0].rect[1] = 64.0f;
        ctx.insts[0].rect[2] = 358.0f;
        ctx.insts[0].rect[3] = 48.0f;
        ctx.insts[0].fill_rgba[0] = 0.2f;
        ctx.insts[0].fill_rgba[1] = 0.5f;
        ctx.insts[0].fill_rgba[2] = 0.9f;
        ctx.insts[0].fill_rgba[3] = 1.0f;
        ctx.insts[1] = ctx.insts[0];

        BurinMobileConfig gpu_cfg = {0};
        gpu_cfg.width        = 390;
        gpu_cfg.height       = 844;
        gpu_cfg.scale_factor = 3.0f;
        gpu_cfg.render_mode  = (uint8_t)BURIN_MOBILE_RENDER_GPU_INSTANCED;
        gpu_cfg.user_data    = &ctx;

        BurinMobileCallbacks gpu_cb = {0};
        gpu_cb.on_frame = gpu_test_on_frame;

        BurinIOSSession *gs = burin_ios_session_create(&gpu_cfg, &gpu_cb);
        BURIN_CHECK(gs != NULL);
        BURIN_CHECK(burin_ios_session_is_gpu_mode(gs) == 1U);

        /* Zero CPU framebuffer bytes allocated in GPU instanced mode! */
        uint32_t gw = 0, gh = 0;
        size_t gcap = 999U;
        BURIN_CHECK(burin_ios_session_framebuffer_bgra(gs, &gw, &gh, &gcap) == NULL);
        BURIN_CHECK(gcap == 0U && gw == 0U && gh == 0U && gs->fb_w == 1170U && gs->fb_h == 2532U);

        /* Resize and safe-area scale updates in GPU mode keep CPU framebuffer at 0 bytes */
        BURIN_CHECK(burin_ios_session_resize(gs, 430, 932, 3.0f, BURIN_ORIENTATION_PORTRAIT) == 0);
        BURIN_CHECK(burin_ios_session_framebuffer_bgra(gs, &gw, &gh, &gcap) == NULL);
        BURIN_CHECK(gcap == 0U && gw == 0U && gh == 0U && gs->fb_w == 1290U && gs->fb_h == 2796U);
        burin_ios_session_set_safe_area_insets(gs, 59.0f, 0.0f, 34.0f, 0.0f, BURIN_ORIENTATION_PORTRAIT, 2.0f);
        BURIN_CHECK(burin_ios_session_framebuffer_bgra(gs, &gw, &gh, &gcap) == NULL && gcap == 0U);
        BURIN_CHECK(gs->fb_w == 860U && gs->fb_h == 1864U);
        burin_ios_session_set_safe_area_insets(gs, 59.0f, 0.0f, 34.0f, 0.0f, BURIN_ORIENTATION_PORTRAIT, 3.0f);
        BURIN_CHECK(burin_ios_session_framebuffer_bgra(gs, &gw, &gh, &gcap) == NULL && gcap == 0U);
        BURIN_CHECK(gs->fb_w == 1290U && gs->fb_h == 2796U);

        /* Stepping frame passes NULL CPU fb and retains GPU instance stream */
        BURIN_CHECK(burin_ios_session_step_frame(gs, 8333333ULL) == 2);
        BURIN_CHECK(ctx.calls == 1 && ctx.saw_null_fb == 1);
        uint32_t icount = 0U;
        const BurinInstance *insts = burin_ios_session_instances(gs, &icount);
        BURIN_CHECK(insts == ctx.insts && icount == 2U);

        /* Atlas readout + generation tracking + TTF slice validation */
        BurinAtlasHandle *atlas = burin_ios_session_atlas(gs);
        BURIN_CHECK(atlas != NULL);
        uint32_t aw = 0, ah = 0, agen0 = 0, agen1 = 0;
        const uint8_t *apx = burin_atlas_pixels_r8(atlas, &aw, &ah, &agen0);
        BURIN_CHECK(apx != NULL && aw == 1024U && ah == 1024U && agen0 > 0U);

        BurinInstance glyphs[64];
        uint32_t gcount = 0U;
        const char *sample = "Hello \xE2\x80\x94 Tier 3";
        BURIN_CHECK(burin_atlas_emit_text(
            atlas, glyphs, 64U, &gcount, (const uint8_t *)sample, (uint32_t)strlen(sample),
            12.0f, 20.0f, 16U, BURIN_FONT_REGULAR, 1.0f, 1.0f, 1.0f, 1.0f) == 0);
        BURIN_CHECK(gcount > 0U);
        BURIN_CHECK(burin_atlas_pixels_r8(atlas, NULL, NULL, &agen1) == apx && agen1 != agen0);

        const uint8_t bad_ttf[4] = { 0xDE, 0xAD, 0xBE, 0xEF };
        BURIN_CHECK(burin_ios_session_load_ttf(gs, BURIN_FONT_REGULAR, bad_ttf, sizeof(bad_ttf)) == -3);
        BURIN_CHECK(burin_ios_session_load_ttf(gs, BURIN_FONT_REGULAR, NULL, 0U) == -1);

        /* Toggle back to CPU fallback and back to GPU instanced cleanly */
        BURIN_CHECK(burin_ios_session_set_gpu_mode(gs, 0U) == 0);
        BURIN_CHECK(burin_ios_session_is_gpu_mode(gs) == 0U);
        BURIN_CHECK(burin_ios_session_framebuffer_bgra(gs, &gw, &gh, &gcap) != NULL && gcap > 0U);
        BURIN_CHECK(burin_ios_session_set_gpu_mode(gs, 1U) == 0);
        BURIN_CHECK(burin_ios_session_is_gpu_mode(gs) == 1U);
        BURIN_CHECK(burin_ios_session_framebuffer_bgra(gs, &gw, &gh, &gcap) == NULL && gcap == 0U);

        /* Embedded Metal uber-shader export sanity */
        uint32_t mlen = 0U;
        const uint8_t *msrc = burin_shader_metal_uber(&mlen);
        BURIN_CHECK(msrc != NULL && mlen > 1024U && msrc[mlen] == 0U);
        BURIN_CHECK(strstr((const char *)msrc, "vs_main") != NULL);
        BURIN_CHECK(strstr((const char *)msrc, "fs_main") != NULL);

        burin_ios_session_destroy(gs);
    }

    /* Unzeroed/legacy render_mode defaults safely to CPU FB mode */
    {
        BurinMobileConfig legacy_cfg = {0};
        legacy_cfg.width        = 390;
        legacy_cfg.height       = 844;
        legacy_cfg.scale_factor = 2.0f;
        legacy_cfg.render_mode  = 99U;
        BurinIOSSession *ls = burin_ios_session_create(&legacy_cfg, NULL);
        BURIN_CHECK(ls != NULL);
        BURIN_CHECK(burin_ios_session_is_gpu_mode(ls) == 0U);
        burin_ios_session_destroy(ls);
    }

    /* Native text measurement callback contract & deterministic fallback */
    {
        BurinMobileHandle *mh = burin_mobile_create(393, 852, 3.0f);
        BURIN_CHECK(mh != NULL);

        const char *copy = "Multi-line Tier 1 card text measured across compact and tablet widths";
        float def_w = 0.0f, def_h = 0.0f;
        BURIN_CHECK(burin_mobile_measure_text(
            mh, (const uint8_t *)copy, (uint32_t)strlen(copy), 180.0f, 15.0f, 2U, &def_w, &def_h) == 0);
        BURIN_CHECK(def_w > 0.0f && def_w <= 180.0f && def_h > 30.0f);

        int mode = 0;
        BURIN_CHECK(burin_mobile_set_text_measurer(mh, ios_test_measure_text_cb, &mode) == 0);
        float cb_w = 0.0f, cb_h = 0.0f;
        BURIN_CHECK(burin_mobile_measure_text(
            mh, (const uint8_t *)copy, (uint32_t)strlen(copy), 180.0f, 15.0f, 2U, &cb_w, &cb_h) == 0);
        BURIN_CHECK(cb_h > def_h);

        mode = 1;
        float fb_w = 0.0f, fb_h = 0.0f;
        BURIN_CHECK(burin_mobile_measure_text(
            mh, (const uint8_t *)copy, (uint32_t)strlen(copy), 180.0f, 15.0f, 2U, &fb_w, &fb_h) == 0);
        BURIN_CHECK(fabsf(fb_w - def_w) < 0.01f && fabsf(fb_h - def_h) < 0.01f);

        mode = 2;
        BURIN_CHECK(burin_mobile_measure_text(
            mh, (const uint8_t *)copy, (uint32_t)strlen(copy), 180.0f, 15.0f, 2U, &fb_w, &fb_h) == 0);
        BURIN_CHECK(fabsf(fb_w - def_w) < 0.01f && fabsf(fb_h - def_h) < 0.01f);

        BURIN_CHECK(burin_ios_register_coretext_measurer(mh) == 0);
        BURIN_CHECK(burin_mobile_measure_text(
            mh, (const uint8_t *)copy, (uint32_t)strlen(copy), 180.0f, 15.0f, 2U, &fb_w, &fb_h) == 0);
        BURIN_CHECK(fabsf(fb_w - def_w) < 0.01f && fabsf(fb_h - def_h) < 0.01f);

        BURIN_CHECK(burin_mobile_set_text_measurer(mh, NULL, NULL) == 0);
        burin_mobile_destroy(mh);

        /* Session-typed CoreText registration bridges cleanly to session->mobile */
        BurinMobileConfig tm_cfg = {0};
        tm_cfg.width = 393;
        tm_cfg.height = 852;
        tm_cfg.scale_factor = 3.0f;
        BurinIOSSession *ts = burin_ios_session_create(&tm_cfg, NULL);
        BURIN_CHECK(ts != NULL && burin_ios_session_mobile(ts) != NULL);
        BURIN_CHECK(burin_ios_session_register_coretext_measurer(ts) == 0);
        BURIN_CHECK(burin_mobile_measure_text(
            burin_ios_session_mobile(ts), (const uint8_t *)copy, (uint32_t)strlen(copy), 180.0f, 15.0f, 2U, &fb_w, &fb_h) == 0);
        BURIN_CHECK(fabsf(fb_w - def_w) < 0.01f && fabsf(fb_h - def_h) < 0.01f);
        burin_ios_session_destroy(ts);
    }

    /* iOS UIAccessibilityContainer projection & ActionSurface contract tests */
    {
        char id_buf[32];
        BURIN_CHECK(burin_ios_a11y_format_identifier(42U, id_buf, sizeof(id_buf)) == 13);
        BURIN_CHECK(strcmp(id_buf, "burin.node.42") == 0);
        BURIN_CHECK(burin_ios_a11y_format_identifier(0U, id_buf, sizeof(id_buf)) == -1);
        BURIN_CHECK(burin_ios_a11y_format_identifier(42U, id_buf, 8U) == -1);

        BurinActionItem item;
        memset(&item, 0, sizeof(item));
        item.action_id = 42U;
        item.enabled   = 1U;
        item.checked   = 1U;
        item.x         = 20.0f;
        item.y         = 40.0f;
        item.width     = 100.0f;
        item.height    = 44.0f;

        BURIN_CHECK(burin_ios_a11y_trait_flags(&item) ==
                    (BURIN_IOS_A11Y_TRAIT_BUTTON | BURIN_IOS_A11Y_TRAIT_SELECTED));
        item.enabled = 0U;
        item.checked = 0U;
        BURIN_CHECK(burin_ios_a11y_trait_flags(&item) ==
                    (BURIN_IOS_A11Y_TRAIT_BUTTON | BURIN_IOS_A11Y_TRAIT_NOT_ENABLED));

        float px = 0.0f, py = 0.0f, pw2 = 0.0f, ph2 = 0.0f;
        BURIN_CHECK(burin_ios_a11y_project_rect(&item, 400U, 800U, 400.0f, 800.0f, &px, &py, &pw2, &ph2) == 0);
        BURIN_CHECK(fabsf(px - 20.0f) < 0.01f && fabsf(py - 40.0f) < 0.01f &&
                    fabsf(pw2 - 100.0f) < 0.01f && fabsf(ph2 - 44.0f) < 0.01f);

        /* Clamped at right edge and rejected when off-screen or non-finite */
        item.x = 350.0f;
        item.width = 100.0f;
        BURIN_CHECK(burin_ios_a11y_project_rect(&item, 400U, 800U, 400.0f, 800.0f, &px, &py, &pw2, &ph2) == 0);
        BURIN_CHECK(fabsf(px - 350.0f) < 0.01f && fabsf(pw2 - 50.0f) < 0.01f);

        item.x = 500.0f;
        BURIN_CHECK(burin_ios_a11y_project_rect(&item, 400U, 800U, 400.0f, 800.0f, &px, &py, &pw2, &ph2) == -1);
        item.x = NAN;
        BURIN_CHECK(burin_ios_a11y_project_rect(&item, 400U, 800U, 400.0f, 800.0f, &px, &py, &pw2, &ph2) == -1);

        BurinMobileConfig a11y_cfg = {0};
        a11y_cfg.width        = 393;
        a11y_cfg.height       = 852;
        a11y_cfg.scale_factor = 3.0f;
        BurinIOSSession *as = burin_ios_session_create(&a11y_cfg, NULL);
        BURIN_CHECK(as != NULL);
        BurinActionSurfaceHandle *surf = burin_ios_session_action_surface(as);
        BURIN_CHECK(surf != NULL);

        const char *lbl_save = "Save";
        const char *lbl_dis  = "Disabled";
        BurinActionDesc actions[2];
        memset(actions, 0, sizeof(actions));
        actions[0].action_id  = 10U;
        actions[0].enabled    = 1U;
        actions[0].checked    = 0U;
        actions[0].x          = 16.0f;
        actions[0].y          = 80.0f;
        actions[0].width      = 120.0f;
        actions[0].height     = 44.0f;
        actions[0].label_utf8 = lbl_save;

        actions[1].action_id  = 11U;
        actions[1].enabled    = 0U;
        actions[1].checked    = 0U;
        actions[1].x          = 16.0f;
        actions[1].y          = 140.0f;
        actions[1].width      = 120.0f;
        actions[1].height     = 44.0f;
        actions[1].label_utf8 = lbl_dis;

        BURIN_CHECK(burin_ios_session_publish_actions(as, actions, 2U) == 0);
        uint64_t gen1 = burin_action_surface_generation(surf);
        BURIN_CHECK(gen1 > 0ULL && burin_action_surface_count(surf) == 2U);

        /* Valid focus & activate on enabled node (focus must not churn content hash) */
        uint64_t hash_before_focus = burin_ios_a11y_content_hash(as);
        BURIN_CHECK(burin_ios_a11y_focus(as, 10U, gen1) == 1);
        BURIN_CHECK(burin_ios_a11y_content_hash(as) == hash_before_focus);
        BURIN_CHECK(burin_action_surface_focused_id(surf) == 10U);
        BURIN_CHECK(burin_ios_a11y_activate(as, 10U, gen1) == 1);
        BurinActionEvent ev;
        memset(&ev, 0, sizeof(ev));
        BURIN_CHECK(burin_ios_session_poll_action(as, &ev) == 1);
        BURIN_CHECK(ev.action_id == 10U && ev.source == 2U);

        /* Disabled item and stale generation are rejected */
        BURIN_CHECK(burin_ios_a11y_activate(as, 11U, gen1) == 0);
        BURIN_CHECK(burin_ios_a11y_activate(as, 10U, gen1 + 99ULL) == 0);
        BURIN_CHECK(burin_ios_a11y_focus(as, 10U, gen1 + 99ULL) == 0);

        /* Non-structural metadata/rect/logical-resize changes update content hash without bumping generation */
        uint64_t hash1 = burin_ios_a11y_content_hash(as);
        BURIN_CHECK(hash1 != 0ULL);
        actions[0].label_utf8 = "Saved";
        BURIN_CHECK(burin_ios_session_publish_actions(as, actions, 2U) == 0);
        BURIN_CHECK(burin_action_surface_generation(surf) == gen1);
        uint64_t hash2 = burin_ios_a11y_content_hash(as);
        BURIN_CHECK(hash2 != hash1);

        actions[0].checked = 1U;
        BURIN_CHECK(burin_ios_session_publish_actions(as, actions, 2U) == 0);
        BURIN_CHECK(burin_action_surface_generation(surf) == gen1);
        uint64_t hash3 = burin_ios_a11y_content_hash(as);
        BURIN_CHECK(hash3 != hash2);

        actions[0].x = 40.0f;
        BURIN_CHECK(burin_ios_session_publish_actions(as, actions, 2U) == 0);
        BURIN_CHECK(burin_action_surface_generation(surf) == gen1);
        uint64_t hash4 = burin_ios_a11y_content_hash(as);
        BURIN_CHECK(hash4 != hash3);

        BURIN_CHECK(burin_ios_session_resize(as, 430U, 932U, 3.0f, BURIN_ORIENTATION_PORTRAIT) == 0);
        uint64_t hash5 = burin_ios_a11y_content_hash(as);
        BURIN_CHECK(hash5 != hash4);

        /* Command generation stays valid across metadata-only updates */
        BURIN_CHECK(burin_ios_a11y_activate(as, 10U, gen1) == 1);
        BURIN_CHECK(burin_ios_session_poll_action(as, &ev) == 1 && ev.action_id == 10U);

        burin_ios_session_destroy(as);
    }

    {
        /* Unified CommandLog trace replay & harvested OS reality fixture parity on iOS host session */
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
            BurinIOSSession *rs = burin_ios_session_create(&cfg, NULL);
            BURIN_CHECK(rs != NULL);

            uint32_t ios_cmds = 0U, ios_ticks = 0U;
            uint64_t ios_hash = 0ULL;
            BURIN_CHECK(burin_ios_session_replay_command_log(rs, wire, written, &ios_cmds, &ios_ticks, &ios_hash) == 0);
            BURIN_CHECK(ios_cmds > 0U && ios_hash != 0ULL);

            BurinMobileHandle *ref = burin_mobile_create(390U, 844U, 3.0f);
            BURIN_CHECK(ref != NULL);
            uint32_t ref_cmds = 0U, ref_ticks = 0U;
            uint64_t ref_hash = 0ULL;
            BURIN_CHECK(burin_mobile_trace_replay_bytes(ref, wire, written, &ref_cmds, &ref_ticks, &ref_hash) == 0);
            BURIN_CHECK(ios_cmds == ref_cmds && ios_ticks == ref_ticks && ios_hash == ref_hash);

            /* Verify iOS runtime state & scaled framebuffer synchronized with final fixture geometry. */
            const BurinMobileRuntime *rt = burin_ios_session_runtime_state(rs);
            BURIN_CHECK(rt != NULL);
            uint32_t fb_w = 0U, fb_h = 0U;
            size_t fb_cap = 0U;
            const uint8_t *fb = burin_ios_session_framebuffer_bgra(rs, &fb_w, &fb_h, &fb_cap);
            BURIN_CHECK(fb != NULL);
            if (fid == (uint8_t)BURIN_REALITY_IPHONE_SE_KEYBOARD_SPRING) {
                BURIN_CHECK(rt->width == 375U && rt->height == 667U && fabsf(rt->scale_factor - 2.0f) < 0.01f);
                BURIN_CHECK(fb_w == 750U && fb_h == 1334U);
            } else if (fid == (uint8_t)BURIN_REALITY_IPHONE_PRO_DYNAMIC_ISLAND_ROTATE) {
                BURIN_CHECK(rt->width == 852U && rt->height == 393U && rt->orientation == BURIN_ORIENTATION_LANDSCAPE_LEFT);
                BURIN_CHECK(fb_w == 2556U && fb_h == 1179U);
            } else if (fid == (uint8_t)BURIN_REALITY_IPAD_SPLIT_VIEW_IME) {
                BURIN_CHECK(rt->width == 320U && rt->height == 1024U);
                BURIN_CHECK(fb_w == 640U && fb_h == 2048U);
            } else if (fid == (uint8_t)BURIN_REALITY_ANDROID_GESTURE_NAV_FOLDABLE) {
                BURIN_CHECK(rt->width == 717U && rt->height == 841U && rt->lifecycle_state == BURIN_MOBILE_LIFECYCLE_FOREGROUND);
            }

            burin_mobile_destroy(ref);
            burin_ios_session_destroy(rs);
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
        BurinIOSSession *cs = burin_ios_session_create(&cfg, &cb);
        BURIN_CHECK(cs != NULL);

        BurinActionDesc act;
        memset(&act, 0, sizeof(act));
        act.action_id  = 601U;
        act.enabled    = 1U;
        act.x          = 16.0f;
        act.y          = 80.0f;
        act.width      = 120.0f;
        act.height     = 44.0f;
        act.label_utf8 = "Continue";
        BURIN_CHECK(burin_ios_session_publish_actions(cs, &act, 1U) == 0);

        uint8_t custom[6 * 128];
        BurinSafeAreaInsets sa = { 59.0f, 0.0f, 34.0f, 0.0f };
        BurinTouchPoint tp;
        memset(&tp, 0, sizeof(tp));
        tp.touch_id = 1U; tp.surface_id = 1U; tp.phase = BURIN_TOUCH_PHASE_BEGAN; tp.is_primary = 1U;
        tp.logical_x = 40.0f; tp.logical_y = 90.0f; tp.pressure = 0.5f; tp.radius_px = 10.0f;
        BURIN_CHECK(burin_mobile_trace_encode_resize(1U, 393U, 852U, 3.0f, BURIN_ORIENTATION_PORTRAIT, custom + 0 * 128) == 0);
        BURIN_CHECK(burin_mobile_trace_encode_safe_area(2U, &sa, BURIN_ORIENTATION_PORTRAIT, 3.0f, custom + 1 * 128) == 0);
        BURIN_CHECK(burin_mobile_trace_encode_keyboard(3U, 336.0f, 1U, custom + 2 * 128) == 0);
        BURIN_CHECK(burin_mobile_trace_encode_touch(4U, &tp, custom + 3 * 128) == 0);
        BURIN_CHECK(burin_mobile_trace_encode_invoke(5U, 601U, 1U, 0, custom + 4 * 128) == 0); /* focus */
        BURIN_CHECK(burin_mobile_trace_encode_invoke(6U, 601U, 0U, 0, custom + 5 * 128) == 0); /* click */

        uint32_t c_cmds = 0U, c_ticks = 0U;
        uint64_t c_hash = 0ULL;
        BURIN_CHECK(burin_ios_session_replay_command_log(cs, custom, sizeof(custom), &c_cmds, &c_ticks, &c_hash) == 0);
        BURIN_CHECK(c_cmds == 6U && c_ticks == 0U && c_hash != 0ULL);
        BURIN_CHECK(tracker.safe_area_calls == 1U && tracker.keyboard_calls == 1U && tracker.touch_calls == 1U);
        const BurinMobileRuntime *crt = burin_ios_session_runtime_state(cs);
        BURIN_CHECK(crt->width == 393U && crt->height == 852U && crt->keyboard_visible == 1U && fabsf(crt->keyboard_inset_bottom - 336.0f) < 0.01f);
        BURIN_CHECK(burin_action_surface_focused_id(burin_ios_session_action_surface(cs)) == 601U);
        BurinActionEvent aev;
        memset(&aev, 0, sizeof(aev));
        BURIN_CHECK(burin_ios_session_poll_action(cs, &aev) == 1 && aev.action_id == 601U);

        /* NULL wire_bytes rejected even when len == 0; non-NULL len == 0 is a state-preserving no-op. */
        BURIN_CHECK(burin_ios_session_replay_command_log(cs, NULL, 0U, NULL, NULL, NULL) == -1);
        uint32_t z_cmds = 99U, z_ticks = 99U;
        uint64_t z_hash = 0ULL;
        BURIN_CHECK(burin_ios_session_replay_command_log(cs, custom, 0U, &z_cmds, &z_ticks, &z_hash) == 0);
        BURIN_CHECK(z_cmds == 0U && z_ticks == 0U && z_hash == c_hash && crt->width == 393U && crt->keyboard_visible == 1U);

        /* Corrupted frame leaves session untouched. */
        custom[2 * 128 + 10] ^= 0xFFU;
        BURIN_CHECK(burin_ios_session_replay_command_log(cs, custom, sizeof(custom), NULL, NULL, NULL) == -2);
        BURIN_CHECK(burin_mobile_state_hash(burin_ios_session_mobile(cs)) == c_hash && crt->width == 393U);

        /* Non-empty tick-only trace resets visible keyboard & safe area and notifies callbacks. */
        uint8_t tick_only[128];
        BURIN_CHECK(burin_mobile_trace_encode_tick(1U, 16666667ULL, tick_only) == 0);
        uint32_t t_cmds = 0U, t_ticks = 0U;
        BURIN_CHECK(burin_ios_session_replay_command_log(cs, tick_only, sizeof(tick_only), &t_cmds, &t_ticks, NULL) == 0);
        BURIN_CHECK(t_cmds == 1U && t_ticks == 1U);
        BURIN_CHECK(crt->keyboard_visible == 0U && fabsf(crt->keyboard_inset_bottom) < 0.01f);
        BURIN_CHECK(tracker.keyboard_calls == 2U && tracker.safe_area_calls == 2U);

        BURIN_CHECK(test_ime_replay(cs, 1U, 1) == 0);
        BURIN_CHECK(test_ime_replay(cs, 1U, 0) == 0);
        BURIN_CHECK(test_ime_replay(cs, 12U, 1) == 0);
        BURIN_CHECK(test_ime_replay(cs, 12U, 0) == 0);
        burin_ios_session_destroy(cs);
    }

    printf("iOS framebuffer cap boundary tests PASSED\n");
    return 0;
}
