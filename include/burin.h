#ifndef BURIN_H
#define BURIN_H

#include <stddef.h>
#include <stdint.h>

#include "burin_instance.h"

#ifdef __cplusplus
extern "C" {
#endif

/* =========================================================================
 * Etch v1 Wire Protocol Constants
 * ========================================================================= */

#define BURIN_ETCH_MAGIC       0x45544348U /* "ETCH" */
#define BURIN_ETCH_VERSION     1U
#define BURIN_ETCH_FRAME_BYTES 128U

/* Node flags for BURIN_OP_UPSERT_NODE */
#define BURIN_FLAG_FILL_W         (1U << 0)
#define BURIN_FLAG_FILL_H         (1U << 1)
#define BURIN_FLAG_JUSTIFY_CENTER (1U << 2)
#define BURIN_FLAG_CLIP_CHILDREN  (1U << 3)
#define BURIN_FLAG_FOCUSABLE      (1U << 4)
#define BURIN_FLAG_CHECKED        (1U << 5)

/* Surface flags */
#define BURIN_SURFACE_FLAG_VISIBLE (1U << 0)
#define BURIN_SURFACE_FLAG_FOCUSED (1U << 1)

/* NodeInfo response flags */
#define BURIN_NODE_INFO_FOCUSABLE (1U << 0)
#define BURIN_NODE_INFO_CHECKED   (1U << 1)
#define BURIN_NODE_INFO_FOCUSED   (1U << 2)

typedef enum BurinOpcode {
    BURIN_OP_NOOP                    = 0,
    BURIN_OP_SET_VIEWPORT            = 1,
    BURIN_OP_UPSERT_NODE             = 2,
    BURIN_OP_REMOVE_NODE             = 3,
    BURIN_OP_SET_SPRING_TARGET       = 4,
    BURIN_OP_POINTER_EVENT           = 5,
    BURIN_OP_COMMIT_FRAME            = 6,
    BURIN_OP_RESET_TREE              = 7,
    BURIN_OP_CREATE_SURFACE          = 8,
    BURIN_OP_DESTROY_SURFACE         = 9,
    BURIN_OP_FOCUS_SURFACE           = 10,
    BURIN_OP_QUERY_TREE              = 11,
    BURIN_OP_INVOKE_NODE             = 12,
    BURIN_OP_REPLAY_SEEK             = 13,
    BURIN_OP_ATTACH_EXTERNAL_SURFACE = 14,
    BURIN_OP_FORWARD_INPUT           = 15,
    BURIN_OP_SET_SURFACE_BOUNDS      = 16,
    BURIN_OP_TILE_SURFACES           = 17
} BurinOpcode;

typedef enum BurinSpringField {
    BURIN_SPRING_POS_X  = 0,
    BURIN_SPRING_POS_Y  = 1,
    BURIN_SPRING_WIDTH  = 2,
    BURIN_SPRING_HEIGHT = 3,
    BURIN_SPRING_FILL_R = 4,
    BURIN_SPRING_FILL_G = 5,
    BURIN_SPRING_FILL_B = 6,
    BURIN_SPRING_FILL_A = 7
} BurinSpringField;

typedef enum BurinPointerKind {
    BURIN_POINTER_MOVE = 0,
    BURIN_POINTER_DOWN = 1,
    BURIN_POINTER_UP   = 2
} BurinPointerKind;

typedef enum BurinActionKind {
    BURIN_ACTION_CLICK     = 0,
    BURIN_ACTION_TOGGLE    = 1,
    BURIN_ACTION_FOCUS     = 2,
    BURIN_ACTION_SET_VALUE = 3,
    BURIN_ACTION_SCROLL    = 4
} BurinActionKind;

typedef enum BurinSurfaceKind {
    BURIN_SURFACE_NATIVE_ETCH      = 0,
    BURIN_SURFACE_EXTERNAL_TEXTURE = 1,
    BURIN_SURFACE_EXTERNAL_WINDOW  = 2
} BurinSurfaceKind;

typedef enum BurinTileMode {
    BURIN_TILE_HORIZONTAL_SPLIT = 0,
    BURIN_TILE_VERTICAL_SPLIT   = 1,
    BURIN_TILE_MASTER_STACK     = 2,
    BURIN_TILE_GRID             = 3
} BurinTileMode;

typedef enum BurinInputKind {
    BURIN_INPUT_POINTER_MOVE = 0,
    BURIN_INPUT_POINTER_DOWN = 1,
    BURIN_INPUT_POINTER_UP   = 2,
    BURIN_INPUT_SCROLL       = 3,
    BURIN_INPUT_KEY_DOWN     = 4,
    BURIN_INPUT_KEY_UP       = 5,
    BURIN_INPUT_TEXT         = 6
} BurinInputKind;

typedef enum BurinResponseKind {
    BURIN_RESP_ACK             = 0,
    BURIN_RESP_ERR             = 1,
    BURIN_RESP_NODE_INFO       = 2,
    BURIN_RESP_ACTION_EVENT    = 3,
    BURIN_RESP_SURFACE_INFO    = 4,
    BURIN_RESP_INPUT_FORWARDED = 5
} BurinResponseKind;

typedef enum BurinErrorCode {
    BURIN_ERR_NONE               = 0,
    BURIN_ERR_INVALID_FRAME      = 1,
    BURIN_ERR_SURFACE_NOT_FOUND  = 2,
    BURIN_ERR_SURFACE_TABLE_FULL = 3,
    BURIN_ERR_NODE_NOT_FOUND     = 4,
    BURIN_ERR_OUT_OF_RANGE       = 5,
    BURIN_ERR_OUTBOX_FULL        = 6,
    BURIN_ERR_KERNEL_ERROR       = 7,
    BURIN_ERR_INVALID_ENUM       = 8
} BurinErrorCode;

/* =========================================================================
 * Fixed 16-byte Wire Headers & 128-byte Etch Frame Envelope
 * ========================================================================= */

typedef struct BurinCommandHeader {
    uint32_t magic;
    uint16_t version;
    uint16_t opcode;
    uint32_t seq;
    uint32_t checksum;
} BurinCommandHeader;

typedef struct BurinResponseHeader {
    uint32_t magic;
    uint16_t version;
    uint16_t kind;
    uint32_t seq;
    uint32_t checksum;
} BurinResponseHeader;

typedef struct BurinFrame {
    BurinCommandHeader header;
    uint8_t payload[112];
} BurinFrame;

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(BurinCommandHeader) == 16, "BurinCommandHeader must be 16 bytes");
_Static_assert(sizeof(BurinResponseHeader) == 16, "BurinResponseHeader must be 16 bytes");
_Static_assert(sizeof(BurinFrame) == 128, "BurinFrame must be 128 bytes");
#elif defined(__cplusplus) && __cplusplus >= 201103L
static_assert(sizeof(BurinCommandHeader) == 16, "BurinCommandHeader must be 16 bytes");
static_assert(sizeof(BurinResponseHeader) == 16, "BurinResponseHeader must be 16 bytes");
static_assert(sizeof(BurinFrame) == 128, "BurinFrame must be 128 bytes");
#endif

