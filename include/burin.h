#ifndef BURIN_H
#define BURIN_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct BurinHandle BurinHandle;

/* Fixed 128-byte uber-quad draw record shared with Metal and WGSL shaders. */
typedef struct BurinInstance {
    float rect[4];
    float radii[4];
    float fill_rgba[4];
    float border_rgba[4];
    float shadow_rgba[4];
    float clip_rect[4];
    float border_width;
    float shadow_blur;
    float shadow_offset_x;
    float shadow_offset_y;
    uint32_t kind;
    uint32_t flags;
    uint32_t node_id;
    uint32_t z_order;
} BurinInstance;

BurinHandle *burin_kernel_create(uint32_t width, uint32_t height);
void burin_kernel_destroy(BurinHandle *handle);

/* Ingests a single 128-byte checksummed binary wire command. Returns 0 on success. */
int32_t burin_kernel_ingest(BurinHandle *handle, const uint8_t *cmd_bytes_128);

/* Advances the kernel by dt_ns nanoseconds and returns the emitted instance count. */
uint32_t burin_kernel_step(BurinHandle *handle, uint64_t dt_ns);

/* Returns a read-only pointer to the contiguous 128-byte Instance array. */
const BurinInstance *burin_kernel_draw_list_ptr(BurinHandle *handle);

/* Rasterizes the current draw list into a caller-owned RGBA8 buffer; returns 64-bit FNV-1a hash. */
uint64_t burin_kernel_rasterize_rgba(
    BurinHandle *handle,
    uint8_t *out_rgba,
    uint32_t width,
    uint32_t height
);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_H */
