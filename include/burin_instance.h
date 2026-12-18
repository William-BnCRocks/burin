#ifndef BURIN_INSTANCE_H
#define BURIN_INSTANCE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define BURIN_INSTANCE_BYTES 128U

typedef enum BurinInstanceKind {
    BURIN_INSTANCE_KIND_RECT          = 0,
    BURIN_INSTANCE_KIND_GLYPH         = 1,
    BURIN_INSTANCE_KIND_BACKDROP_BLUR = 2,
    BURIN_INSTANCE_KIND_GLOW          = 3,
    BURIN_INSTANCE_KIND_SEGMENT       = 4,
    BURIN_INSTANCE_KIND_ARC           = 5,
    BURIN_INSTANCE_KIND_IMAGE         = 6,
    BURIN_INSTANCE_KIND_BEZIER_GLYPH  = 7,
    BURIN_INSTANCE_KIND_SHARD         = 8
} BurinInstanceKind;

#define BURIN_INSTANCE_FLAG_CLIP_ENABLED   (1U << 0)
#define BURIN_INSTANCE_FLAG_GRADIENT       (1U << 1)
#define BURIN_INSTANCE_FLAG_SPECULAR_RIM   (1U << 2)
#define BURIN_INSTANCE_FLAG_ADDITIVE       (1U << 3)
/* Kernel layout rectangles exclude their right and bottom edges when picking. */
#define BURIN_INSTANCE_FLAG_LAYOUT_HIT     (1U << 4)
/* Image shadow_rgba holds a sprite cell's sampling span; clear means unconstrained. */
#define BURIN_INSTANCE_FLAG_IMAGE_TAPS     (1U << 6)
#define BURIN_INSTANCE_FLAG_BLEND_MULTIPLY (1U << 5)
#define BURIN_INSTANCE_FLAG_GLYPH_CP_SHIFT 8U
#define BURIN_INSTANCE_FLAG_GLYPH_CP_MASK  (0x1FFFFFU << BURIN_INSTANCE_FLAG_GLYPH_CP_SHIFT)

typedef struct BurinInstance {
    float    rect[4];
    float    radii[4];
    float    fill_rgba[4];
    float    border_rgba[4];
    float    shadow_rgba[4];
    float    clip_rect[4];
    float    border_width;
    float    shadow_blur;
    float    shadow_offset_x;
    float    shadow_offset_y;
    uint32_t kind;
    uint32_t flags;
    uint32_t node_id;
    uint32_t z_order;
} BurinInstance;

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
#define BURIN_INSTANCE_STATIC_ASSERT(cond, msg) _Static_assert((cond), msg)
#elif (defined(__cplusplus) && __cplusplus >= 201103L) || (defined(_MSVC_LANG) && _MSVC_LANG >= 201103L)
#define BURIN_INSTANCE_STATIC_ASSERT(cond, msg) static_assert((cond), msg)
#endif

#ifdef BURIN_INSTANCE_STATIC_ASSERT
BURIN_INSTANCE_STATIC_ASSERT(sizeof(BurinInstance) == BURIN_INSTANCE_BYTES, "BurinInstance must be 128 bytes");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, rect) == 0, "BurinInstance.rect offset must be 0");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, radii) == 16, "BurinInstance.radii offset must be 16");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, fill_rgba) == 32, "BurinInstance.fill_rgba offset must be 32");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, border_rgba) == 48, "BurinInstance.border_rgba offset must be 48");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, shadow_rgba) == 64, "BurinInstance.shadow_rgba offset must be 64");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, clip_rect) == 80, "BurinInstance.clip_rect offset must be 80");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, border_width) == 96, "BurinInstance.border_width offset must be 96");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, shadow_blur) == 100, "BurinInstance.shadow_blur offset must be 100");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, shadow_offset_x) == 104, "BurinInstance.shadow_offset_x offset must be 104");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, shadow_offset_y) == 108, "BurinInstance.shadow_offset_y offset must be 108");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, kind) == 112, "BurinInstance.kind offset must be 112");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, flags) == 116, "BurinInstance.flags offset must be 116");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, node_id) == 120, "BurinInstance.node_id offset must be 120");
BURIN_INSTANCE_STATIC_ASSERT(offsetof(BurinInstance, z_order) == 124, "BurinInstance.z_order offset must be 124");
#undef BURIN_INSTANCE_STATIC_ASSERT
#endif

#ifdef __cplusplus
}
#endif

#endif /* BURIN_INSTANCE_H */