/* =========================================================================
 * 128-byte Binary DOM Patch Record (matches src/etch_dom_patch.zig)
 * ========================================================================= */

#define BURIN_DOM_PATCH_MAGIC          0xB0D7U
#define BURIN_DOM_PATCH_BYTES          128U
#define BURIN_DOM_PATCH_MAX_TEXT       92U

#define BURIN_DOM_PATCH_FLAG_CHECKED   (1U << 0)
#define BURIN_DOM_PATCH_FLAG_FOCUSABLE (1U << 1)
#define BURIN_DOM_PATCH_FLAG_FOCUSED   (1U << 2)

typedef enum BurinDomPatchOp {
    BURIN_DOM_PATCH_OP_NOOP           = 0,
    BURIN_DOM_PATCH_OP_SET_TEXT       = 1,
    BURIN_DOM_PATCH_OP_SET_CHECKED    = 2,
    BURIN_DOM_PATCH_OP_SET_FOCUS      = 3,
    BURIN_DOM_PATCH_OP_SET_RECT       = 4,
    BURIN_DOM_PATCH_OP_INSERT_NODE    = 5,
    BURIN_DOM_PATCH_OP_REMOVE_NODE    = 6,
    BURIN_DOM_PATCH_OP_SET_HREF       = 7,
    BURIN_DOM_PATCH_OP_PUSH_ROUTE     = 8,
    BURIN_DOM_PATCH_OP_REPLACE_ROUTE  = 9,
    BURIN_DOM_PATCH_OP_MOUNT_ISLAND   = 10,
    BURIN_DOM_PATCH_OP_RESYNC         = 11,
    BURIN_DOM_PATCH_OP_REMOVE_SURFACE = 12
} BurinDomPatchOp;

