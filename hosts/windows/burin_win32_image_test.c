// Pixel and state tests for per-surface image atlas binding in the Win32 host. Runs on Windows
// against a hidden HWND and the real libburin rasterizer:
//   zig cc -target x86_64-windows-gnu -std=c11 -Wall -Wextra -Werror -Iinclude -Ihosts/windows \
//     hosts/windows/burin_win32_image_test.c <libburin for x86_64-windows-gnu> \
//     -luser32 -lgdi32 -ldwmapi -o burin-win32-image-test.exe

#include "burin_win32_host.c"

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "burin-win32-image-test FAIL (%s:%d): %s\n", __FILE__, __LINE__, #expr); \
        abort(); \
    } \
} while (0)

#define IMG 4U

static void fill_image(uint8_t px[IMG * IMG * 4U], uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    for (uint32_t i = 0; i < IMG * IMG; ++i) {
        px[i * 4U + 0U] = r;
        px[i * 4U + 1U] = g;
        px[i * 4U + 2U] = b;
        px[i * 4U + 3U] = a;
    }
}

static BurinImageRegion upload(BurinImageAtlasHandle *atlas, const uint8_t px[IMG * IMG * 4U]) {
    BurinImageRegion region;
    memset(&region, 0, sizeof(region));
    CHECK(burin_image_atlas_upload_rgba(atlas, IMG, IMG, px, IMG * IMG * 4U, &region) == 0);
    return region;
}

/* At scale 1 each device pixel inside the quad samples exactly one texel. */
static BurinInstance image_instance(BurinImageRegion r) {
    BurinInstance inst;
    memset(&inst, 0, sizeof(inst));
    inst.rect[2] = (float)r.w;
    inst.rect[3] = (float)r.h;
    inst.radii[0] = (float)r.x;
    inst.radii[1] = (float)r.y;
    inst.radii[2] = (float)(r.x + r.w);
    inst.radii[3] = (float)(r.y + r.h);
    inst.fill_rgba[0] = 1.0f;
    inst.fill_rgba[1] = 1.0f;
    inst.fill_rgba[2] = 1.0f;
    inst.fill_rgba[3] = 1.0f;
    inst.kind = BURIN_INSTANCE_KIND_IMAGE;
    return inst;
}

static uint8_t *reference_draw(const BurinInstance *inst, const BurinImageAtlasHandle *images, uint32_t w, uint32_t h, float scale) {
    uint8_t *buf = (uint8_t *)malloc((size_t)w * (size_t)h * 4U);
    CHECK(buf != NULL);
    CHECK(burin_rasterize_instances_bgra_premul_with_atlases(
        inst, 1U, g_atlas, images, buf, w, h, scale,
        BURIN_DESKTOP_KERNEL_CLEAR_R, BURIN_DESKTOP_KERNEL_CLEAR_G, BURIN_DESKTOP_KERNEL_CLEAR_B, g_clear_alpha) != 0U);
    return buf;
}

static uint8_t *legacy_kernel_draw(uint32_t w, uint32_t h, float scale) {
    uint8_t *buf = (uint8_t *)malloc((size_t)w * (size_t)h * 4U);
    CHECK(buf != NULL);
    CHECK(burin_kernel_rasterize_bgra_premul_with_atlas(g_kernel, g_atlas, buf, w, h, scale, g_clear_alpha) != 0U);
    return buf;
}

static int frame_is(const BurinWin32SurfaceSlot *slot, const uint8_t *expected) {
    return memcmp(slot->bgra, expected, (size_t)slot->width * (size_t)slot->height * 4U) == 0;
}

static int pixel_is(const BurinWin32SurfaceSlot *slot, uint32_t x, uint32_t y, uint8_t b, uint8_t g, uint8_t r, uint8_t a) {
    const uint8_t *p = slot->bgra + ((size_t)y * slot->width + x) * 4U;
    return p[0] == b && p[1] == g && p[2] == r && p[3] == a;
}

