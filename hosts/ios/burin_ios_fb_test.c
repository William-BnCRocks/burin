#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include "burin_ios_host.h"
#include "burin_ios.m"

#define BURIN_CHECK(cond)                                                           \
    do {                                                                            \
        if (!(cond)) {                                                              \
            fprintf(stderr, "BURIN_CHECK failed at %s:%d: %s\n", __FILE__, __LINE__, #cond); \
            return 1;                                                               \
        }                                                                           \
    } while (0)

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

    printf("iOS framebuffer cap boundary tests PASSED\n");
    return 0;
}