typedef struct BurinDomPatch {
    uint16_t magic;
    uint8_t  op;
    uint8_t  role;
    uint32_t node_id;
    uint32_t parent_id;
    uint32_t surface_id;
    float    rect[4];
    uint8_t  flags;
    uint8_t  text_len;
    uint8_t  _pad[2];
    uint8_t  text[BURIN_DOM_PATCH_MAX_TEXT];
} BurinDomPatch;

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(BurinDomPatch) == 128, "BurinDomPatch must be 128 bytes");
#elif defined(__cplusplus) && __cplusplus >= 201103L
static_assert(sizeof(BurinDomPatch) == 128, "BurinDomPatch must be 128 bytes");
#endif

/* =========================================================================
 * Opaque Handles
 * ========================================================================= */

typedef enum BurinFontWeight {
    BURIN_FONT_REGULAR  = 0,
    BURIN_FONT_MEDIUM   = 1,
    BURIN_FONT_SEMIBOLD = 2,
    BURIN_FONT_BOLD     = 3
} BurinFontWeight;

typedef struct BurinHandle      BurinHandle;
typedef struct EtchHandle       EtchHandle;
typedef struct BurinAtlasHandle BurinAtlasHandle;
typedef struct BurinImageAtlasHandle BurinImageAtlasHandle;

/* =========================================================================
 * Kernel C-ABI (Low-Level Rendering Kernel)
 * ========================================================================= */

BurinHandle *burin_kernel_create(uint32_t width, uint32_t height);
void         burin_kernel_destroy(BurinHandle *handle);
int32_t      burin_kernel_ingest(BurinHandle *handle, const uint8_t *cmd_bytes);
uint32_t     burin_kernel_step(BurinHandle *handle, uint64_t dt_ns);
const BurinInstance *burin_kernel_draw_list_ptr(BurinHandle *handle);

/* Reverse painter's-order hit test over a BurinInstance[] slice.
 * Returns the topmost non-zero node_id at (x, y), or 0 on miss, modal occlusion
 * (opaque zero-node_id rect or backdrop-blur instance), invalid BurinInstance
 * record, instance_count exceeding UINT32_MAX or ptrdiff_t/address bounds, or
 * invalid input. */
uint32_t burin_hit_test_instances(
    const BurinInstance *instances_ptr,
    size_t               instance_count,
    float                x,
    float                y
);
uint64_t     burin_kernel_rasterize_rgba(
    BurinHandle *handle,
    uint8_t     *out_rgba,
    uint32_t     width,
    uint32_t     height
);
uint64_t     burin_kernel_rasterize_bgra_premul(
    BurinHandle *handle,
    uint8_t     *out_bgra,
    uint32_t     width,
    uint32_t     height,
    float        clear_a
);
uint64_t     burin_kernel_rasterize_bgra_premul_with_atlas(
    BurinHandle            *handle,
    const BurinAtlasHandle *atlas,
    uint8_t                *out_bgra,
    uint32_t                width,
    uint32_t                height,
    float                   scale_factor,
    float                   clear_a
);
uint64_t     burin_rasterize_instances_bgra_premul(
    const BurinInstance    *instances_ptr,
    uint32_t                instance_count,
    const BurinAtlasHandle *atlas,
    uint8_t                *out_bgra,
    uint32_t                width,
    uint32_t                height,
    float                   scale_factor,
    float                   clear_r,
    float                   clear_g,
    float                   clear_b,
    float                   clear_a
);
/* Rasterizes an explicit BurinInstance[] slice into out_rgba as 8-bit straight RGBA.
 * out_rgba must reference at least width * height * 4 writable bytes (the function cannot
 * verify the caller's allocation size). instances_ptr may be NULL when instance_count is 0.
 * Returns the 64-bit FNV-1a framebuffer hash, or 0 on rejected input. */
uint64_t     burin_rasterize_instances_rgba(
    const BurinInstance    *instances_ptr,
    uint32_t                instance_count,
    const BurinAtlasHandle *atlas,
    uint8_t                *out_rgba,
    uint32_t                width,
    uint32_t                height,
    float                   scale_factor,
    float                   clear_r,
    float                   clear_g,
    float                   clear_b,
    float                   clear_a
);
/* Identical validation and RGBA pixels without hashing the framebuffer.
 * Returns 1 on success, 0 on rejected input. */
int          burin_rasterize_instances_rgba_for_display(
    const BurinInstance    *instances_ptr,
    uint32_t                instance_count,
    const BurinAtlasHandle *atlas,
    uint8_t                *out_rgba,
    uint32_t                width,
    uint32_t                height,
    float                   scale_factor,
    float                   clear_r,
    float                   clear_g,
    float                   clear_b,
    float                   clear_a
);

