#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "burin_ios_host.h"
#include "burin_ios.m"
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

int main(void) {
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

    printf("iOS framebuffer cap boundary tests PASSED\n");
    return 0;
}
