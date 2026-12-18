// Metal texture-state tests for per-surface image atlas binding in the macOS host.
// Needs a real Metal device and fails without one; links the real libburin:
//   clang -fobjc-arc -Wall -Wextra -Werror -Iinclude -Ihosts/macos hosts/macos/burin_macos_image_test.m \
//     zig-out/lib/libburin.a -framework Cocoa -framework Metal -framework MetalKit -framework QuartzCore \
//     -o burin-macos-image-test
// --allow-missing-metal (hosted CI only): with no device, runs the device-free binding checks and
// reports that every Metal texture test was not run.

#define BURIN_MACOS_HOST_NO_MAIN
#include "burin_macos.m"

#define CHECK(expr) do { \
    if (!(expr)) { \
        fprintf(stderr, "burin-macos-image-test FAIL (%s:%d): %s\n", __FILE__, __LINE__, #expr); \
        abort(); \
    } \
} while (0)

#define ATLAS_BYTES ((size_t)BURIN_IMAGE_ATLAS_W * (size_t)BURIN_IMAGE_ATLAS_H * 4U)

@interface BurinMetalView (ImageAtlasTest)
- (void)test_setDrawnGeneration:(uint32_t)gen ring:(uint32_t)ring;
- (uint64_t)test_uploadedEpochForRing:(uint32_t)ring;
- (uint64_t)test_bindingEpoch;
- (const BurinImageAtlasHandle *)test_boundAtlas;
@end

@implementation BurinMetalView (ImageAtlasTest)
- (void)test_setDrawnGeneration:(uint32_t)gen ring:(uint32_t)ring {
    _imageTexGens[ring] = gen;
}
- (uint64_t)test_uploadedEpochForRing:(uint32_t)ring {
    return _imageTexEpochs[ring];
}
- (uint64_t)test_bindingEpoch {
    return _imageBinding.epoch;
}
- (const BurinImageAtlasHandle *)test_boundAtlas {
    return _imageBinding.atlas;
}
@end

/* Fails the next failAllocs atlas texture allocations without touching real GPU memory limits. */
@interface FailingAllocView : BurinMetalView
@property (nonatomic, assign) uint32_t failAllocs;
@end

@implementation FailingAllocView
- (id<MTLTexture>)makeImageAtlasTexture {
    if (self.failAllocs > 0U) {
        self.failAllocs -= 1U;
        return nil;
    }
    return [super makeImageAtlasTexture];
}
@end

static uint8_t g_readback[ATLAS_BYTES];

static const uint8_t *read_texture(id<MTLTexture> tex) {
    CHECK(tex.width == BURIN_IMAGE_ATLAS_W && tex.height == BURIN_IMAGE_ATLAS_H);
    [tex getBytes:g_readback
      bytesPerRow:(NSUInteger)BURIN_IMAGE_ATLAS_W * 4U
       fromRegion:MTLRegionMake2D(0, 0, BURIN_IMAGE_ATLAS_W, BURIN_IMAGE_ATLAS_H)
      mipmapLevel:0];
    return g_readback;
}

static int texture_matches_atlas(id<MTLTexture> tex, const BurinImageAtlasHandle *atlas) {
    const uint8_t *src = burin_image_atlas_pixels_rgba(atlas, NULL, NULL, NULL);
    CHECK(src != NULL);
    return memcmp(read_texture(tex), src, ATLAS_BYTES) == 0;
}

static void scribble(id<MTLTexture> tex) {
    static uint8_t junk[16 * 16 * 4];
    memset(junk, 0x5A, sizeof(junk));
    [tex replaceRegion:MTLRegionMake2D(0, 0, 16, 16) mipmapLevel:0 withBytes:junk bytesPerRow:16 * 4];
}