/* Same as burin_rasterize_instances_bgra_premul / burin_rasterize_instances_rgba, plus an
 * optional image atlas sampled by BURIN_INSTANCE_KIND_IMAGE instances. atlas and images may each be
 * NULL; both are only read. With images == NULL the result is identical to the legacy call.
 * Returns 0 on NULL output, invalid dimensions, a malformed BurinInstance, or a nonzero
 * instance_count with NULL instances_ptr. */
uint64_t     burin_rasterize_instances_bgra_premul_with_atlases(
    const BurinInstance         *instances_ptr,
    uint32_t                     instance_count,
    const BurinAtlasHandle      *atlas,
    const BurinImageAtlasHandle *images,
    uint8_t                     *out_bgra,
    uint32_t                     width,
    uint32_t                     height,
    float                        scale_factor,
    float                        clear_r,
    float                        clear_g,
    float                        clear_b,
    float                        clear_a
);
uint64_t     burin_rasterize_instances_rgba_with_atlases(
    const BurinInstance         *instances_ptr,
    uint32_t                     instance_count,
    const BurinAtlasHandle      *atlas,
    const BurinImageAtlasHandle *images,
    uint8_t                     *out_rgba,
    uint32_t                     width,
    uint32_t                     height,
    float                        scale_factor,
    float                        clear_r,
    float                        clear_g,
    float                        clear_b,
    float                        clear_a
);
/* Identical validation and RGBA pixels to burin_rasterize_instances_rgba_with_atlases without
 * hashing the framebuffer. Returns 1 on success, 0 on rejected input. */
int          burin_rasterize_instances_rgba_for_display_with_atlases(
    const BurinInstance         *instances_ptr,
    uint32_t                     instance_count,
    const BurinAtlasHandle      *atlas,
    const BurinImageAtlasHandle *images,
    uint8_t                     *out_rgba,
    uint32_t                     width,
    uint32_t                     height,
    float                        scale_factor,
    float                        clear_r,
    float                        clear_g,
    float                        clear_b,
    float                        clear_a
);

/* =========================================================================
 * Multi-Weight HiDPI Glyph Atlas C-ABI (Host Font & Glyph Injection Seam)
 * ========================================================================= */

BurinAtlasHandle *burin_atlas_create(void);
void              burin_atlas_destroy(BurinAtlasHandle *atlas);

/* Sets the HiDPI scale factor ([0.5, 4.0]). Returns 0 on success. */
int32_t           burin_atlas_set_scale_factor(BurinAtlasHandle *atlas, float scale_factor);

/* Loads a caller-supplied TrueType (.ttf) binary slice into a BurinFontWeight slot.
 * Zero I/O inside the kernel; the caller may free ttf_bytes immediately after return.
 * Returns 0 on success, -1 on null/empty, -2 on invalid weight, -3 on parse error. */
int32_t           burin_atlas_load_ttf_slice(
    BurinAtlasHandle *atlas,
    uint8_t           weight,
    const uint8_t    *ttf_bytes,
    uint32_t          ttf_len
);

/* Injects a host-rasterized R8 coverage bitmap (e.g., DirectWrite/GDI or CoreText).
 * Returns 0 on success, -1 on null, -2 on invalid weight/codepoint, -3 on invalid dims, -4 on atlas full. */
int32_t           burin_atlas_upload_glyph(
    BurinAtlasHandle *atlas,
    uint32_t          codepoint,
    uint16_t          px_height,
    uint8_t           weight,
    uint16_t          width,
    uint16_t          height,
    float             advance,
    const uint8_t    *pixels_r8,
    uint32_t          stride
);

/* Measures the logical pixel width of UTF-8 text_utf8[0..text_len] at px_height and weight. */
float             burin_atlas_measure_text(
    const BurinAtlasHandle *atlas,
    const uint8_t          *text_utf8,
    uint32_t                text_len,
    uint16_t                px_height,
    uint8_t                 weight
);

/* Appends glyph BurinInstance records for UTF-8 text_utf8[0..text_len] into
 * out_instances[*io_count .. max_instances], advancing *io_count.
 * Returns 0 on success, -1 on null input, -2 on invalid weight/size/color,
 * -3 on instance buffer full, or -4 on atlas capacity full. */
int32_t           burin_atlas_emit_text(
    BurinAtlasHandle *atlas,
    BurinInstance    *out_instances,
    uint32_t          max_instances,
    uint32_t         *io_count,
    const uint8_t    *text_utf8,
    uint32_t          text_len,
    float             x,
    float             y,
    uint16_t          px_height,
    uint8_t           weight,
    float             r,
    float             g,
    float             b,
    float             a
);

