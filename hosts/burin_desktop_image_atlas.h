#ifndef BURIN_DESKTOP_IMAGE_ATLAS_H
#define BURIN_DESKTOP_IMAGE_ATLAS_H

#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdalign.h>
#include "burin.h"

#define BURIN_DESKTOP_INSTANCE_LIMIT 4096U

typedef struct BurinDesktopScene {
    BurinInstance *items;
    uint32_t count;
    uint32_t unbound_count;
} BurinDesktopScene;

/* Match Instance.isValid before replacing any part of the previous draw list. */
static inline int burin_desktop_instance_valid(const BurinInstance *v) {
    if (v->kind > BURIN_INSTANCE_KIND_SHARD) return 0;
#ifdef __APPLE__
    /* The Metal host binds exactly one empty set of 16 glyph bands. */
    if (v->kind == BURIN_INSTANCE_KIND_BEZIER_GLYPH && v->node_id != 0) return 0;
#endif
    if (v->kind != BURIN_INSTANCE_KIND_SEGMENT && v->kind != BURIN_INSTANCE_KIND_SHARD &&
        (v->rect[2] < 0 || v->rect[3] < 0)) return 0;
    for (unsigned i = 0; i < 4; ++i) {
        if (!isfinite(v->rect[i]) || !isfinite(v->radii[i]) || !isfinite(v->clip_rect[i]) ||
            !(v->fill_rgba[i] >= 0 && v->fill_rgba[i] <= 1) ||
            !(v->border_rgba[i] >= 0 && v->border_rgba[i] <= 1) ||
            !(v->shadow_rgba[i] >= 0 && v->shadow_rgba[i] <= 1)) return 0;
    }
    for (unsigned axis = 0; axis < 2; ++axis) {
        if ((v->flags & BURIN_INSTANCE_FLAG_CLIP_ENABLED) &&
            !isfinite(v->clip_rect[axis] + v->clip_rect[axis + 2])) return 0;
        if (v->kind != BURIN_INSTANCE_KIND_SEGMENT && v->kind != BURIN_INSTANCE_KIND_SHARD &&
            v->kind != BURIN_INSTANCE_KIND_ARC && !isfinite(v->rect[axis] + v->rect[axis + 2])) return 0;
    }
    return isfinite(v->border_width) && v->border_width >= 0 &&
           isfinite(v->shadow_blur) && v->shadow_blur >= 0 &&
           isfinite(v->shadow_offset_x) && isfinite(v->shadow_offset_y);
}

static inline int burin_desktop_scene_set(BurinDesktopScene *scene, const BurinInstance *items, uint32_t count) {
    if (count > BURIN_DESKTOP_INSTANCE_LIMIT || (items == NULL) != (count == 0)) return -1;
    if (count) {
        size_t bytes = count * sizeof(*items);
        if ((uintptr_t)items % alignof(BurinInstance) || (uintptr_t)items > UINTPTR_MAX - bytes) return -1;
        for (uint32_t i = 0; i < count; ++i)
            if (!burin_desktop_instance_valid(&items[i])) return -1;
        if (!scene->items) {
            /* The CPU rasterizer paints the image tint when given a NULL atlas.
             * Reserve a second list for unbound frames in the same allocation. */
            scene->items = (BurinInstance *)malloc(2U * BURIN_DESKTOP_INSTANCE_LIMIT * sizeof(*items));
            if (!scene->items) return -1;
        }
        memcpy(scene->items, items, bytes);
        BurinInstance *unbound = scene->items + BURIN_DESKTOP_INSTANCE_LIMIT;
        scene->unbound_count = 0;
        for (uint32_t i = 0; i < count; ++i) {
            if (items[i].kind != BURIN_INSTANCE_KIND_IMAGE) unbound[scene->unbound_count++] = items[i];
        }
    }
    scene->count = count;
    return 0;
}

/* An image-only scene remains an override even when its unbound list is empty. */
static inline const BurinInstance *burin_desktop_scene_list(
    const BurinDesktopScene *scene, int bound, uint32_t *count
) {
    *count = bound ? scene->count : scene->unbound_count;
    return bound ? scene->items : scene->items + BURIN_DESKTOP_INSTANCE_LIMIT;
}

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
 * binding state. Only kernel frames fall back to the legacy call when unbound. */
static inline uint64_t burin_desktop_image_rasterize_bgra_premul(
    BurinDesktopImageBinding *b,
    const BurinDesktopScene  *scene,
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
    if (scene->count) {
        instances = burin_desktop_scene_list(scene, texels != NULL, &instance_count);
    } else if (!texels) return 0U;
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
