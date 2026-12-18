// Pixel and state tests for per-surface image atlas binding in the Linux Wayland host.
// Links the real libburin rasterizer:
//   cc -std=c11 -Wall -Wextra -Werror -Iinclude -Ihosts/linux hosts/linux/burin_wayland_image_test.c \
//     hosts/linux/burin_linux_tray.c zig-out/lib/libburin.a -ldl -lm -lpthread -o burin-wayland-image-test

#define BURIN_LINUX_HOST_NO_MAIN
#define BURIN_LINUX_SEPARATE_TUS
#include "burin_wayland.c"

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "burin-wayland-image-test FAIL (%s:%d): %s\n", __FILE__, __LINE__, #expr); \
        abort(); \
    } \
} while (0)

#define IMG 4U

static struct wl_interface g_img_mock_pool_iface;
static struct wl_interface g_img_mock_buffer_iface;
static uintptr_t g_img_mock_next = 0x20000U;

static uint32_t img_mock_get_version(struct wl_proxy *p) {
    (void)p;
    return 1U;
}

static struct wl_proxy *img_mock_marshal_flags(
    struct wl_proxy           *proxy,
    uint32_t                   opcode,
    const struct wl_interface *interface,
    uint32_t                   version,
    uint32_t                   flags,
    ...
) {
    (void)proxy;
    (void)opcode;
    (void)version;
    (void)flags;
    if (interface == &g_img_mock_pool_iface || interface == &g_img_mock_buffer_iface) {
        g_img_mock_next += 16U;
        return (struct wl_proxy *)g_img_mock_next;
    }
    return NULL;
}

static void img_mock_destroy(struct wl_proxy *p) {
    (void)p;
}

static void fill_image(uint8_t px[IMG * IMG * 4U], uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    for (uint32_t i = 0; i < IMG * IMG; ++i) {
        px[i * 4U + 0U] = r;
        px[i * 4U + 1U] = g;
        px[i * 4U + 2U] = b;
        px[i * 4U + 3U] = a;
    }
}

static void set_texel(uint8_t px[IMG * IMG * 4U], uint32_t x, uint32_t y, uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    uint8_t *p = px + (y * IMG + x) * 4U;
    p[0] = r;
    p[1] = g;
    p[2] = b;
    p[3] = a;
}

static BurinImageRegion upload(BurinImageAtlasHandle *atlas, const uint8_t px[IMG * IMG * 4U]) {
    BurinImageRegion region;
    memset(&region, 0, sizeof(region));
    CHECK(burin_image_atlas_upload_rgba(atlas, IMG, IMG, px, IMG * IMG * 4U, &region) == 0);
    CHECK(region.w == IMG && region.h == IMG);
    return region;
}

/* One device pixel per texel: rect matches the region size at raster scale 1, so pixel (x, y)
 * samples exactly texel (x, y) with no bilinear blending. */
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

static uint8_t *alloc_frame(uint32_t w, uint32_t h) {
    size_t bytes = (size_t)w * (size_t)h * 4U;
    uint8_t *buf = (uint8_t *)malloc(bytes);
    CHECK(buf != NULL);
    memset(buf, 0xAB, bytes);
    return buf;
}

static uint8_t *host_draw(LinuxSurfaceSlot *slot) {
    uint8_t *buf = alloc_frame(slot->width, slot->height);
    CHECK(render_slot_pixels(slot, buf) == BURIN_LINUX_OK);
    return buf;
}

static uint8_t *legacy_draw(uint32_t w, uint32_t h, float clear_a) {
    uint8_t *buf = alloc_frame(w, h);
    BurinHandle *k = burin_kernel_create(w, h);
    CHECK(k != NULL);
    (void)burin_kernel_step(k, 16666666ULL);
    CHECK(burin_kernel_rasterize_bgra_premul(k, buf, w, h, clear_a) != 0U);
    burin_kernel_destroy(k);
    return buf;
}