static void paint_sentinel(void *user_data, uint32_t surface_id, uint8_t *out_bgra, uint32_t width, uint32_t height,
                           float scale_factor, int is_focused, int is_battery_saver) {
    (void)user_data;
    (void)surface_id;
    (void)scale_factor;
    (void)is_focused;
    (void)is_battery_saver;
    memset(out_bgra, 0x42, (size_t)width * (size_t)height * 4U);
}

int main(void) {
    g_shutting_down = 1;
    g_kernel = burin_kernel_create(64U, 32U);
    CHECK(g_kernel != NULL);
    (void)burin_kernel_step(g_kernel, 16666666ULL);

    BurinWin32Config cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.width = 64U;
    cfg.height = 32U;
    cfg.backdrop_mode = BURIN_BACKDROP_NONE;
    CHECK(burin_win32_create_surface_window(3U, &cfg) == 1);
    BurinWin32SurfaceSlot *slot = burin_find_surface_by_id(3U);
    CHECK(slot != NULL && slot->hwnd != NULL);
    CHECK(slot->image_atlas.atlas == NULL);
    const float host_scale = slot->scale;
    slot->scale = 1.0f;

    uint8_t red[IMG * IMG * 4U];
    fill_image(red, 220U, 30U, 10U, 255U);
    red[(1U * IMG + 1U) * 4U + 3U] = 128U;
    uint8_t blue[IMG * IMG * 4U];
    fill_image(blue, 20U, 40U, 230U, 255U);

    BurinImageAtlasHandle *a = burin_image_atlas_create();
    CHECK(a != NULL);
    BurinImageRegion ra = upload(a, red);
    BurinInstance inst = image_instance(ra);

    /* Unknown surface is rejected without touching the live one. */
    CHECK(burin_win32_set_surface_image_atlas(4U, a) == 0);
    CHECK(slot->image_atlas.atlas == NULL && slot->image_atlas.epoch == 0U);

    slot->is_dirty = 0;
    CHECK(burin_win32_set_surface_image_atlas(3U, a) == 1);
    CHECK(slot->is_dirty == 1);
    CHECK(burin_win32_image_atlas_needs_redraw(slot));

    BurinInstance copy = inst;
    CHECK(!burin_win32_set_surface_instances(4, &copy, 1));
    CHECK(burin_win32_set_surface_instances(3, &copy, 1));
    copy.kind = UINT32_MAX;
    CHECK(!burin_win32_set_surface_instances(3, &copy, 1));
    CHECK(!burin_win32_set_surface_instances(3, NULL, 1));
    CHECK(!burin_win32_set_surface_instances(3, &inst, 4097));

    /* Bound atlas: opaque and translucent texels reach the retained BGRA frame. */
    (void)SendMessageW(slot->hwnd, WM_PAINT, 0, 0);
    uint8_t *ref = reference_draw(&inst, a, slot->width, slot->height, slot->scale);
    CHECK(frame_is(slot, ref));
    CHECK(pixel_is(slot, 0U, 0U, 10U, 30U, 220U, 255U));
    CHECK(pixel_is(slot, 3U, 3U, 10U, 30U, 220U, 255U));
    CHECK(!pixel_is(slot, 1U, 1U, 10U, 30U, 220U, 255U));
    CHECK(!burin_win32_image_atlas_needs_redraw(slot));
    free(ref);

    /* Reset + re-upload with unchanged instances: the surface timer marks it dirty; no red survives. */
    burin_image_atlas_reset(a);
    BurinImageRegion rb = upload(a, blue);
    CHECK(memcmp(&rb, &ra, sizeof(rb)) == 0);
    slot->is_dirty = 0;
    (void)SendMessageW(slot->hwnd, WM_TIMER, (WPARAM)slot->surface_id, 0);
    CHECK(slot->is_dirty == 1);
    (void)SendMessageW(slot->hwnd, WM_PAINT, 0, 0);
    for (uint32_t y = 0; y < IMG; ++y) {
        for (uint32_t x = 0; x < IMG; ++x) {
            CHECK(pixel_is(slot, x, y, 230U, 40U, 20U, 255U));
        }
    }

    /* A different handle whose generation collides with the last drawn one still redraws. */
    BurinImageAtlasHandle *b = burin_image_atlas_create();
    CHECK(b != NULL);
    BurinImageRegion rbb = upload(b, red);
    CHECK(memcmp(&rbb, &ra, sizeof(rbb)) == 0);
    CHECK(burin_win32_set_surface_image_atlas(3U, b) == 1);
    uint32_t gen_b = 0U;
    CHECK(burin_image_atlas_pixels_rgba(b, NULL, NULL, &gen_b) != NULL);
    slot->image_atlas.drawn_generation = gen_b;
    CHECK(burin_win32_image_atlas_needs_redraw(slot));
    (void)SendMessageW(slot->hwnd, WM_PAINT, 0, 0);
    CHECK(pixel_is(slot, 0U, 0U, 10U, 30U, 220U, 255U));

    /* Resize and DPI-scale storm keeps parity with the core rasterizer in physical pixels. */
    static const uint32_t sizes[][2] = { { 64U, 32U }, { 4U, 4U }, { 37U, 19U }, { 128U, 9U } };
    static const float scales[] = { 1.0f, 1.25f, 1.5f, 2.0f, 0.5f };
    uint8_t *own_bgra = slot->bgra;
    const uint32_t own_w = slot->width;
    const uint32_t own_h = slot->height;
    for (uint32_t i = 0; i < 40U; ++i) {
        uint32_t w = sizes[i % 4U][0];
        uint32_t h = sizes[i % 4U][1];
        uint8_t *buf = (uint8_t *)malloc((size_t)w * (size_t)h * 4U);
        CHECK(buf != NULL);
        slot->bgra = buf;
        slot->width = w;
        slot->height = h;
        slot->scale = scales[i % 5U];
        (void)SendMessageW(slot->hwnd, WM_PAINT, 0, 0);
        ref = reference_draw(&inst, b, w, h, slot->scale);
        CHECK(frame_is(slot, ref));
        CHECK(!burin_win32_image_atlas_needs_redraw(slot));
        free(ref);
        free(buf);
    }
    slot->bgra = own_bgra;
    slot->width = own_w;
    slot->height = own_h;
    slot->scale = 1.0f;

    CHECK(burin_win32_set_surface_instances(3, NULL, 0));
    /* Real WM_PAINT: the kernel draw list has no image instances, so it matches the legacy frame. */
    memset(slot->bgra, 0xCD, (size_t)slot->width * (size_t)slot->height * 4U);
    (void)SendMessageW(slot->hwnd, WM_PAINT, 0, 0);
    uint8_t *legacy = legacy_kernel_draw(slot->width, slot->height, slot->scale);
    CHECK(frame_is(slot, legacy));
    free(legacy);
    CHECK(!burin_win32_image_atlas_needs_redraw(slot));

    /* on_frame surfaces own their raw pixels: a bound, stale atlas never rasterizes over them. */
    g_has_custom_callbacks = 1;
    g_callbacks.on_frame = paint_sentinel;
    CHECK(!burin_win32_set_surface_instances(3, &inst, 1));
    fill_image(red, 221U, 30U, 10U, 255U);
    (void)upload(b, red);
    CHECK(burin_desktop_image_stale(&slot->image_atlas));
    CHECK(!burin_win32_image_atlas_needs_redraw(slot));
    (void)SendMessageW(slot->hwnd, WM_PAINT, 0, 0);
    for (size_t i = 0; i < (size_t)slot->width * (size_t)slot->height * 4U; ++i) {
        CHECK(slot->bgra[i] == 0x42U);
    }
    g_has_custom_callbacks = 0;
    g_callbacks.on_frame = NULL;

    BurinInstance list[2] = {
        { .rect = {0, 0, 16, 16}, .fill_rgba = {0, 1, 0, 1} }, inst
    };
    CHECK(burin_win32_set_surface_instances(3, list, 2));
    (void)SendMessageW(slot->hwnd, WM_PAINT, 0, 0);
    CHECK(pixel_is(slot, 0, 0, 10, 30, 220, 255));
    CHECK(burin_win32_set_surface_image_atlas(3U, NULL) == 1);
    CHECK(slot->image_atlas.atlas == NULL);
    CHECK(burin_win32_image_atlas_needs_redraw(slot));
    (void)SendMessageW(slot->hwnd, WM_PAINT, 0, 0);
    CHECK(pixel_is(slot, 0, 0, 0, 255, 0, 255));
    CHECK(burin_win32_set_surface_instances(3, NULL, 0));
    (void)SendMessageW(slot->hwnd, WM_PAINT, 0, 0);
    legacy = legacy_kernel_draw(slot->width, slot->height, slot->scale);
    CHECK(frame_is(slot, legacy));
    CHECK(!burin_win32_image_atlas_needs_redraw(slot));
    free(legacy);
    burin_image_atlas_destroy(a);
    burin_image_atlas_destroy(b);
    (void)SendMessageW(slot->hwnd, WM_PAINT, 0, 0);
    legacy = legacy_kernel_draw(slot->width, slot->height, slot->scale);
    CHECK(frame_is(slot, legacy));
    free(legacy);

    /* Destroying a surface drops its borrow before the caller frees the atlas. */
    slot->scale = host_scale;
    BurinImageAtlasHandle *c = burin_image_atlas_create();
    CHECK(c != NULL);
    (void)upload(c, blue);
    CHECK(burin_win32_set_surface_image_atlas(3U, c) == 1);
    CHECK(burin_win32_set_surface_instances(3, &inst, 1));
    CHECK(burin_win32_destroy_surface_window(3U) == 1);
    CHECK(burin_find_surface_by_id(3U) == NULL);
    CHECK(burin_win32_set_surface_image_atlas(3U, c) == 0);
    burin_image_atlas_destroy(c);

    /* One atlas shared by two surfaces, each tracking what it last drew. */
    BurinWin32SurfaceOptions opts;
    memset(&opts, 0, sizeof(opts));
    opts.struct_size = sizeof(opts);
    opts.demand_driven_timer = 1;
    CHECK(burin_win32_create_surface_window_ex(5U, &cfg, &opts) == 1);
    CHECK(burin_win32_create_surface_window(6U, &cfg) == 1);
    BurinWin32SurfaceSlot *idle = burin_find_surface_by_id(5U);
    BurinWin32SurfaceSlot *peer = burin_find_surface_by_id(6U);
    CHECK(idle != NULL && peer != NULL && idle->demand_driven_timer == 1);
    peer->scale = 1.0f;
    BurinImageAtlasHandle *s = burin_image_atlas_create();
    CHECK(s != NULL);
    BurinImageRegion rs = upload(s, red);
    BurinInstance sinst = image_instance(rs);
    CHECK(!idle->scene.count && !peer->scene.count);
    CHECK(burin_win32_set_surface_instances(5, list, 1));
    CHECK(burin_win32_set_surface_instances(6, &sinst, 1));
    CHECK(burin_win32_set_surface_image_atlas(5U, s) == 1);
    CHECK(burin_win32_set_surface_image_atlas(6U, s) == 1);
    CHECK(burin_win32_set_surface_image_atlas(0U, NULL) == 0);
    CHECK(idle->image_atlas.atlas == s && peer->image_atlas.atlas == s);

    /* In a non-interactive window station (Session 0 services, SSH without a logged-on user) the
     * desktop window lacks WS_VISIBLE, so IsWindowVisible is 0 for every top-level window. */
    const int desktop_visible = (GetWindowLongPtrW(GetDesktopWindow(), GWL_STYLE) & WS_VISIBLE) != 0;
    (void)SetWindowPos(idle->hwnd, NULL, 0, 0, 0, 0,
                       SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_NOACTIVATE | SWP_SHOWWINDOW);
    CHECK((GetWindowLongPtrW(idle->hwnd, GWL_STYLE) & WS_VISIBLE) != 0);
    CHECK(!desktop_visible || IsWindowVisible(idle->hwnd));

    /* A painted, idle demand-driven surface disarms its timer. */
    (void)SendMessageW(idle->hwnd, WM_PAINT, 0, 0);
    CHECK(idle->is_dirty == 0 && idle->timer_armed == 0);
    CHECK(!burin_win32_image_atlas_needs_redraw(idle));
    CHECK(pixel_is(idle, 2, 2, 0, 255, 0, 255));

    /* The host does not poll: a mutation alone leaves the idle surface asleep, and the documented
     * burin_win32_invalidate_surface call wakes it for exactly one repaint. */
    BurinImageRegion rs2 = upload(s, blue);
    CHECK(memcmp(&rs2, &rs, sizeof(rs2)) != 0);
    CHECK(burin_win32_image_atlas_needs_redraw(idle));
    CHECK(burin_win32_image_atlas_needs_redraw(peer));
    CHECK(idle->is_dirty == 0 && idle->timer_armed == 0);
    CHECK(burin_win32_invalidate_surface(5U) == 1);
    const char *visible_cycle = "visible wake/sleep";
    if (desktop_visible) {
        CHECK(idle->is_dirty == 1 && idle->timer_armed == 1);
        (void)SendMessageW(idle->hwnd, WM_PAINT, 0, 0);
        CHECK(idle->is_dirty == 0 && idle->timer_armed == 0);

        /* Show/hide outside the API: hiding disarms at once, and SetWindowPos(SWP_SHOWWINDOW),
         * which sends no WM_SHOWWINDOW, still wakes an animating surface. */
        CHECK(burin_win32_set_surface_animating(5U, 1) == 1 && idle->timer_armed == 1);
        (void)ShowWindow(idle->hwnd, SW_HIDE);
        CHECK(idle->timer_armed == 0);
        (void)SetWindowPos(idle->hwnd, NULL, 0, 0, 0, 0,
                           SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_NOACTIVATE | SWP_SHOWWINDOW);
        CHECK(idle->is_dirty == 1 && idle->timer_armed == 1);
        CHECK(burin_win32_set_surface_animating(5U, 0) == 1);
        (void)SendMessageW(idle->hwnd, WM_PAINT, 0, 0);
        CHECK(idle->is_dirty == 0 && idle->timer_armed == 0);
    } else {
        /* An invisible surface stays asleep; the explicit paint still consumes the atlas change. */
        CHECK(idle->is_dirty == 1 && idle->timer_armed == 0);
        (void)SendMessageW(idle->hwnd, WM_PAINT, 0, 0);
        CHECK(idle->is_dirty == 0 && idle->timer_armed == 0);
        visible_cycle = "visible wake/sleep SKIPPED: desktop not visible";
        fprintf(stderr, "burin-win32-image-test: SKIP visible wake/sleep (non-interactive window station)\n");
    }
    CHECK(!burin_win32_image_atlas_needs_redraw(idle));
    CHECK(burin_win32_image_atlas_needs_redraw(peer));

    /* The peer still samples the shared atlas after the other surface is destroyed. */
    CHECK(burin_win32_destroy_surface_window(5U) == 1);
    (void)SendMessageW(peer->hwnd, WM_PAINT, 0, 0);
    ref = reference_draw(&sinst, s, peer->width, peer->height, peer->scale);
    CHECK(frame_is(peer, ref));
    CHECK(pixel_is(peer, 0U, 0U, 10U, 30U, 221U, 255U));
    free(ref);
    CHECK(burin_win32_set_surface_image_atlas(6U, NULL) == 1);
    burin_image_atlas_destroy(s);
    CHECK(burin_win32_destroy_surface_window(6U) == 1);

    burin_kernel_destroy(g_kernel);
    g_kernel = NULL;
    printf("burin-win32-image-test: PASS (bind, mutate, rebind, resize/DPI, WM_PAINT, raw on_frame, unbind, free; %s)\n",
           visible_cycle);
    return 0;
}