/* Read-only pointer to the R8 coverage glyph atlas texture (`out_w * out_h` bytes) and its
 * monotonic generation counter so GPU hosts (Metal/GLES3/WebGPU) only re-upload on change. */
const uint8_t    *burin_atlas_pixels_r8(
    const BurinAtlasHandle *atlas,
    uint32_t               *out_w,
    uint32_t               *out_h,
    uint32_t               *out_generation
);

/* =========================================================================
 * Fixed-Capacity RGBA8 Image Atlas C-ABI (matches src/image_atlas.zig)
 * ========================================================================= */

#define BURIN_IMAGE_ATLAS_W 512U
#define BURIN_IMAGE_ATLAS_H 512U

/* Texel rectangle inside the image atlas (not normalized). */
typedef struct BurinImageRegion {
    uint16_t x;
    uint16_t y;
    uint16_t w;
    uint16_t h;
} BurinImageRegion;

#if defined(__STDC_VERSION__) && __STDC_VERSION__ >= 201112L
_Static_assert(sizeof(BurinImageRegion) == 8, "BurinImageRegion must be 8 bytes");
#elif defined(__cplusplus) && __cplusplus >= 201103L
static_assert(sizeof(BurinImageRegion) == 8, "BurinImageRegion must be 8 bytes");
#endif

/* Ownership: burin_image_atlas_create returns a C-owned handle that the caller must release
 * exactly once with burin_image_atlas_destroy. Zig embedders may instead pass a read-only
 * borrow of their own atlas (c_api.borrowImageAtlas) to the same functions without copying;
 * a borrowed handle must never be destroyed, reset, or uploaded to. */
BurinImageAtlasHandle *burin_image_atlas_create(void);
void                   burin_image_atlas_destroy(BurinImageAtlasHandle *atlas);

/* Clears every image in place and advances the generation. Previously returned regions become stale. */
void                   burin_image_atlas_reset(BurinImageAtlasHandle *atlas);

/* Uploads tightly packed straight RGBA8 rgba[0 .. width * height * 4] and writes its texel
 * rectangle to *out_region. Identical content and size returns the existing region without
 * advancing the generation.
 * Returns 0 on success, -1 on NULL atlas/rgba/out_region, -2 on invalid or oversized dimensions,
 * -3 when rgba_len is too short, or -4 when the atlas is full. Nothing is modified on failure. */
int32_t                burin_image_atlas_upload_rgba(
    BurinImageAtlasHandle *atlas,
    uint32_t               width,
    uint32_t               height,
    const uint8_t         *rgba,
    size_t                 rgba_len,
    BurinImageRegion      *out_region
);

/* Borrowed pointer to the straight RGBA8 atlas texture (BURIN_IMAGE_ATLAS_W * BURIN_IMAGE_ATLAS_H * 4
 * bytes), valid until the next upload, reset, or destroy of that atlas. out_width, out_height, and
 * out_generation are optional. Cache by atlas identity and generation.
 * Serialize mutations and destruction against reads. Copy bytes before asynchronous GPU use.
 * Returns NULL on NULL atlas. */
const uint8_t         *burin_image_atlas_pixels_rgba(
    const BurinImageAtlasHandle *atlas,
    uint32_t                    *out_width,
    uint32_t                    *out_height,
    uint32_t                    *out_generation
);

/* Embedded single-source GPU uber-quad shaders (null-terminated UTF-8, byte length in *out_len). */
const uint8_t    *burin_shader_metal_uber(uint32_t *out_len);
const uint8_t    *burin_shader_gles3_vertex(uint32_t *out_len);
const uint8_t    *burin_shader_gles3_fragment(uint32_t *out_len);

/* =========================================================================
 * Etch v1 Semantic Compositor C-ABI
 * ========================================================================= */

EtchHandle *burin_etch_create(uint32_t width, uint32_t height);
void        burin_etch_destroy(EtchHandle *handle);

/* Dispatches a 128-byte verified Etch command frame.
 * Returns >= 0 (emitted response frame count, including BURIN_RESP_ERR frames for
 * semantically rejected commands), -1 on null handle, -2 on wire decode/verify failure,
 * or -3 on outbox full (retry after popping responses). */
int32_t     burin_etch_dispatch(EtchHandle *handle, const uint8_t *cmd_bytes);

/* Pops the next 128-byte Etch response frame into out_bytes.
 * Returns 1 if popped, 0 if empty, -1 on null handle. */