static uint8_t *reference_draw(
    const BurinInstance         *insts,
    uint32_t                     count,
    const BurinImageAtlasHandle *images,
    uint32_t                     w,
    uint32_t                     h,
    float                        clear_a
) {
    uint8_t *buf = alloc_frame(w, h);
    CHECK(burin_rasterize_instances_bgra_premul_with_atlases(
        insts, count, NULL, images, buf, w, h, clear_a,
        BURIN_DESKTOP_KERNEL_CLEAR_R, BURIN_DESKTOP_KERNEL_CLEAR_G, BURIN_DESKTOP_KERNEL_CLEAR_B, clear_a) != 0U);
    return buf;
}

static int frames_equal(const uint8_t *a, const uint8_t *b, uint32_t w, uint32_t h) {
    return memcmp(a, b, (size_t)w * (size_t)h * 4U) == 0;
}

static int pixel_is(const uint8_t *buf, uint32_t w, uint32_t x, uint32_t y, uint8_t b, uint8_t g, uint8_t r, uint8_t a) {
    const uint8_t *p = buf + ((size_t)y * w + x) * 4U;
    return p[0] == b && p[1] == g && p[2] == r && p[3] == a;
}

static int pixels_same(const uint8_t *buf, uint32_t w, uint32_t x0, uint32_t y0, uint32_t x1, uint32_t y1) {
    return memcmp(buf + ((size_t)y0 * w + x0) * 4U, buf + ((size_t)y1 * w + x1) * 4U, 4U) == 0;
}

static LinuxSurfaceSlot *make_surface(uint32_t id, uint32_t w, uint32_t h) {
    BurinDesktopSurfaceConfig cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.width = w;
    cfg.height = h;
    cfg.backdrop_material = BURIN_MATERIAL_LINUX_XDG_BLUR;
    CHECK(burin_linux_create_surface_window(id, &cfg) == BURIN_LINUX_OK);
    LinuxSurfaceSlot *slot = find_surface(id);
    CHECK(slot != NULL);
    CHECK(slot->image_atlas.atlas == NULL);
    return slot;
}