static int is_scribbled(id<MTLTexture> tex) {
    uint8_t px[4] = { 0, 0, 0, 0 };
    [tex getBytes:px bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
    return px[0] == 0x5A && px[1] == 0x5A && px[2] == 0x5A && px[3] == 0x5A;
}

static BurinImageRegion upload_solid(BurinImageAtlasHandle *atlas, uint8_t r, uint8_t g, uint8_t b, uint8_t a) {
    uint8_t px[4 * 4 * 4];
    for (size_t i = 0; i < 16U; ++i) {
        px[i * 4U + 0U] = r;
        px[i * 4U + 1U] = g;
        px[i * 4U + 2U] = b;
        px[i * 4U + 3U] = a;
    }
    BurinImageRegion region;
    memset(&region, 0, sizeof(region));
    CHECK(burin_image_atlas_upload_rgba(atlas, 4U, 4U, px, sizeof(px), &region) == 0);
    return region;
}

static int texel_is(id<MTLTexture> tex, BurinImageRegion r, uint8_t red, uint8_t g, uint8_t b, uint8_t a) {
    const uint8_t *p = read_texture(tex) + ((size_t)r.y * BURIN_IMAGE_ATLAS_W + r.x) * 4U;
    return p[0] == red && p[1] == g && p[2] == b && p[3] == a;
}

/* Surface binding contract on views without a Metal device: no texture is ever created or read. */
static void run_binding_checks_without_metal(void) {
    BurinMetalView *v1 = [[BurinMetalView alloc] initWithFrame:NSMakeRect(0, 0, 64, 32) device:nil surfaceId:21U];
    BurinMetalView *v2 = [[BurinMetalView alloc] initWithFrame:NSMakeRect(0, 0, 32, 16) device:nil surfaceId:22U];
    CHECK(v1 != nil && v2 != nil);
    CHECK(v1.device == nil && v2.device == nil);
    CHECK(!any_surface_alive());
    g_surfaces[0].alive = 1;
    g_surfaces[0].surface_id = 21U;
    g_surfaces[0].metal_view = v1;
    g_surfaces[1].alive = 1;
    g_surfaces[1].surface_id = 22U;
    g_surfaces[1].metal_view = v2;

    BurinImageAtlasHandle *a = burin_image_atlas_create();
    BurinImageAtlasHandle *b = burin_image_atlas_create();
    CHECK(a != NULL && b != NULL);
    (void)upload_solid(a, 200U, 100U, 40U, 128U);
    (void)upload_solid(b, 1U, 2U, 3U, 255U);

    /* Unknown and zero surface ids are rejected without touching any binding. */
    CHECK(burin_macos_set_surface_image_atlas(23U, a) == -1);
    CHECK(burin_macos_set_surface_image_atlas(0U, NULL) == -1);
    CHECK([v1 test_bindingEpoch] == 0U && [v1 test_boundAtlas] == NULL);
    CHECK([v2 test_bindingEpoch] == 0U && [v2 test_boundAtlas] == NULL);

    /* A bound atlas with no texture yields nil, never a stand-in, and its upload key stays pending. */
    CHECK(burin_macos_set_surface_image_atlas(21U, a) == 0);
    CHECK([v1 test_boundAtlas] == a && [v1 test_bindingEpoch] == 1U);
    CHECK([v1 imageTexForRing:0] == nil);
    CHECK([v1 imageTexForRing:1] == nil);
    CHECK([v1 test_uploadedEpochForRing:0] == 0U && [v1 test_uploadedEpochForRing:1] == 0U);

    /* One atlas shared by two surfaces; rebinding the same handle or a different one advances the epoch. */
    CHECK(burin_macos_set_surface_image_atlas(22U, a) == 0);
    CHECK([v2 test_boundAtlas] == a && [v2 test_bindingEpoch] == 1U);
    CHECK(burin_macos_set_surface_image_atlas(21U, a) == 0);
    CHECK([v1 test_bindingEpoch] == 2U);
    CHECK(burin_macos_set_surface_image_atlas(21U, b) == 0);
    CHECK([v1 test_boundAtlas] == b && [v1 test_bindingEpoch] == 3U);
    CHECK([v2 test_boundAtlas] == a && [v2 test_bindingEpoch] == 1U);

    /* Unbind, then teardown of the other surface, drop each borrow before the caller frees. */
    CHECK(burin_macos_set_surface_image_atlas(21U, NULL) == 0);
    CHECK([v1 test_boundAtlas] == NULL && [v1 test_bindingEpoch] == 4U);
    burin_image_atlas_destroy(b);
    clear_surface_slot(&g_surfaces[1], 0);
    CHECK([v2 test_boundAtlas] == NULL);
    CHECK(burin_macos_set_surface_image_atlas(22U, a) == -1);
    burin_image_atlas_destroy(a);
    clear_surface_slot(&g_surfaces[0], 0);
    CHECK([v1 test_boundAtlas] == NULL);
    CHECK(!any_surface_alive());
}

int main(int argc, char **argv) {
    int allow_missing_metal = 0;
    for (int i = 1; i < argc; ++i) {
        if (strcmp(argv[i], "--allow-missing-metal") == 0) {
            allow_missing_metal = 1;
        } else {
            fprintf(stderr, "burin-macos-image-test: unknown argument %s\n", argv[i]);
            return 2;
        }
    }
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev && allow_missing_metal) {
            run_binding_checks_without_metal();
            printf("burin-macos-image-test: GPU UNAVAILABLE (no Metal device). Device-free binding checks passed; "
                   "Metal texture upload, per-ring copy, reset, rebind, allocation-failure, and shared-atlas "
                   "texture tests were NOT run.\n");
            return 0;
        }
        CHECK(dev != nil);
        BurinMetalView *view = [[BurinMetalView alloc] initWithFrame:NSMakeRect(0, 0, 64, 32) device:dev surfaceId:11U];
        CHECK(view != nil);

        /* Unbound: a valid 1x1 transparent RGBA8 fallback, never an unwritten texture. */
        id<MTLTexture> empty = view.emptyImageTex;
        CHECK(empty != nil);
        CHECK(empty.pixelFormat == MTLPixelFormatRGBA8Unorm && empty.width == 1U && empty.height == 1U);
        uint8_t px[4] = { 1, 1, 1, 1 };
        [empty getBytes:px bytesPerRow:4 fromRegion:MTLRegionMake2D(0, 0, 1, 1) mipmapLevel:0];
        CHECK(px[0] == 0 && px[1] == 0 && px[2] == 0 && px[3] == 0);
        CHECK([view imageTexForRing:0] == empty);

        CHECK(!any_surface_alive());
        g_surfaces[0].alive = 1;
        g_surfaces[0].surface_id = 11U;
        g_surfaces[0].metal_view = view;

        BurinImageAtlasHandle *a = burin_image_atlas_create();
        CHECK(a != NULL);
        BurinImageRegion ra = upload_solid(a, 200U, 100U, 40U, 128U);

        CHECK(burin_macos_set_surface_image_atlas(12U, a) == -1);
        CHECK([view imageTexForRing:0] == empty);
        CHECK(burin_macos_set_surface_image_atlas(11U, a) == 0);

        /* Straight RGBA8 bytes land unconverted in an RGBA8Unorm texture. */
        id<MTLTexture> t0 = [view imageTexForRing:0];
        CHECK(t0 != nil && t0 != empty);
        CHECK(t0.pixelFormat == MTLPixelFormatRGBA8Unorm);
        CHECK(texture_matches_atlas(t0, a));
        CHECK(texel_is(t0, ra, 200U, 100U, 40U, 128U));

        /* Unchanged generation: same texture, no re-upload (the scribble survives). */
        scribble(t0);
        CHECK([view imageTexForRing:0] == t0);
        CHECK(is_scribbled(t0));

        /* Each ring slot owns its own lazily created copy. */
        id<MTLTexture> t1 = [view imageTexForRing:1];
        CHECK(t1 != nil && t1 != t0);
        CHECK(texture_matches_atlas(t1, a));

        /* Mutation re-uploads only the admitted ring slot; the other slot is not overwritten. */
        BurinImageRegion ra2 = upload_solid(a, 10U, 220U, 30U, 255U);
        CHECK(memcmp(&ra2, &ra, sizeof(ra)) != 0);
        CHECK([view imageTexForRing:0] == t0);
        CHECK(!is_scribbled(t0));
        CHECK(texture_matches_atlas(t0, a));
        CHECK(texel_is(t0, ra2, 10U, 220U, 30U, 255U));
        CHECK(!texture_matches_atlas(t1, a));
        CHECK([view imageTexForRing:1] == t1);
        CHECK(texture_matches_atlas(t1, a));

        /* Reset with unchanged instances clears the old texels instead of keeping stale content. */
        burin_image_atlas_reset(a);
        CHECK(texture_matches_atlas([view imageTexForRing:0], a));
        CHECK(texel_is(t0, ra, 0U, 0U, 0U, 0U));

        /* A different handle whose generation collides with the cached one still re-uploads. */
        BurinImageAtlasHandle *b = burin_image_atlas_create();
        CHECK(b != NULL);
        BurinImageRegion rb = upload_solid(b, 1U, 2U, 3U, 255U);
        uint32_t gen_b = 0U;
        CHECK(burin_image_atlas_pixels_rgba(b, NULL, NULL, &gen_b) != NULL);
        CHECK(burin_macos_set_surface_image_atlas(11U, b) == 0);
        [view test_setDrawnGeneration:gen_b ring:0];
        CHECK([view imageTexForRing:0] == t0);
        CHECK(texture_matches_atlas(t0, b));
        CHECK(texel_is(t0, rb, 1U, 2U, 3U, 255U));

        /* Rejected binding keeps the previous one. */
        CHECK(burin_macos_set_surface_image_atlas(99U, NULL) == -1);
        scribble(t0);
        CHECK([view imageTexForRing:0] == t0);
        CHECK(is_scribbled(t0));

        /* Unbind restores the transparent fallback on every ring slot, then the caller may free. */
        CHECK(burin_macos_set_surface_image_atlas(11U, NULL) == 0);
        CHECK([view imageTexForRing:0] == empty);
        CHECK([view imageTexForRing:1] == empty);
        burin_image_atlas_destroy(a);
        burin_image_atlas_destroy(b);
        CHECK([view imageTexForRing:0] == empty);

        /* Rebinding after unbind allocates fresh copies with no earlier content. */
        BurinImageAtlasHandle *c = burin_image_atlas_create();
        CHECK(c != NULL);
        (void)upload_solid(c, 7U, 8U, 9U, 255U);
        CHECK(burin_macos_set_surface_image_atlas(11U, c) == 0);
        id<MTLTexture> t0c = [view imageTexForRing:0];
        CHECK(t0c != t0 && t0c != empty);
        CHECK(texture_matches_atlas(t0c, c));

        /* Surface teardown drops the borrow before the caller frees the atlas. */
        clear_surface_slot(&g_surfaces[0], 0);
        CHECK(find_surface_slot(11U) == NULL);
        CHECK(burin_macos_set_surface_image_atlas(11U, c) == -1);
        CHECK([view imageTexForRing:0] == empty);
        burin_image_atlas_destroy(c);
        CHECK([view imageTexForRing:1] == empty);

        FailingAllocView *fv = [[FailingAllocView alloc] initWithFrame:NSMakeRect(0, 0, 64, 32) device:dev surfaceId:13U];
        BurinMetalView *pv = [[BurinMetalView alloc] initWithFrame:NSMakeRect(0, 0, 32, 16) device:dev surfaceId:14U];
        CHECK(fv != nil && pv != nil);
        g_surfaces[0].alive = 1;
        g_surfaces[0].surface_id = 13U;
        g_surfaces[0].metal_view = fv;
        g_surfaces[1].alive = 1;
        g_surfaces[1].surface_id = 14U;
        g_surfaces[1].metal_view = pv;

        BurinImageAtlasHandle *d = burin_image_atlas_create();
        CHECK(d != NULL);
        BurinImageRegion rd = upload_solid(d, 250U, 0U, 0U, 255U);
        CHECK(burin_macos_set_surface_image_atlas(13U, d) == 0);
        CHECK(burin_macos_set_surface_image_atlas(14U, d) == 0);
        uint64_t fv_epoch = [fv test_bindingEpoch];
        CHECK(burin_macos_set_surface_image_atlas(0U, NULL) == -1);
        CHECK([fv test_bindingEpoch] == fv_epoch);

        /* A bound atlas whose texture cannot be allocated never yields the transparent stand-in,
         * and its upload key stays pending until a real upload lands. */
        fv.failAllocs = 1U;
        CHECK([fv imageTexForRing:0] == nil);
        CHECK(fv.failAllocs == 0U);
        CHECK([fv test_uploadedEpochForRing:0] == 0U);
        id<MTLTexture> f0 = [fv imageTexForRing:0];
        CHECK(f0 != nil && f0 != fv.emptyImageTex);
        CHECK([fv test_uploadedEpochForRing:0] == fv_epoch);
        CHECK(texture_matches_atlas(f0, d));
        CHECK(texel_is(f0, rd, 250U, 0U, 0U, 255U));

        /* A failing ring slot does not disturb the other slot's copy. */
        fv.failAllocs = 1U;
        CHECK([fv imageTexForRing:1] == nil);
        CHECK([fv imageTexForRing:0] == f0);
        id<MTLTexture> f1 = [fv imageTexForRing:1];
        CHECK(f1 != nil && f1 != f0);
        CHECK(texture_matches_atlas(f1, d));

        /* One shared atlas: each view keeps its own copies and both see a mutation. */
        id<MTLTexture> p0 = [pv imageTexForRing:0];
        CHECK(p0 != nil && p0 != f0 && p0 != f1);
        CHECK(texel_is(p0, rd, 250U, 0U, 0U, 255U));
        BurinImageRegion rd2 = upload_solid(d, 0U, 0U, 250U, 64U);
        CHECK(texel_is([pv imageTexForRing:0], rd2, 0U, 0U, 250U, 64U));
        CHECK(texel_is([fv imageTexForRing:0], rd2, 0U, 0U, 250U, 64U));
        CHECK(texel_is(f0, rd, 250U, 0U, 0U, 255U));

        /* Recreated slot textures force a real re-upload under an unchanged binding and generation. */
        [fv dropImageTextures];
        fv.failAllocs = 1U;
        CHECK([fv imageTexForRing:0] == nil);
        CHECK([fv test_uploadedEpochForRing:0] == 0U);
        id<MTLTexture> f0r = [fv imageTexForRing:0];
        CHECK(f0r != nil && f0r != f0);
        CHECK(texture_matches_atlas(f0r, d));

        /* Unbound: the transparent fallback is correct and needs no allocation. */
        CHECK(burin_macos_set_surface_image_atlas(13U, NULL) == 0);
        fv.failAllocs = 5U;
        CHECK([fv imageTexForRing:0] == fv.emptyImageTex);
        CHECK([fv imageTexForRing:1] == fv.emptyImageTex);
        CHECK(fv.failAllocs == 5U);
        CHECK([pv imageTexForRing:0] == p0);
        CHECK(texture_matches_atlas(p0, d));

        clear_surface_slot(&g_surfaces[1], 0);
        CHECK([pv imageTexForRing:0] == pv.emptyImageTex);
        clear_surface_slot(&g_surfaces[0], 0);
        burin_image_atlas_destroy(d);
        CHECK(!any_surface_alive());
    }
    printf("burin-macos-image-test: PASS (RGBA8 upload, per-ring copies, rebind, reset, unbind, teardown, "
           "allocation failure, shared atlas)\n");
    return 0;
}