int32_t     burin_etch_pop_response(EtchHandle *handle, uint8_t *out_bytes);

/* Returns the deterministic 64-bit FNV-1a semantic state hash. */
uint64_t    burin_etch_state_hash(EtchHandle *handle);

/* Writes the Etch semantic JSON snapshot into out_buf[0..out_cap].
 * Returns bytes written, or 0 on error. */
uint32_t    burin_etch_semantic_json(EtchHandle *handle, uint8_t *out_buf, uint32_t out_cap);

/* Writes a semantic, accessible HTML5 pre-render of the Etch compositor tree into out_buf[0..out_cap].
 * Returns bytes written, or 0 on error. */
uint32_t    burin_etch_semantic_html(EtchHandle *handle, uint8_t *out_buf, uint32_t out_cap);

/* Drains up to (out_cap / 128) 128-byte binary BurinDomPatch frames into out_buf[0..out_cap].
 * Returns total bytes written (always a multiple of 128).
 * If a drained frame has op == BURIN_DOM_PATCH_OP_RESYNC (emitted after ring overflow,
 * BURIN_OP_RESET_TREE, or BURIN_OP_REPLAY_SEEK), the host must re-synchronize its DOM tree
 * from burin_etch_semantic_html() or burin_etch_semantic_json(). */
uint32_t    burin_etch_drain_dom_patches(EtchHandle *handle, uint8_t *out_buf, uint32_t out_cap);

/* Updates the deterministic URL route and emits a binary History patch.
 * Routes are limited to BURIN_DOM_PATCH_MAX_TEXT (92) bytes and must begin with '/' (not '//').
 * Returns 0 on success, -1 on null handle/ptr, -2 on invalid or overlong route path. */
int32_t     burin_etch_navigate(EtchHandle *handle, const uint8_t *path_ptr, uint32_t path_len, uint8_t replace);

/* Copies the current Etch URL route path into out_buf[0..out_cap]. Returns bytes written (0 on error). */
uint32_t    burin_etch_route(EtchHandle *handle, uint8_t *out_buf, uint32_t out_cap);

/* Associates a validated crawlable href URL with an existing Role.link node (must be upserted first)
 * and emits a BURIN_DOM_PATCH_OP_SET_HREF patch.
 * Hrefs are limited to BURIN_DOM_PATCH_MAX_TEXT (92) bytes and must begin with '/' (not '//'), '#',
 * 'http://', or 'https://'.
 * Returns 0 on success, -1 on null handle/ptr, -2 on invalid or overlong URL, -3 on table full,
 * or -4 if node_id does not exist or does not have Role.link. */
int32_t     burin_etch_set_node_href(EtchHandle *handle, uint32_t node_id, const uint8_t *href_ptr, uint32_t href_len);



/* =========================================================================
 * Platform Idiom & Desktop Ergonomics C-ABI (matches src/platform.zig)
 * ========================================================================= */

#ifndef BURIN_MOD_SHIFT
#define BURIN_MOD_SHIFT (1U << 0)
#define BURIN_MOD_CTRL  (1U << 1)
#define BURIN_MOD_ALT   (1U << 2)
#define BURIN_MOD_SUPER (1U << 3)
#endif

typedef enum BurinPlatformIdiom {
    BURIN_IDIOM_MACOS_AQUA        = 0,
    BURIN_IDIOM_WINDOWS_FLUENT    = 1,
    BURIN_IDIOM_LINUX_FREEDESKTOP = 2,
    BURIN_IDIOM_WEB_DOM           = 3
} BurinPlatformIdiom;

typedef enum BurinDesktopSurfaceRole {
    BURIN_SURFACE_ROLE_PRIMARY_WINDOW     = 0,
    BURIN_SURFACE_ROLE_HUD_PANEL          = 1,
    BURIN_SURFACE_ROLE_POPOVER_FLYOUT     = 2,
    BURIN_SURFACE_ROLE_STATUS_MENU_POPUP  = 3,
    BURIN_SURFACE_ROLE_INSPECTOR_UTILITY  = 4
} BurinDesktopSurfaceRole;

typedef enum BurinShortcutKey {
    BURIN_KEY_NONE           = 0,
    BURIN_KEY_A              = 1,
    BURIN_KEY_C              = 2,
    BURIN_KEY_V              = 3,
    BURIN_KEY_X              = 4,
    BURIN_KEY_Z              = 5,
    BURIN_KEY_Y              = 6,
    BURIN_KEY_W              = 7,
    BURIN_KEY_Q              = 8,
    BURIN_KEY_I              = 9,
    BURIN_KEY_COMMA          = 10,
    BURIN_KEY_BACKSPACE      = 11,
    BURIN_KEY_DELETE_FORWARD = 12,
    BURIN_KEY_ARROW_LEFT     = 13,
    BURIN_KEY_ARROW_RIGHT    = 14,
    BURIN_KEY_HOME           = 15,
    BURIN_KEY_END            = 16
} BurinShortcutKey;