static void test_bind_mutate_rebind_unbind_free(void) {
    memset(&g_wl, 0, sizeof(g_wl));
    memset(&g_wl_api, 0, sizeof(g_wl_api));
    LinuxSurfaceSlot *slot = make_surface(5U, 16U, 8U);
    const uint32_t W = slot->width;
    const uint32_t H = slot->height;

    uint8_t red[IMG * IMG * 4U];
    fill_image(red, 220U, 30U, 10U, 255U);
    set_texel(red, 1U, 1U, 0U, 200U, 0U, 128U);
    set_texel(red, 2U, 2U, 0U, 0U, 0U, 0U);
    uint8_t blue[IMG * IMG * 4U];
    fill_image(blue, 20U, 40U, 230U, 255U);

    BurinImageAtlasHandle *a = burin_image_atlas_create();
    CHECK(a != NULL);
    BurinImageRegion ra = upload(a, red);
    BurinInstance inst = image_instance(ra);

    /* Bind: colored, translucent, and transparent texels all reach the frame. */
    slot->needs_redraw = 0;
    CHECK(burin_linux_set_surface_image_atlas(5U, a) == BURIN_LINUX_OK);
    CHECK(slot->image_atlas.atlas == a);
    CHECK(slot->needs_redraw == 1);
    CHECK(burin_desktop_image_stale(&slot->image_atlas));
    CHECK(burin_linux_set_surface_instances(slot->surface_id, &inst, 1) == 0);
    uint8_t *got = host_draw(slot);
    uint8_t *ref = reference_draw(&inst, 1U, a, W, H, slot->scale_factor);
    uint8_t *clear = reference_draw(NULL, 0U, NULL, W, H, slot->scale_factor);
    CHECK(frames_equal(got, ref, W, H));
    CHECK(!burin_desktop_image_stale(&slot->image_atlas));
    CHECK(pixel_is(got, W, 0U, 0U, 10U, 30U, 220U, 255U));
    CHECK(pixel_is(got, W, 3U, 3U, 10U, 30U, 220U, 255U));
    CHECK(!pixels_same(got, W, 1U, 1U, 0U, 0U));
    CHECK(!pixels_same(got, W, 1U, 1U, 2U, 2U));
    CHECK(!pixels_same(got, W, 2U, 2U, 0U, 0U));
    CHECK(memcmp(got + (0U * W + 8U) * 4U, clear + (0U * W + 8U) * 4U, 4U) == 0);
    free(got);
    free(ref);

    /* Rejected binding on an unknown surface leaves this surface untouched. */
    uint64_t epoch = slot->image_atlas.epoch;
    CHECK(burin_linux_set_surface_image_atlas(99U, NULL) == BURIN_LINUX_ERR_INVALID_ARG);
    CHECK(slot->image_atlas.atlas == a && slot->image_atlas.epoch == epoch);
    CHECK(!burin_desktop_image_stale(&slot->image_atlas));

    /* Atlas reset + re-upload with unchanged instances: the redraw pass notices, and no red survives. */
    burin_image_atlas_reset(a);
    BurinImageRegion rb = upload(a, blue);
    CHECK(memcmp(&rb, &ra, sizeof(rb)) == 0);
    CHECK(burin_desktop_image_stale(&slot->image_atlas));
    slot->needs_redraw = 0;
    CHECK(redraw_dirty_wayland_surfaces() == BURIN_LINUX_OK);
    CHECK(slot->needs_redraw == 1);
    got = host_draw(slot);
    for (uint32_t y = 0; y < IMG; ++y) {
        for (uint32_t x = 0; x < IMG; ++x) {
            CHECK(pixel_is(got, W, x, y, 230U, 40U, 20U, 255U));
        }
    }
    ref = reference_draw(&inst, 1U, a, W, H, slot->scale_factor);
    CHECK(frames_equal(got, ref, W, H));
    free(got);
    free(ref);

    /* Reset alone leaves transparent texels: no stale blue or red remains. */
    burin_image_atlas_reset(a);
    CHECK(burin_desktop_image_stale(&slot->image_atlas));
    got = host_draw(slot);
    ref = reference_draw(&inst, 1U, a, W, H, slot->scale_factor);
    CHECK(frames_equal(got, ref, W, H));
    for (uint32_t y = 0; y < IMG; ++y) {
        for (uint32_t x = 0; x < IMG; ++x) {
            CHECK(!pixel_is(got, W, x, y, 230U, 40U, 20U, 255U));
            CHECK(!pixel_is(got, W, x, y, 10U, 30U, 220U, 255U));
        }
    }
    free(got);
    free(ref);

    /* A different handle whose generation collides with the last drawn one still redraws. */
    BurinImageAtlasHandle *b = burin_image_atlas_create();
    CHECK(b != NULL);
    BurinImageRegion rbb = upload(b, red);
    CHECK(memcmp(&rbb, &ra, sizeof(rbb)) == 0);
    CHECK(burin_linux_set_surface_image_atlas(5U, b) == BURIN_LINUX_OK);
    uint32_t gen_b = 0U;
    CHECK(burin_image_atlas_pixels_rgba(b, NULL, NULL, &gen_b) != NULL);
    slot->image_atlas.drawn_generation = gen_b;
    CHECK(burin_desktop_image_stale(&slot->image_atlas));
    got = host_draw(slot);
    CHECK(pixel_is(got, W, 0U, 0U, 10U, 30U, 220U, 255U));
    ref = reference_draw(&inst, 1U, b, W, H, slot->scale_factor);
    CHECK(frames_equal(got, ref, W, H));
    free(got);
    free(ref);

    /* Resize and scale storm keeps parity with the core rasterizer at the host's raster conventions. */
    static const uint32_t sizes[][2] = { { 16U, 8U }, { 4U, 4U }, { 33U, 17U }, { 97U, 5U }, { 8U, 64U } };
    static const float scales[] = { 1.0f, 0.5f, 2.0f, 1.25f };
    for (uint32_t i = 0; i < 40U; ++i) {
        slot->width = sizes[i % 5U][0];
        slot->height = sizes[i % 5U][1];
        slot->scale_factor = scales[i % 4U];
        got = host_draw(slot);
        ref = reference_draw(&inst, 1U, b, slot->width, slot->height, slot->scale_factor);
        CHECK(frames_equal(got, ref, slot->width, slot->height));
        CHECK(!burin_desktop_image_stale(&slot->image_atlas));
        free(got);
        free(ref);
    }
    slot->width = W;
    slot->height = H;
    slot->scale_factor = 1.0f;

    CHECK(burin_linux_set_surface_instances(5, NULL, 0) == 0);
    CHECK(burin_linux_set_surface_image_atlas(5U, NULL) == BURIN_LINUX_OK);
    CHECK(slot->image_atlas.atlas == NULL);
    CHECK(burin_desktop_image_stale(&slot->image_atlas));
    uint8_t *legacy = legacy_draw(W, H, slot->scale_factor);
    got = host_draw(slot);
    CHECK(frames_equal(got, legacy, W, H));
    CHECK(!burin_desktop_image_stale(&slot->image_atlas));
    free(got);
    burin_image_atlas_destroy(a);
    burin_image_atlas_destroy(b);
    got = host_draw(slot);
    CHECK(frames_equal(got, legacy, W, H));
    free(got);
    free(legacy);
    free(clear);

    CHECK(burin_linux_destroy_surface_window(5U) == BURIN_LINUX_OK);
}

