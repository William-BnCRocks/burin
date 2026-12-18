/* Exercise the public header against the linked native Zig library. */
#include "burin.h"
#include <stdio.h>
#include <string.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #expr); return 1; \
} } while (0)

int main(void) {
    BurinImageAtlasHandle *images = burin_image_atlas_create();
    CHECK(images != NULL);
    uint32_t width = 0, height = 0, before = 0, uploaded = 0, after = 0;
    CHECK(burin_image_atlas_pixels_rgba(images, &width, &height, &before));
    CHECK(width == 512 && height == 512 && before != 0);
    BurinImageRegion region = {0}, duplicate = {0};
    uint8_t source[] = {200, 100, 40, 128};
    CHECK(burin_image_atlas_upload_rgba(images, 1, 1, source, sizeof source, &region) == 0);
    CHECK(region.w == 1 && region.h == 1 && region.x < width && region.y < height);
    const uint8_t *pixels = burin_image_atlas_pixels_rgba(images, NULL, NULL, &uploaded);
    size_t offset = ((size_t)region.y * width + region.x) * 4;
    CHECK(uploaded != before && pixels && !memcmp(pixels + offset, source, 4));
    CHECK(burin_image_atlas_upload_rgba(images, 1, 1, source, sizeof source, &duplicate) == 0);
    CHECK(!memcmp(&duplicate, &region, sizeof region));

    /* Short, oversized and absent inputs cannot invalidate the resident atlas. */
    CHECK(burin_image_atlas_upload_rgba(images, 1, 1, source, 3, &duplicate) < 0);
    CHECK(burin_image_atlas_upload_rgba(images, UINT32_MAX, 1, source, 4, &duplicate) < 0);
    CHECK(burin_image_atlas_upload_rgba(images, 1, 1, NULL, 4, &duplicate) < 0);
    CHECK(burin_image_atlas_upload_rgba(images, 1, 1, source, 4, NULL) < 0);
    pixels = burin_image_atlas_pixels_rgba(images, NULL, NULL, &after);
    CHECK(after == uploaded && pixels && !memcmp(pixels + offset, source, 4));
    memset(source, 0, sizeof source); /* The caller may immediately reuse its staging bytes. */

    BurinInstance image = {
        .rect = {0, 0, 4, 4},
        .radii = {region.x, region.y, region.x + 1, region.y + 1},
        .fill_rgba = {1, 1, 1, 1},
        .kind = BURIN_INSTANCE_KIND_IMAGE,
    };
    uint8_t out[8 * 8 * 4];
    /* At 2x scale this sample lies inside the quad, but outside its 1x bounds. */
    const size_t sample = (5 * 8 + 5) * 4;
    const uint8_t straight[] = {200, 100, 40, 128}, premul[] = {20, 50, 100, 128};
    CHECK(burin_rasterize_instances_rgba_with_atlases(&image, 1, NULL, images, out, 8, 8, 2, 0, 0, 0, 0));
    CHECK(!memcmp(out + sample, straight, 4));
    CHECK(burin_rasterize_instances_bgra_premul_with_atlases(&image, 1, NULL, images, out, 8, 8, 2, 0, 0, 0, 0));
    CHECK(!memcmp(out + sample, premul, 4));

    burin_image_atlas_reset(images);
    pixels = burin_image_atlas_pixels_rgba(images, NULL, NULL, &after);
    CHECK(after != uploaded && pixels && !memcmp(pixels + offset, source, 4));
    CHECK(burin_rasterize_instances_rgba_with_atlases(&image, 1, NULL, images, out, 8, 8, 2, 0, 0, 0, 0));
    CHECK(!memcmp(out + sample, source, 4));
    burin_image_atlas_destroy(images);
    return 0;
}