typedef enum BurinShortcutAction {
    BURIN_SHORTCUT_COPY                 = 0,
    BURIN_SHORTCUT_CUT                  = 1,
    BURIN_SHORTCUT_PASTE                = 2,
    BURIN_SHORTCUT_UNDO                 = 3,
    BURIN_SHORTCUT_REDO                 = 4,
    BURIN_SHORTCUT_SELECT_ALL           = 5,
    BURIN_SHORTCUT_DELETE_WORD_BACKWARD = 6,
    BURIN_SHORTCUT_DELETE_WORD_FORWARD  = 7,
    BURIN_SHORTCUT_DELETE_LINE_BACKWARD = 8,
    BURIN_SHORTCUT_MOVE_WORD_LEFT       = 9,
    BURIN_SHORTCUT_MOVE_WORD_RIGHT      = 10,
    BURIN_SHORTCUT_SELECT_WORD_LEFT     = 11,
    BURIN_SHORTCUT_SELECT_WORD_RIGHT    = 12,
    BURIN_SHORTCUT_MOVE_LINE_START      = 13,
    BURIN_SHORTCUT_MOVE_LINE_END        = 14,
    BURIN_SHORTCUT_SELECT_LINE_START    = 15,
    BURIN_SHORTCUT_SELECT_LINE_END      = 16,
    BURIN_SHORTCUT_CLOSE_SURFACE        = 17,
    BURIN_SHORTCUT_QUIT_APP             = 18,
    BURIN_SHORTCUT_OPEN_PREFERENCES     = 19,
    BURIN_SHORTCUT_TOGGLE_INSPECTOR     = 20
} BurinShortcutAction;

typedef enum BurinChromeMetricIndex {
    BURIN_CHROME_TITLEBAR_HEIGHT_PX         = 0,
    BURIN_CHROME_LEADING_CONTROLS_INSET_PX  = 1,
    BURIN_CHROME_TRAILING_CONTROLS_INSET_PX = 2,
    BURIN_CHROME_CORNER_RADIUS_PX           = 3,
    BURIN_CHROME_RESIZE_BORDER_PX           = 4
} BurinChromeMetricIndex;

uint8_t burin_platform_native_idiom(void);
int32_t burin_platform_resolve_shortcut(uint8_t idiom_ordinal, uint8_t mods, uint8_t key_ordinal);
int32_t burin_platform_dialog_confirm_first(uint8_t idiom_ordinal);

/* Writes 5 physical-pixel floats scaled by scale_factor (clamped to [0.5, 4.0]) into out_metrics_5[0..5]
 * indexed by BurinChromeMetricIndex:
 *   [0] = titlebar_height_px
 *   [1] = leading_controls_inset_px
 *   [2] = trailing_controls_inset_px
 *   [3] = corner_radius_px
 *   [4] = resize_border_px
 * Returns 0 on success, -1 if out_metrics_5 is NULL, -2 on invalid idiom_ordinal, -3 on invalid surface_role_ordinal. */
int32_t burin_platform_chrome_metrics(
    uint8_t idiom_ordinal,
    uint8_t surface_role_ordinal,
    float   scale_factor,
    float  *out_metrics_5
);


/* =========================================================================
 * Tray Placement & Generation-Stamped ActionSurface C-ABI (matches src/platform.zig & src/a11y.zig)
 * ========================================================================= */

typedef struct BurinActionSurfaceHandle BurinActionSurfaceHandle;

typedef struct BurinRect {
    int32_t left;
    int32_t top;
    int32_t right;
    int32_t bottom;
} BurinRect;

typedef struct BurinMonitorDesc {
    BurinRect monitor_rect;
    BurinRect work_area;
    float     scale_factor;
    int32_t   is_primary;
} BurinMonitorDesc;

typedef struct BurinTrayPlacement {
    int32_t  x;
    int32_t  y;
    uint32_t phys_width;
    uint32_t phys_height;
    uint32_t logical_width;
    uint32_t logical_height;
    int64_t  inset_phys_x;
    int64_t  inset_phys_y;
    float    scale_factor;
} BurinTrayPlacement;