static void test_destroy_surface_while_bound(void) {
    LinuxSurfaceSlot *slot = make_surface(6U, 8U, 8U);
    BurinImageAtlasHandle *c = burin_image_atlas_create();
    CHECK(c != NULL);
    uint8_t px[IMG * IMG * 4U];
    fill_image(px, 1U, 2U, 3U, 255U);
    BurinInstance inst = image_instance(upload(c, px));
    CHECK(burin_linux_set_surface_image_atlas(6U, c) == BURIN_LINUX_OK);
    BurinInstance *full = calloc(4096, sizeof(*full));
    CHECK(full);
    full[4095] = inst;
    CHECK(burin_linux_set_surface_instances(6, full, 4096) == 0);
    free(full);
    uint8_t *got = host_draw(slot);
    CHECK(pixel_is(got, 8U, 0U, 0U, 3U, 2U, 1U, 255U));
    free(got);
    CHECK(burin_linux_destroy_surface_window(6U) == BURIN_LINUX_OK);
    burin_image_atlas_destroy(c);
    slot = make_surface(6U, 8U, 8U);
    CHECK(slot->scene.count == 0);
    CHECK(slot->image_atlas.epoch == 0U);
    CHECK(!burin_desktop_image_stale(&slot->image_atlas));
    CHECK(burin_linux_destroy_surface_window(6U) == BURIN_LINUX_OK);
}

static void *try_clear_from_worker(void *unused) {
    (void)unused;
    CHECK(burin_linux_set_surface_instances(8, NULL, 0) == BURIN_LINUX_ERR_INVALID_ARG);
    return NULL;
}

