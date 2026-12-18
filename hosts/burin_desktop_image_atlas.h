#ifndef BURIN_DESKTOP_IMAGE_ATLAS_H
#define BURIN_DESKTOP_IMAGE_ATLAS_H

#include <stdint.h>
#include "burin.h"

/* theme.DARK.bg, which burin_kernel_rasterize_bgra_premul{,_with_atlas} hardcode. Hosts that fall back
 * to those calls pass it to the image path so bound and unbound frames share one clear. */
#define BURIN_DESKTOP_KERNEL_CLEAR_R (17.0f / 255.0f)
#define BURIN_DESKTOP_KERNEL_CLEAR_G (19.0f / 255.0f)
#define BURIN_DESKTOP_KERNEL_CLEAR_B (23.0f / 255.0f)

/* Per-surface borrow of a caller-owned image atlas. The host never frees, resets, or uploads to
 * `atlas`; the caller keeps it alive until it is unbound or the surface is destroyed. Binding,
 * atlas mutation, and drawing are serialized on the surface's render thread.
 * `epoch` advances on every accepted bind, so a different handle reporting the same generation,
 * or a freed-and-reallocated handle at the same address, still invalidates every cache. */
typedef struct BurinDesktopImageBinding {
    const BurinImageAtlasHandle *atlas;
    uint64_t                     epoch;
    uint64_t                     drawn_epoch;
    uint32_t                     drawn_generation;
} BurinDesktopImageBinding;

/* Borrowed straight RGBA8 texels of the bound atlas, or NULL when unbound. */
static inline const uint8_t *burin_desktop_image_texels(
    const BurinDesktopImageBinding *b,
    uint32_t                       *out_generation
) {
    if (out_generation) *out_generation = 0U;
    if (!b || !b->atlas) return NULL;
    uint32_t w = 0U;
    uint32_t h = 0U;
    uint32_t gen = 0U;
    const uint8_t *px = burin_image_atlas_pixels_rgba(b->atlas, &w, &h, &gen);
    if (!px || w != BURIN_IMAGE_ATLAS_W || h != BURIN_IMAGE_ATLAS_H) return NULL;
    if (out_generation) *out_generation = gen;
    return px;
}

/* NULL atlas unbinds. Returns 0 on accept, or -1 with *b unchanged. */
static inline int burin_desktop_image_bind(BurinDesktopImageBinding *b, const BurinImageAtlasHandle *atlas) {
    if (!b) return -1;
    if (atlas) {
        uint32_t w = 0U;
        uint32_t h = 0U;
        const uint8_t *px = burin_image_atlas_pixels_rgba(atlas, &w, &h, NULL);
        if (!px || w != BURIN_IMAGE_ATLAS_W || h != BURIN_IMAGE_ATLAS_H) return -1;
    }
    b->atlas = atlas;
    b->epoch += 1U;
    return 0;
}

/* Nonzero when the binding or the bound atlas generation changed since the last drawn frame. */
static inline int burin_desktop_image_stale(const BurinDesktopImageBinding *b) {
    if (!b) return 0;
    if (b->drawn_epoch != b->epoch) return 1;
    uint32_t gen = 0U;
    if (!burin_desktop_image_texels(b, &gen)) return 0;
    return gen != b->drawn_generation;
}

/* Rasterizes instances with the bound image atlas into premultiplied BGRA8 and records the drawn
 * binding state. Returns 0 when unbound or when the instances are rejected; callers then draw
 * their image-free path instead. */
static inline uint64_t burin_desktop_image_rasterize_bgra_premul(
    BurinDesktopImageBinding *b,
    const BurinInstance      *instances,
    uint32_t                  instance_count,
    const BurinAtlasHandle   *glyphs,
    uint8_t                  *out_bgra,
    uint32_t                  width,
    uint32_t                  height,
    float                     scale_factor,
    float                     clear_r,
    float                     clear_g,
    float                     clear_b,
    float                     clear_a
) {
    if (!b) return 0U;
    uint32_t gen = 0U;
    const uint8_t *texels = burin_desktop_image_texels(b, &gen);
    b->drawn_epoch = b->epoch;
    b->drawn_generation = gen;
    if (!texels) return 0U;
    return burin_rasterize_instances_bgra_premul_with_atlases(
        instances,
        instance_count,
        glyphs,
        b->atlas,
        out_bgra,
        width,
        height,
        scale_factor,
        clear_r,
        clear_g,
        clear_b,
        clear_a
    );
}

#endif /* BURIN_DESKTOP_IMAGE_ATLAS_H */
