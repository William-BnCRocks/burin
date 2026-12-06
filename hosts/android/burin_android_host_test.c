#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "burin_android_host.h"
#include "burin_android_jni.c"

#define BURIN_CHECK(cond)                                                                    \
    do {                                                                                     \
        if (!(cond)) {                                                                       \
            fprintf(stderr, "BURIN_CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            return 1;                                                                        \
        }                                                                                    \
    } while (0)

typedef struct {
    BurinInstance insts[2];
    int           saw_null_fb;
    int           calls;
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
    *out_instances      = ctx->insts;
    *out_instance_count = 2U;
}

int main(void) {
    /* Invalid render_mode rejected */
    BurinMobileConfig bad_cfg = {0};
    bad_cfg.width       = 412;
    bad_cfg.height      = 915;
    bad_cfg.render_mode = 99U;
    BURIN_CHECK(burin_android_session_create(&bad_cfg, NULL) == NULL);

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

    burin_android_session_destroy(s);
    printf("Android host GPU/TTF tests PASSED\n");
    return 0;
}