static void test_redraw_pass_presents_after_atlas_only_change(void) {
    memset(&g_wl, 0, sizeof(g_wl));
    memset(&g_wl_api, 0, sizeof(g_wl_api));
    g_wl.display = (struct wl_display *)0x1200U;
    g_wl.shm = (struct wl_shm *)0x1234U;
    g_wl_api.shm_pool_iface = &g_img_mock_pool_iface;
    g_wl_api.buffer_iface = &g_img_mock_buffer_iface;
    g_wl_api.proxy_get_version = img_mock_get_version;
    g_wl_api.proxy_marshal_flags = img_mock_marshal_flags;
    g_wl_api.proxy_destroy = img_mock_destroy;

    LinuxSurfaceSlot *slot = make_surface(8U, 24U, 12U);
    slot->wl_surf = (struct wl_surface *)0x3000U;
    slot->configured = 1;

    BurinImageAtlasHandle *d = burin_image_atlas_create();
    CHECK(d != NULL);
    uint8_t px[IMG * IMG * 4U];
    fill_image(px, 90U, 80U, 70U, 255U);
    BurinInstance image = image_instance(upload(d, px));
    CHECK(burin_linux_set_surface_image_atlas(8U, d) == BURIN_LINUX_OK);
    CHECK(redraw_dirty_wayland_surfaces() == BURIN_LINUX_OK);
    CHECK(slot->shm_data != NULL && slot->buf_w == 24U && slot->buf_h == 12U);
    CHECK(slot->needs_redraw == 0);
    CHECK(!burin_desktop_image_stale(&slot->image_atlas));

    /* The kernel draw list has no image instances, so the bound frame matches the legacy frame. */
    uint8_t *legacy = legacy_draw(24U, 12U, slot->scale_factor);
    CHECK(frames_equal(slot->shm_data, legacy, 24U, 12U));

    image.flags = BURIN_INSTANCE_FLAG_IMAGE_TAPS;
    image.shadow_rgba[0] = image.shadow_rgba[1] = 0.125f;
    image.shadow_rgba[2] = image.shadow_rgba[3] = 0.125f;
    image.z_order = 17;
    BurinInstance list[2] = {
        { .rect = {0, 0, 24, 12}, .fill_rgba = {0, 1, 0, 1} }, image
    };
    CHECK(burin_desktop_set_surface_instances(8, list, 2) == 0);
    CHECK(memcmp(slot->scene.items, list, sizeof(list)) == 0);
    memset(list, 0, sizeof(list));
    list[1].kind = UINT32_MAX;
    CHECK(burin_linux_set_surface_instances(8, list, 2) == -1);
    CHECK(burin_linux_set_surface_instances(8, list, 4097) == -1);
    CHECK(burin_linux_set_surface_instances(8, NULL, 1) == -1);
    CHECK(burin_linux_set_surface_instances(8, list, 0) == -1);
    CHECK(burin_linux_set_surface_instances(99, list, 1) == -1);
    pthread_t worker;
    CHECK(pthread_create(&worker, NULL, try_clear_from_worker, NULL) == 0);
    CHECK(pthread_join(worker, NULL) == 0);
    CHECK(slot->needs_redraw);
    CHECK(redraw_dirty_wayland_surfaces() == 0);
    CHECK(pixel_is(slot->shm_data, 24, 1, 1, 70, 80, 90, 255));
    CHECK(pixel_is(slot->shm_data, 24, 8, 5, 0, 255, 0, 255));

    /* An image-only change re-presents the retained shm frame on the next redraw pass. */
    memset(slot->shm_data, 0xCD, slot->shm_bytes);
    fill_image(px, 91U, 80U, 70U, 255U);
    burin_image_atlas_reset(d);
    (void)upload(d, px);
    CHECK(burin_desktop_image_stale(&slot->image_atlas));
    CHECK(redraw_dirty_wayland_surfaces() == BURIN_LINUX_OK);
    CHECK(slot->needs_redraw == 0);
    CHECK(!burin_desktop_image_stale(&slot->image_atlas));
    CHECK(pixel_is(slot->shm_data, 24, 1, 1, 70, 80, 91, 255));

    /* Unchanged atlas: nothing is redrawn. */
    memset(slot->shm_data, 0xCD, slot->shm_bytes);
    CHECK(redraw_dirty_wayland_surfaces() == BURIN_LINUX_OK);
    CHECK(slot->shm_data[0] == 0xCDU);

    CHECK(burin_linux_set_surface_image_atlas(8U, NULL) == BURIN_LINUX_OK);
    burin_image_atlas_destroy(d);
    CHECK(redraw_dirty_wayland_surfaces() == BURIN_LINUX_OK);
    CHECK(pixel_is(slot->shm_data, 24, 1, 1, 0, 255, 0, 255));
    CHECK(burin_linux_set_surface_instances(8, NULL, 0) == 0);
    CHECK(redraw_dirty_wayland_surfaces() == 0);
    CHECK(frames_equal(slot->shm_data, legacy, 24U, 12U));
    free(legacy);

    CHECK(burin_linux_destroy_surface_window(8U) == BURIN_LINUX_OK);
    memset(&g_wl, 0, sizeof(g_wl));
    memset(&g_wl_api, 0, sizeof(g_wl_api));
}