typedef struct BurinActionDesc {
    uint32_t    action_id;
    const char *label_utf8;
    uint8_t     enabled;
    uint8_t     focused;
    uint8_t     checked;
    uint8_t     reserved;
    float       x;
    float       y;
    float       width;
    float       height;
} BurinActionDesc;

typedef struct BurinActionItem {
    uint32_t action_id;
    uint8_t  enabled;
    uint8_t  focused;
    uint8_t  checked;
    uint8_t  label_len;
    char     label_utf8[64];
    float    x;
    float    y;
    float    width;
    float    height;
} BurinActionItem;

typedef struct BurinActionEvent {
    uint32_t surface_id;
    uint32_t action_id;
    uint64_t generation;
    float    logical_x;
    float    logical_y;
    uint8_t  source;
    uint8_t  reserved[3];
} BurinActionEvent;

int32_t burin_win32_compute_tray_placement(
    const BurinRect    *primary_work_area,
    float               primary_scale,
    uint32_t            logical_width,
    uint32_t            logical_height,
    uint32_t            logical_inset_px,
    BurinTrayPlacement *out_placement
);

int32_t burin_win32_resolve_tray_placement(
    const BurinMonitorDesc *monitors,
    size_t                  monitor_count,
    int32_t                 pointer_x,
    int32_t                 pointer_y,
    uint32_t                logical_width,
    uint32_t                logical_height,
    uint32_t                logical_inset_px,
    BurinTrayPlacement     *out_placement
);

/* Creates a Zig-backed ActionSurface + SPSC ActionInbox handle for `surface_id` (0 defaults to 1).
 * Concurrency contract: `BurinActionSurfaceHandle` holds mutable surface state and a single-producer /
 * single-consumer invocation ring. Callers sharing a handle across threads (such as UIA COM threads
 * and the window/render thread) MUST externally serialize calls on the same handle (e.g., under an SRWLOCK).
 *
 * Return & source conventions:
 * - `burin_action_surface_publish`, `burin_action_surface_get_item`, `burin_action_surface_focus_by_id`,
 *   `burin_action_surface_invoke_*`, and `burin_action_surface_poll_validated` return `1` on success and `0` on failure.
 * - Passing `action_id == 0` to `burin_action_surface_focus_by_id` clears active focus and returns `0`.
 * - `source` values for `burin_action_surface_invoke_by_id`, `burin_action_surface_invoke_focused`, and
 *   `BurinActionEvent.source`: `0` = pointer (`BURIN_ACTION_SOURCE_POINTER`), `1` = keyboard
 *   (`BURIN_ACTION_SOURCE_KEYBOARD`), `2` = UIA Invoke (`BURIN_ACTION_SOURCE_UIA`). */
BurinActionSurfaceHandle *burin_action_surface_create(uint32_t surface_id);
void                      burin_action_surface_destroy(BurinActionSurfaceHandle *handle);
int32_t                   burin_action_surface_publish(
    BurinActionSurfaceHandle *handle,
    const BurinActionDesc    *actions,
    size_t                    action_count
);
uint64_t                  burin_action_surface_generation(const BurinActionSurfaceHandle *handle);
int32_t                   burin_action_surface_structure_changed(const BurinActionSurfaceHandle *handle);
uint32_t                  burin_action_surface_focused_id(const BurinActionSurfaceHandle *handle);
size_t                    burin_action_surface_count(const BurinActionSurfaceHandle *handle);
int32_t                   burin_action_surface_get_item(
    const BurinActionSurfaceHandle *handle,
    size_t                          index,
    BurinActionItem                *out_item
);
int32_t                   burin_action_surface_focus_by_id(BurinActionSurfaceHandle *handle, uint32_t action_id);
uint32_t                  burin_action_surface_navigate(BurinActionSurfaceHandle *handle, int32_t delta);
int32_t                   burin_action_surface_invoke_by_id(BurinActionSurfaceHandle *handle, uint32_t action_id, uint8_t source);
int32_t                   burin_action_surface_invoke_focused(BurinActionSurfaceHandle *handle, uint8_t source);
int32_t                   burin_action_surface_invoke_at_point(BurinActionSurfaceHandle *handle, float logical_x, float logical_y);
int32_t                   burin_action_surface_poll_validated(BurinActionSurfaceHandle *handle, BurinActionEvent *out_event);
uint64_t                  burin_action_surface_stale_rejected(const BurinActionSurfaceHandle *handle);
uint64_t                  burin_action_surface_dropped(const BurinActionSurfaceHandle *handle);

#ifdef __cplusplus
}
#endif

#endif /* BURIN_H */