static void paint_sentinel(void *user_data, uint32_t surface_id, uint8_t *out_bgra, uint32_t width, uint32_t height,
                           float scale_factor, int is_focused, int is_low_power_mode) {
    (void)user_data;
    (void)surface_id;
    (void)scale_factor;
    (void)is_focused;
    (void)is_low_power_mode;
    memset(out_bgra, 0x42, (size_t)width * (size_t)height * 4U);
}

static void test_shared_atlas_and_raw_frames(void) {
    memset(&g_wl, 0, sizeof(g_wl));
    memset(&g_wl_api, 0, sizeof(g_wl_api));
    LinuxSurfaceSlot *first = make_surface(9U, 8U, 8U);
    LinuxSurfaceSlot *second = make_surface(10U, 12U, 6U);
    BurinImageAtlasHandle *s = burin_image_atlas_create();
    CHECK(s != NULL);
    uint8_t px[IMG * IMG * 4U];
    fill_image(px, 200U, 10U, 20U, 255U);
    BurinInstance inst = image_instance(upload(s, px));
    CHECK(burin_linux_set_surface_image_atlas(9U, s) == BURIN_LINUX_OK);
    CHECK(burin_linux_set_surface_image_atlas(10U, s) == BURIN_LINUX_OK);

    /* Each surface tracks its own drawn state over the one shared atlas. */
    CHECK(burin_linux_set_surface_instances(9, &inst, 1) == 0);
    CHECK(burin_linux_set_surface_instances(10, &inst, 1) == 0);
    uint8_t *got = host_draw(first);
    CHECK(pixel_is(got, 8U, 0U, 0U, 20U, 10U, 200U, 255U));
    free(got);
    CHECK(!burin_desktop_image_stale(&first->image_atlas));
    CHECK(burin_desktop_image_stale(&second->image_atlas));
    got = host_draw(second);
    CHECK(pixel_is(got, 12U, 0U, 0U, 20U, 10U, 200U, 255U));
    free(got);

    fill_image(px, 5U, 6U, 250U, 128U);
    BurinImageRegion r2 = upload(s, px);
    BurinInstance inst2 = image_instance(r2);
    CHECK(burin_desktop_image_stale(&first->image_atlas));
    CHECK(burin_desktop_image_stale(&second->image_atlas));

    /* on_frame surfaces keep their raw pixels; the bound atlas never rasterizes over them. */
    CHECK(burin_linux_set_surface_instances(10, &inst2, 1) == 0);
    g_callbacks.on_frame = paint_sentinel;
    CHECK(burin_linux_set_surface_instances(10, &inst, 1) == -1);
    uint8_t *raw = alloc_frame(first->width, first->height);
    CHECK(render_slot_pixels(first, raw) == BURIN_LINUX_OK);
    for (size_t i = 0; i < (size_t)first->width * (size_t)first->height * 4U; ++i) {
        CHECK(raw[i] == 0x42U);
    }
    free(raw);
    CHECK(burin_desktop_image_stale(&first->image_atlas));
    memset(&g_callbacks, 0, sizeof(g_callbacks));

    /* Destroying one surface leaves the other bound to the shared atlas. */
    CHECK(burin_linux_destroy_surface_window(9U) == BURIN_LINUX_OK);
    CHECK(second->image_atlas.atlas == s);
    got = host_draw(second);
    uint8_t *ref = reference_draw(&inst2, 1U, s, second->width, second->height, second->scale_factor);
    CHECK(frames_equal(got, ref, second->width, second->height));
    free(got);
    free(ref);
    CHECK(burin_linux_set_surface_image_atlas(10U, NULL) == BURIN_LINUX_OK);
    burin_image_atlas_destroy(s);
    CHECK(burin_linux_destroy_surface_window(10U) == BURIN_LINUX_OK);
}

int main(void) {
    test_bind_mutate_rebind_unbind_free();
    test_destroy_surface_while_bound();
    test_redraw_pass_presents_after_atlas_only_change();
    test_shared_atlas_and_raw_frames();
    printf("burin-wayland-image-test: PASS (bind, mutate, rebind, resize, unbind, free, shared atlas, raw frames)\n");
    return 0;
}
