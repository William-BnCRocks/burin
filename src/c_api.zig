const std = @import("std");
const kernel_mod = @import("kernel.zig");
const etch_mod = @import("etch.zig");
const protocol = @import("protocol.zig");
const instance = @import("instance.zig");
const hit_test = @import("hit_test.zig");
const cpu_raster = @import("cpu_raster.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const ttf = @import("ttf.zig");
const theme = @import("theme.zig");
const layout = @import("layout.zig");
const dom_patch = @import("etch_dom_patch.zig");
const platform = @import("platform.zig");
const a11y = @import("a11y.zig");
const shader_gen = @import("shader_gen.zig");

/// Stable C-ABI handle for embedding Burin inside thin native OS shells
/// (macOS Metal/Cocoa, Win32, Wayland, or external language hosts).
pub const BurinHandle = opaque {};

/// Stable C-ABI handle for an Etch v1 semantic compositor session.
pub const EtchHandle = opaque {};

/// Stable C-ABI handle for a multi-weight HiDPI glyph atlas (zero-I/O TTF slice + host glyph upload seam).
pub const BurinAtlasHandle = opaque {};

/// Stable C-ABI handle for a fixed-capacity 512x512 straight RGBA8 `ImageAtlas`.
/// Handles from `burin_image_atlas_create` are C-owned and must be released with
/// `burin_image_atlas_destroy`. Handles from `borrowImageAtlas` are read-only borrows.
pub const BurinImageAtlasHandle = opaque {};

/// Texel rectangle of an uploaded image inside the image atlas (not normalized).
pub const BurinImageRegion = extern struct {
    x: u16,
    y: u16,
    w: u16,
    h: u16,
};

comptime {
    if (@sizeOf(BurinImageRegion) != 8) @compileError("BurinImageRegion must be 8 bytes");
}

/// Projects a Zig-owned `ImageAtlas` as a read-only C handle without copying.
/// The result is a BORROW: never pass it to `burin_image_atlas_destroy`,
/// `burin_image_atlas_reset`, or `burin_image_atlas_upload_rgba`. It stays valid
/// while `atlas` stays alive at the same address.
pub fn borrowImageAtlas(atlas: *const image_atlas_mod.ImageAtlas) *const BurinImageAtlasHandle {
    return @ptrCast(atlas);
}

const mobile_mod = @import("mobile.zig");
const mobile_trace = @import("mobile_trace.zig");

/// Stable C-ABI handle for a zero-allocation mobile runtime state container (iOS/Android).
pub const BurinMobileHandle = opaque {};

/// Stable C-ABI handle for a generation-stamped per-surface ActionSurface + ActionInbox(64).
pub const BurinActionSurfaceHandle = opaque {};

const MAX_VIEWPORT_DIM: u32 = @intFromFloat(layout.MAX_DIMENSION);

pub export fn burin_kernel_create(width: u32, height: u32) ?*BurinHandle {
    if (width == 0 or height == 0 or width > MAX_VIEWPORT_DIM or height > MAX_VIEWPORT_DIM) return null;
    const k = std.heap.page_allocator.create(kernel_mod.Kernel) catch return null;
    k.initInPlace(width, height);
    return @ptrCast(k);
}

pub export fn burin_kernel_destroy(handle: ?*BurinHandle) void {
    const h = handle orelse return;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    std.heap.page_allocator.destroy(k);
}

/// Ingests a single 128-byte binary command frame. Returns 0 on success, non-zero on error.
pub export fn burin_kernel_ingest(handle: ?*BurinHandle, cmd_bytes: [*]const u8) i32 {
    const h = handle orelse return -1;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    const frame: *const [128]u8 = @ptrCast(cmd_bytes);
    const cmd = protocol.Command.fromBytes(frame) catch return -2;
    k.ingest(&cmd) catch return -3;
    return 0;
}

/// Advances the kernel clock by dt_ns nanoseconds and returns the emitted instance count.
pub export fn burin_kernel_step(handle: ?*BurinHandle, dt_ns: u64) u32 {
    const h = handle orelse return 0;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    const summary = k.step(dt_ns);
    return summary.instance_count;
}

/// Returns a read-only pointer to the contiguous 128-byte Instance draw buffer.
pub export fn burin_kernel_draw_list_ptr(handle: ?*BurinHandle) ?[*]const instance.Instance {
    const h = handle orelse return null;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    return &k.instances;
}

/// Reverse painter's-order hit test over a caller-supplied `BurinInstance` slice.
/// Returns the topmost non-zero `node_id` at `(x, y)`, or `0` on miss, modal occlusion
/// (opaque zero-`node_id` rect or backdrop-blur instance), invalid `BurinInstance` record,
/// `instance_count` exceeding `UINT32_MAX` or `ptrdiff_t`/address bounds, or invalid input.
pub export fn burin_hit_test_instances(
    instances_ptr: ?[*]const instance.Instance,
    instance_count: usize,
    x: f32,
    y: f32,
) u32 {
    if (instance_count == 0) return 0;
    if (instance_count > std.math.maxInt(u32)) return 0;
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return 0;
    const ptr = instances_ptr orelse return 0;
    const total_bytes = std.math.mul(usize, instance_count, @sizeOf(instance.Instance)) catch return 0;
    if (total_bytes > std.math.maxInt(isize)) return 0;
    _ = std.math.add(usize, @intFromPtr(ptr), total_bytes) catch return 0;
    const slice = ptr[0..instance_count];
    for (slice) |*inst| {
        if (!inst.isValid()) return 0;
    }
    return hit_test.hitTest(slice, x, y) orelse 0;
}

/// Rasterizes the current draw list into a caller-owned RGBA8 pixel buffer and returns its 64-bit hash.
pub export fn burin_kernel_rasterize_rgba(
    handle: ?*BurinHandle,
    out_rgba: [*]u8,
    width: u32,
    height: u32,
) u64 {
    const h = handle orelse return 0;
    if (!validFramebufferDims(width, height)) return 0;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    const byte_len: usize = @as(usize, width) * @as(usize, height) * 4;
    var fb = cpu_raster.Framebuffer.init(width, height, out_rgba[0..byte_len]);
    cpu_raster.rasterize(&fb, k.drawList(), theme.DARK.bg);
    return fb.hash64();
}

fn validFramebufferDims(width: u32, height: u32) bool {
    return width != 0 and height != 0 and width <= cpu_raster.MAX_FB_DIM and height <= cpu_raster.MAX_FB_DIM;
}

/// Non-finite scale falls back to 1.0; finite scale clamps to `[0.5, 4.0]`.
fn sanitizeScale(scale_factor: f32) f32 {
    return if (std.math.isFinite(scale_factor)) std.math.clamp(scale_factor, 0.5, 4.0) else 1.0;
}

/// Non-finite channel falls back to `fallback`; finite channel clamps to `[0, 1]`.
fn sanitizeUnit(v: f32, fallback: f32) f32 {
    return if (std.math.isFinite(v)) std.math.clamp(v, 0.0, 1.0) else fallback;
}

/// Rasterizes the current draw list into a caller-owned premultiplied BGRA8 pixel buffer
/// (`B, G, R, A` in memory, ready for Win32 DIBs / layered transparent windows) and returns its 64-bit hash.
pub export fn burin_kernel_rasterize_bgra_premul(
    handle: ?*BurinHandle,
    out_bgra: [*]u8,
    width: u32,
    height: u32,
    clear_a: f32,
) u64 {
    const h = handle orelse return 0;
    if (!validFramebufferDims(width, height)) return 0;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    const byte_len: usize = @as(usize, width) * @as(usize, height) * 4;
    var fb = cpu_raster.Framebuffer.init(width, height, out_bgra[0..byte_len]);
    const clear: theme.Color = .{ theme.DARK.bg[0], theme.DARK.bg[1], theme.DARK.bg[2], sanitizeUnit(clear_a, 1.0) };
    cpu_raster.rasterize(&fb, k.drawList(), clear);
    fb.toBgraPremulInPlace();
    return fb.hash64();
}

/// Rasterizes the current draw list into a caller-owned premultiplied BGRA8 pixel buffer
/// with an optional multi-weight HiDPI glyph atlas and explicit DPI `scale_factor`.
pub export fn burin_kernel_rasterize_bgra_premul_with_atlas(
    handle: ?*BurinHandle,
    atlas_handle: ?*const BurinAtlasHandle,
    out_bgra: [*]u8,
    width: u32,
    height: u32,
    scale_factor: f32,
    clear_a: f32,
) u64 {
    const h = handle orelse return 0;
    if (!validFramebufferDims(width, height)) return 0;
    const k: *kernel_mod.Kernel = @ptrCast(@alignCast(h));
    const ga: ?*const atlas_mod.GlyphAtlas = if (atlas_handle) |ah| @ptrCast(@alignCast(ah)) else null;
    const byte_len: usize = @as(usize, width) * @as(usize, height) * 4;
    var fb = cpu_raster.Framebuffer.initScaled(width, height, sanitizeScale(scale_factor), out_bgra[0..byte_len]);
    const clear: theme.Color = .{ theme.DARK.bg[0], theme.DARK.bg[1], theme.DARK.bg[2], sanitizeUnit(clear_a, 1.0) };
    cpu_raster.rasterizeWithAtlas(&fb, k.drawList(), clear, ga, null);
    fb.toBgraPremulInPlace();
    return fb.hash64();
}

const InstanceRasterFormat = enum { rgba, bgra_premul };

/// Shared body of every `burin_rasterize_instances_*` export. Rejects bad dimensions,
/// a null output buffer, a nonzero count with null input, or any malformed `Instance`
/// before touching `out_pixels`. Both atlases are optional and only read.
/// With `hash` it returns the FNV-1a hash (0 on rejection); without, 1/0 and no FNV pass.
fn rasterizeInstances(
    comptime format: InstanceRasterFormat,
    comptime hash: bool,
    instances_ptr: ?[*]const instance.Instance,
    instance_count: u32,
    glyph_handle: ?*const BurinAtlasHandle,
    image_handle: ?*const BurinImageAtlasHandle,
    out_pixels: ?[*]u8,
    width: u32,
    height: u32,
    scale_factor: f32,
    clear_r: f32,
    clear_g: f32,
    clear_b: f32,
    clear_a: f32,
) if (hash) u64 else c_int {
    if (!validFramebufferDims(width, height)) return 0;
    const out = out_pixels orelse return 0;
    if (instance_count > 0 and instances_ptr == null) return 0;
    const slice: []const instance.Instance = if (instance_count > 0) instances_ptr.?[0..instance_count] else &.{};
    for (slice) |*inst| {
        if (!inst.isValid()) return 0;
    }
    const ga: ?*const atlas_mod.GlyphAtlas = if (glyph_handle) |gh| @ptrCast(@alignCast(gh)) else null;
    const ia: ?*const image_atlas_mod.ImageAtlas = if (image_handle) |ih| @ptrCast(@alignCast(ih)) else null;
    const byte_len: usize = @as(usize, width) * @as(usize, height) * 4;
    var fb = cpu_raster.Framebuffer.initScaled(width, height, sanitizeScale(scale_factor), out[0..byte_len]);
    const clear: theme.Color = .{
        sanitizeUnit(clear_r, 0.0),
        sanitizeUnit(clear_g, 0.0),
        sanitizeUnit(clear_b, 0.0),
        sanitizeUnit(clear_a, 1.0),
    };
    cpu_raster.rasterizeWithAtlases(&fb, slice, clear, ga, ia, null);
    if (format == .bgra_premul) fb.toBgraPremulInPlace();
    return if (hash) fb.hash64() else 1;
}

/// Rasterizes a caller-supplied slice of 128-byte `Instance` records directly into
/// premultiplied BGRA8 using an optional `GlyphAtlas` and HiDPI `scale_factor`.
pub export fn burin_rasterize_instances_bgra_premul(
    instances_ptr: ?[*]const instance.Instance,
    instance_count: u32,
    atlas_handle: ?*const BurinAtlasHandle,
    out_bgra: [*]u8,
    width: u32,
    height: u32,
    scale_factor: f32,
    clear_r: f32,
    clear_g: f32,
    clear_b: f32,
    clear_a: f32,
) u64 {
    return rasterizeInstances(.bgra_premul, true, instances_ptr, instance_count, atlas_handle, null, out_bgra, width, height, scale_factor, clear_r, clear_g, clear_b, clear_a);
}

/// Rasterizes a caller-supplied slice of 128-byte `Instance` records directly into
/// RGBA8 using an optional `GlyphAtlas` and HiDPI `scale_factor`.
pub export fn burin_rasterize_instances_rgba(
    instances_ptr: ?[*]const instance.Instance,
    instance_count: u32,
    atlas_handle: ?*const BurinAtlasHandle,
    out_rgba: [*]u8,
    width: u32,
    height: u32,
    scale_factor: f32,
    clear_r: f32,
    clear_g: f32,
    clear_b: f32,
    clear_a: f32,
) u64 {
    return rasterizeInstances(.rgba, true, instances_ptr, instance_count, atlas_handle, null, out_rgba, width, height, scale_factor, clear_r, clear_g, clear_b, clear_a);
}

/// Same validation and pixels as the hashed API, without the serial FNV pass.
pub export fn burin_rasterize_instances_rgba_for_display(
    instances_ptr: ?[*]const instance.Instance,
    instance_count: u32,
    atlas_handle: ?*const BurinAtlasHandle,
    out_rgba: [*]u8,
    width: u32,
    height: u32,
    scale_factor: f32,
    clear_r: f32,
    clear_g: f32,
    clear_b: f32,
    clear_a: f32,
) c_int {
    return rasterizeInstances(.rgba, false, instances_ptr, instance_count, atlas_handle, null, out_rgba, width, height, scale_factor, clear_r, clear_g, clear_b, clear_a);
}

/// `burin_rasterize_instances_bgra_premul` plus an optional `ImageAtlas` for `Kind.image`
/// instances. `images` may be C-owned or a `borrowImageAtlas` borrow; it is only read.
pub export fn burin_rasterize_instances_bgra_premul_with_atlases(
    instances_ptr: ?[*]const instance.Instance,
    instance_count: u32,
    atlas_handle: ?*const BurinAtlasHandle,
    images: ?*const BurinImageAtlasHandle,
    out_bgra: ?[*]u8,
    width: u32,
    height: u32,
    scale_factor: f32,
    clear_r: f32,
    clear_g: f32,
    clear_b: f32,
    clear_a: f32,
) u64 {
    return rasterizeInstances(.bgra_premul, true, instances_ptr, instance_count, atlas_handle, images, out_bgra, width, height, scale_factor, clear_r, clear_g, clear_b, clear_a);
}

/// `burin_rasterize_instances_rgba` plus an optional `ImageAtlas` for `Kind.image`
/// instances. `images` may be C-owned or a `borrowImageAtlas` borrow; it is only read.
pub export fn burin_rasterize_instances_rgba_with_atlases(
    instances_ptr: ?[*]const instance.Instance,
    instance_count: u32,
    atlas_handle: ?*const BurinAtlasHandle,
    images: ?*const BurinImageAtlasHandle,
    out_rgba: ?[*]u8,
    width: u32,
    height: u32,
    scale_factor: f32,
    clear_r: f32,
    clear_g: f32,
    clear_b: f32,
    clear_a: f32,
) u64 {
    return rasterizeInstances(.rgba, true, instances_ptr, instance_count, atlas_handle, images, out_rgba, width, height, scale_factor, clear_r, clear_g, clear_b, clear_a);
}

/// `burin_rasterize_instances_rgba_with_atlases` without the serial FNV pass, for
/// mobile display workers. Returns 1 on success, 0 on rejection.
pub export fn burin_rasterize_instances_rgba_for_display_with_atlases(
    instances_ptr: ?[*]const instance.Instance,
    instance_count: u32,
    atlas_handle: ?*const BurinAtlasHandle,
    images: ?*const BurinImageAtlasHandle,
    out_rgba: ?[*]u8,
    width: u32,
    height: u32,
    scale_factor: f32,
    clear_r: f32,
    clear_g: f32,
    clear_b: f32,
    clear_a: f32,
) c_int {
    return rasterizeInstances(.rgba, false, instances_ptr, instance_count, atlas_handle, images, out_rgba, width, height, scale_factor, clear_r, clear_g, clear_b, clear_a);
}

pub export fn burin_atlas_create() ?*BurinAtlasHandle {
    const a = std.heap.page_allocator.create(atlas_mod.GlyphAtlas) catch return null;
    a.reset();
    return @ptrCast(a);
}

pub export fn burin_atlas_destroy(handle: ?*BurinAtlasHandle) void {
    const h = handle orelse return;
    const a: *atlas_mod.GlyphAtlas = @ptrCast(@alignCast(h));
    std.heap.page_allocator.destroy(a);
}

/// Sets the HiDPI scale factor (`[0.5, 4.0]`) on the glyph atlas.
/// Returns 0 on success, -1 on null handle, -2 on invalid scale.
pub export fn burin_atlas_set_scale_factor(handle: ?*BurinAtlasHandle, scale_factor: f32) i32 {
    const h = handle orelse return -1;
    const a: *atlas_mod.GlyphAtlas = @ptrCast(@alignCast(h));
    a.setScaleFactor(scale_factor) catch return -2;
    return 0;
}

/// Loads a caller-supplied `.ttf` binary slice into a font weight slot (`0=regular..3=bold`).
/// Zero I/O inside the kernel; the caller may free `ttf_bytes` immediately after this call returns.
/// Returns 0 on success, -1 on null/empty input, -2 on invalid weight, -3 on parse error.
pub export fn burin_atlas_load_ttf_slice(
    handle: ?*BurinAtlasHandle,
    weight: u8,
    ttf_bytes: ?[*]const u8,
    ttf_len: u32,
) i32 {
    const h = handle orelse return -1;
    const ptr = ttf_bytes orelse return -1;
    if (ttf_len == 0) return -1;
    const w = std.enums.fromInt(ttf.FontWeight, weight) orelse return -2;
    const a: *atlas_mod.GlyphAtlas = @ptrCast(@alignCast(h));
    a.loadTtfSlice(w, ptr[0..ttf_len]) catch return -3;
    return 0;
}

/// Injects a host-rasterized R8 coverage bitmap (e.g., from Windows DirectWrite/GDI or macOS CoreText)
/// directly into the glyph atlas.
/// Returns 0 on success, -1 on null input, -2 on invalid weight/codepoint, -3 on invalid dims, -4 on atlas full.
pub export fn burin_atlas_upload_glyph(
    handle: ?*BurinAtlasHandle,
    codepoint: u32,
    px_height: u16,
    weight: u8,
    width: u16,
    height: u16,
    advance: f32,
    pixels_r8: ?[*]const u8,
    stride: u32,
) i32 {
    const h = handle orelse return -1;
    const ptr = pixels_r8 orelse return -1;
    if (codepoint > 0x10FFFF) return -2;
    const w = std.enums.fromInt(ttf.FontWeight, weight) orelse return -2;
    if (width == 0 or height == 0 or width > 256 or height > 256 or stride < width or stride > 4096) return -3;
    const row_bytes = std.math.mul(usize, @as(usize, height - 1), @as(usize, stride)) catch return -3;
    const needed = std.math.add(usize, row_bytes, @as(usize, width)) catch return -3;
    const a: *atlas_mod.GlyphAtlas = @ptrCast(@alignCast(h));
    _ = a.uploadGlyphR8(@intCast(codepoint), px_height, w, width, height, advance, ptr[0..needed], stride) catch |err| switch (err) {
        error.InvalidGlyphParams => return -3,
        error.AtlasEntriesFull, error.AtlasPixelsFull => return -4,
    };
    return 0;
}

/// Measures the logical pixel width of UTF-8 `text_utf8[0..text_len]` at `px_height` and `weight`.
/// Returns 0.0 on null handle, empty text, or invalid weight/size.
pub export fn burin_atlas_measure_text(
    handle: ?*const BurinAtlasHandle,
    text_utf8: ?[*]const u8,
    text_len: u32,
    px_height: u16,
    weight: u8,
) f32 {
    const h = handle orelse return 0.0;
    const ptr = text_utf8 orelse return 0.0;
    if (text_len == 0 or px_height < 6 or px_height > 252) return 0.0;
    const w = std.enums.fromInt(ttf.FontWeight, weight) orelse return 0.0;
    const a: *const atlas_mod.GlyphAtlas = @ptrCast(@alignCast(h));
    return a.measureWidthWeighted(ptr[0..text_len], px_height, w);
}

/// Appends glyph `BurinInstance` records for UTF-8 `text_utf8[0..text_len]` into
/// `out_instances[io_count.* .. max_instances]`, advancing `io_count.*`.
/// Returns 0 on success, -1 on null input, -2 on invalid weight/size/color,
/// -3 on instance buffer full, or -4 on atlas capacity full.
pub export fn burin_atlas_emit_text(
    handle: ?*BurinAtlasHandle,
    out_instances: ?[*]instance.Instance,
    max_instances: u32,
    io_count: ?*u32,
    text_utf8: ?[*]const u8,
    text_len: u32,
    x: f32,
    y: f32,
    px_height: u16,
    weight: u8,
    r: f32,
    g: f32,
    b: f32,
    a_col: f32,
) i32 {
    const h = handle orelse return -1;
    const out_ptr = out_instances orelse return -1;
    const count_ptr = io_count orelse return -1;
    if (text_len == 0) return 0;
    const text_ptr = text_utf8 orelse return -1;
    if (px_height < 6 or px_height > 252) return -2;
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return -2;
    const w = std.enums.fromInt(ttf.FontWeight, weight) orelse return -2;
    const col: theme.Color = .{
        if (std.math.isFinite(r)) std.math.clamp(r, 0.0, 1.0) else return -2,
        if (std.math.isFinite(g)) std.math.clamp(g, 0.0, 1.0) else return -2,
        if (std.math.isFinite(b)) std.math.clamp(b, 0.0, 1.0) else return -2,
        if (std.math.isFinite(a_col)) std.math.clamp(a_col, 0.0, 1.0) else return -2,
    };
    if (count_ptr.* > max_instances) return -3;
    const ga: *atlas_mod.GlyphAtlas = @ptrCast(@alignCast(h));
    ga.emitTextWeighted(out_ptr[0..max_instances], count_ptr, text_ptr[0..text_len], x, y, px_height, w, col, null) catch |err| switch (err) {
        error.InstanceBufferFull => return -3,
        error.AtlasEntriesFull, error.AtlasPixelsFull => return -4,
    };
    return 0;
}

/// Returns a read-only pointer to the R8 glyph atlas pixel storage (`ATLAS_W * ATLAS_H` bytes)
/// and populates optional `out_w`, `out_h`, and monotonic `out_generation` for GPU texture upload.
pub export fn burin_atlas_pixels_r8(
    handle: ?*const BurinAtlasHandle,
    out_w: ?*u32,
    out_h: ?*u32,
    out_generation: ?*u32,
) ?[*]const u8 {
    const h = handle orelse return null;
    const ga: *const atlas_mod.GlyphAtlas = @ptrCast(@alignCast(h));
    if (out_w) |pw| pw.* = atlas_mod.ATLAS_W;
    if (out_h) |ph| ph.* = atlas_mod.ATLAS_H;
    if (out_generation) |pg| pg.* = ga.generation;
    return &ga.pixels;
}

/// Allocates a C-owned image atlas. Release with `burin_image_atlas_destroy`.
pub export fn burin_image_atlas_create() ?*BurinImageAtlasHandle {
    const a = std.heap.page_allocator.create(image_atlas_mod.ImageAtlas) catch return null;
    a.reset();
    return @ptrCast(a);
}

/// Frees a handle from `burin_image_atlas_create`. Never pass a `borrowImageAtlas` borrow.
pub export fn burin_image_atlas_destroy(handle: ?*BurinImageAtlasHandle) void {
    const h = handle orelse return;
    const a: *image_atlas_mod.ImageAtlas = @ptrCast(@alignCast(h));
    std.heap.page_allocator.destroy(a);
}

/// Clears every image in place and advances the generation. Previously returned regions become stale.
pub export fn burin_image_atlas_reset(handle: ?*BurinImageAtlasHandle) void {
    const h = handle orelse return;
    const a: *image_atlas_mod.ImageAtlas = @ptrCast(@alignCast(h));
    a.reset();
}

/// Uploads tightly packed straight RGBA8 `rgba[0 .. width * height * 4]` and writes its texel rect
/// to `out_region`. Identical content and size returns the existing region without bumping the generation.
/// Returns 0 on success, -1 on null input, -2 on invalid dims, -3 on short buffer, -4 on atlas full.
/// The atlas and `out_region` are unchanged on failure.
pub export fn burin_image_atlas_upload_rgba(
    handle: ?*BurinImageAtlasHandle,
    width: u32,
    height: u32,
    rgba: ?[*]const u8,
    rgba_len: usize,
    out_region: ?*BurinImageRegion,
) i32 {
    const h = handle orelse return -1;
    const src = rgba orelse return -1;
    const dst = out_region orelse return -1;
    if (width == 0 or height == 0 or width > image_atlas_mod.IMG_ATLAS_W or height > image_atlas_mod.IMG_ATLAS_H) return -2;
    const needed: usize = @as(usize, width) * @as(usize, height) * 4;
    if (rgba_len < needed) return -3;
    const a: *image_atlas_mod.ImageAtlas = @ptrCast(@alignCast(h));
    const entry = a.uploadRgba(@intCast(width), @intCast(height), src[0..needed]) catch |err| switch (err) {
        error.InvalidImageDimensions, error.ImageTooLarge, error.InvalidImageStride => return -2,
        error.InvalidImageBuffer => return -3,
        error.ImageAtlasEntriesFull, error.ImageAtlasPixelsFull => return -4,
    };
    dst.* = .{ .x = entry.x, .y = entry.y, .w = entry.w, .h = entry.h };
    return 0;
}

/// Returns a borrowed pointer to the straight RGBA8 image atlas texture (`out_width * out_height * 4` bytes)
/// and populates optional `out_width`, `out_height`, and `out_generation`. Valid until the next
/// upload, reset, or destroy of that atlas.
pub export fn burin_image_atlas_pixels_rgba(
    handle: ?*const BurinImageAtlasHandle,
    out_width: ?*u32,
    out_height: ?*u32,
    out_generation: ?*u32,
) ?[*]const u8 {
    const h = handle orelse return null;
    const ia: *const image_atlas_mod.ImageAtlas = @ptrCast(@alignCast(h));
    if (out_width) |pw| pw.* = image_atlas_mod.IMG_ATLAS_W;
    if (out_height) |ph| ph.* = image_atlas_mod.IMG_ATLAS_H;
    if (out_generation) |pg| pg.* = ia.generation;
    return &ia.pixels;
}

const METAL_UBER_SHADER_Z: [:0]const u8 = shader_gen.comptimeEmit(.native_metal) ++ "\x00";
const GLES3_VERTEX_SHADER_Z: [:0]const u8 = shader_gen.comptimeEmit(.webgl2_vertex) ++ "\x00";
const GLES3_FRAGMENT_SHADER_Z: [:0]const u8 = shader_gen.comptimeEmit(.webgl2_fragment) ++ "\x00";

/// Returns the embedded null-terminated native Apple Metal uber-quad shader source.
pub export fn burin_shader_metal_uber(out_len: ?*u32) [*]const u8 {
    const len: u32 = @intCast(METAL_UBER_SHADER_Z.len - 1);
    if (out_len) |p| p.* = len;
    return METAL_UBER_SHADER_Z.ptr;
}

/// Returns the embedded null-terminated OpenGL ES 3.00 / WebGL2 uber-quad vertex shader source.
pub export fn burin_shader_gles3_vertex(out_len: ?*u32) [*]const u8 {
    const len: u32 = @intCast(GLES3_VERTEX_SHADER_Z.len - 1);
    if (out_len) |p| p.* = len;
    return GLES3_VERTEX_SHADER_Z.ptr;
}

/// Returns the embedded null-terminated OpenGL ES 3.00 / WebGL2 uber-quad fragment shader source.
pub export fn burin_shader_gles3_fragment(out_len: ?*u32) [*]const u8 {
    const len: u32 = @intCast(GLES3_FRAGMENT_SHADER_Z.len - 1);
    if (out_len) |p| p.* = len;
    return GLES3_FRAGMENT_SHADER_Z.ptr;
}

pub export fn burin_etch_create(width: u32, height: u32) ?*EtchHandle {
    if (width == 0 or height == 0 or width > MAX_VIEWPORT_DIM or height > MAX_VIEWPORT_DIM) return null;
    const c = std.heap.page_allocator.create(etch_mod.EtchCompositor) catch return null;
    c.initInPlace(width, height);
    return @ptrCast(c);
}

pub export fn burin_etch_destroy(handle: ?*EtchHandle) void {
    const h = handle orelse return;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    std.heap.page_allocator.destroy(c);
}

/// Dispatches a 128-byte Etch wire command frame.
/// Returns >= 0 (number of emitted response frames, including `err` frames for
/// semantically rejected commands), -1 on null handle, -2 on decode/verify failure,
/// or -3 on outbox full.
pub export fn burin_etch_dispatch(handle: ?*EtchHandle, cmd_bytes: [*]const u8) i32 {
    const h = handle orelse return -1;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    const frame: *const [128]u8 = @ptrCast(cmd_bytes);
    const count = c.dispatchBytes(frame) catch |err| switch (err) {
        error.RingFull => return -3,
        else => return -2,
    };
    return @intCast(count);
}

/// Pops the next 128-byte Etch wire response frame into out_bytes.
/// Returns 1 if a frame was popped, 0 if outbox is empty, -1 on null handle.
pub export fn burin_etch_pop_response(handle: ?*EtchHandle, out_bytes: [*]u8) i32 {
    const h = handle orelse return -1;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    const resp = c.popResponse() orelse return 0;
    const bytes = resp.toBytes();
    @memcpy(out_bytes[0..128], &bytes);
    return 1;
}

/// Returns the deterministic 64-bit semantic state hash of the Etch compositor.
pub export fn burin_etch_state_hash(handle: ?*EtchHandle) u64 {
    const h = handle orelse return 0;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    return c.stateHash64();
}

const FixedBufWriter = struct {
    buf: []u8,
    pos: usize = 0,

    pub fn writeAll(self: *FixedBufWriter, bytes: []const u8) error{NoSpaceLeft}!void {
        if (self.pos + bytes.len > self.buf.len) return error.NoSpaceLeft;
        @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
        self.pos += bytes.len;
    }

    pub fn writeByte(self: *FixedBufWriter, b: u8) error{NoSpaceLeft}!void {
        if (self.pos >= self.buf.len) return error.NoSpaceLeft;
        self.buf[self.pos] = b;
        self.pos += 1;
    }

    pub fn print(self: *FixedBufWriter, comptime fmt: []const u8, args: anytype) error{NoSpaceLeft}!void {
        const written = std.fmt.bufPrint(self.buf[self.pos..], fmt, args) catch return error.NoSpaceLeft;
        self.pos += written.len;
    }
};

/// Writes the Etch semantic JSON snapshot into out_buf[0..out_cap] and returns bytes written (0 on error).
pub export fn burin_etch_semantic_json(handle: ?*EtchHandle, out_buf: [*]u8, out_cap: u32) u32 {
    const h = handle orelse return 0;
    if (out_cap == 0) return 0;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    var w: FixedBufWriter = .{ .buf = out_buf[0..out_cap] };
    c.writeSemanticJson(&w) catch return 0;
    return @intCast(w.pos);
}

/// Writes the Etch semantic HTML5 snapshot into out_buf[0..out_cap] and returns bytes written (0 on error).
pub export fn burin_etch_semantic_html(handle: ?*EtchHandle, out_buf: [*]u8, out_cap: u32) u32 {
    const h = handle orelse return 0;
    if (out_cap == 0) return 0;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    var w: FixedBufWriter = .{ .buf = out_buf[0..out_cap] };
    c.writeSemanticHtml(&w, "Burin") catch return 0;
    return @intCast(w.pos);
}

/// Returns bytes written (multiple of 128).
pub export fn burin_etch_drain_dom_patches(handle: ?*EtchHandle, out_buf: ?[*]u8, out_cap: u32) u32 {
    const h = handle orelse return 0;
    const dst = out_buf orelse return 0;
    if (out_cap < 128) return 0;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    return @intCast(c.dom_patches.drainBytes(dst[0..out_cap]));
}

/// Returns 0 on success, -1 null handle/ptr, -2 invalid route.
pub export fn burin_etch_navigate(handle: ?*EtchHandle, path_ptr: ?[*]const u8, path_len: u32, replace: u8) i32 {
    const h = handle orelse return -1;
    const ptr = path_ptr orelse return -1;
    if (path_len == 0 or path_len > dom_patch.MAX_ROUTE_LEN) return -2;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    c.navigate(ptr[0..path_len], replace != 0) catch return -2;
    return 0;
}

/// Returns bytes written (0 on error).
pub export fn burin_etch_route(handle: ?*EtchHandle, out_buf: ?[*]u8, out_cap: u32) u32 {
    const h = handle orelse return 0;
    const dst = out_buf orelse return 0;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    const route = c.route.pathSlice();
    if (route.len > out_cap) return 0;
    @memcpy(dst[0..route.len], route);
    return @intCast(route.len);
}

/// Returns 0 on success, -1 null handle/ptr, -2 invalid URL, -3 table full, -4 unknown or non-link node.
pub export fn burin_etch_set_node_href(handle: ?*EtchHandle, node_id: u32, href_ptr: ?[*]const u8, href_len: u32) i32 {
    const h = handle orelse return -1;
    const ptr = href_ptr orelse return -1;
    if (href_len == 0 or href_len > dom_patch.MAX_ROUTE_LEN) return -2;
    const c: *etch_mod.EtchCompositor = @ptrCast(@alignCast(h));
    c.setNodeHref(node_id, ptr[0..href_len]) catch |err| return switch (err) {
        error.InvalidUrl => -2,
        error.TableFull => -3,
        error.InvalidNode => -4,
    };
    return 0;
}

test "c abi lifecycle ingests wire frame, steps, and rasterizes cleanly" {
    const h = burin_kernel_create(128, 96) orelse return error.TestUnexpectedResult;
    defer burin_kernel_destroy(h);

    var cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.set_viewport), .seq = 1 },
        .payload = .{ .viewport = .{ .width = 128, .height = 96, .scale_factor = 1.0 } },
    };
    cmd.finalize();
    const bytes = cmd.toBytes();
    try std.testing.expectEqual(@as(i32, 0), burin_kernel_ingest(h, &bytes));
    _ = burin_kernel_step(h, 8_333_333);

    var pixels: [128 * 96 * 4]u8 = undefined;
    const hash = burin_kernel_rasterize_rgba(h, &pixels, 128, 96);
    try std.testing.expect(hash != 0);
}

test "c abi etch lifecycle dispatches frames, pops responses, and exports semantic json" {
    const h = burin_etch_create(640, 480) orelse return error.TestUnexpectedResult;
    defer burin_etch_destroy(h);

    var title: [31]u8 = @splat(0);
    @memcpy(title[0..4], "main");
    var cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.create_surface), .seq = 1 },
        .payload = .{ .create_surface = .{
            .surface_id = 1,
            .root_node_id = 10,
            .bounds = .{ 0, 0, 640, 480 },
            .title_len = 4,
            .title = title,
        } },
    };
    cmd.finalize();
    const bytes = cmd.toBytes();
    try std.testing.expectEqual(@as(i32, 2), burin_etch_dispatch(h, &bytes));

    var resp_buf: [128]u8 = undefined;
    try std.testing.expectEqual(@as(i32, 1), burin_etch_pop_response(h, &resp_buf));
    const sinfo = try protocol.Response.fromBytes(&resp_buf);
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.surface_info), sinfo.header.kind);

    try std.testing.expectEqual(@as(i32, 1), burin_etch_pop_response(h, &resp_buf));
    const ack = try protocol.Response.fromBytes(&resp_buf);
    try std.testing.expectEqual(@backingInt(protocol.ResponseKind.ack), ack.header.kind);
    try std.testing.expectEqual(burin_etch_state_hash(h), ack.payload.ack.state_hash);
    try std.testing.expectEqual(@as(i32, 0), burin_etch_pop_response(h, &resp_buf));

    var json_buf: [1024]u8 = undefined;
    const n = burin_etch_semantic_json(h, &json_buf, json_buf.len);
    try std.testing.expect(n > 0);
    try std.testing.expect(std.mem.indexOf(u8, json_buf[0..n], "\"protocol\":\"etch\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_buf[0..n], "\"title\":\"main\"") != null);

    var html_buf: [2048]u8 = undefined;
    const hn = burin_etch_semantic_html(h, &html_buf, html_buf.len);
    try std.testing.expect(hn > 0);
    try std.testing.expect(std.mem.indexOf(u8, html_buf[0..hn], "<!DOCTYPE html>") != null);
    try std.testing.expect(std.mem.indexOf(u8, html_buf[0..hn], "aria-label=\"main\"") != null);

    const route_path = "/docs/overview";
    try std.testing.expectEqual(@as(i32, 0), burin_etch_navigate(h, route_path.ptr, route_path.len, 0));
    var rbuf: [64]u8 = undefined;
    const rlen = burin_etch_route(h, &rbuf, rbuf.len);
    try std.testing.expectEqualStrings(route_path, rbuf[0..rlen]);

    const link_href = "/docs/api";
    // Node 10 is a panel root, so set_node_href must reject it with -4.
    try std.testing.expectEqual(@as(i32, -4), burin_etch_set_node_href(h, 10, link_href.ptr, link_href.len));

    var lbl: [7]u8 = @splat(0);
    @memcpy(lbl[0..3], "API");
    var link_cmd: protocol.Command = .{
        .header = .{ .opcode = @backingInt(protocol.Opcode.upsert_node), .seq = 2 },
        .payload = .{
            .upsert_node = .{
                .node_id = 11,
                .parent_id = 10,
                .width = 80,
                .height = 24,
                .pos_x = 0,
                .pos_y = 0,
                .padding = 0,
                .gap = 0,
                .radius = 0,
                .border_width = 0,
                .shadow_blur = 0,
                .shadow_offset_y = 0,
                .fill_rgba = @splat(0),
                .border_rgba = @splat(0),
                .shadow_rgba = @splat(0),
                .dir = 0,
                .align_items = 0,
                .role = @backingInt(layout.Role.link),
                .position_mode = 0,
                .flags = 0,
                .label_len = 3,
                .label = lbl,
            },
        },
    };
    link_cmd.finalize();
    const link_bytes = link_cmd.toBytes();
    try std.testing.expectEqual(@as(i32, 1), burin_etch_dispatch(h, &link_bytes));
    try std.testing.expectEqual(@as(i32, 1), burin_etch_pop_response(h, &resp_buf));

    try std.testing.expectEqual(@as(i32, 0), burin_etch_set_node_href(h, 11, link_href.ptr, link_href.len));
    const bad_href = "javascript:alert(1)";
    try std.testing.expectEqual(@as(i32, -2), burin_etch_set_node_href(h, 11, bad_href.ptr, bad_href.len));

    var pbuf: [1024]u8 = undefined;
    const pbytes = burin_etch_drain_dom_patches(h, &pbuf, pbuf.len);
    try std.testing.expectEqual(@as(u32, 640), pbytes);
}

pub export fn burin_mobile_create(width: u32, height: u32, scale_factor: f32) ?*BurinMobileHandle {
    const init_state = mobile_mod.MobileState.init(width, height, scale_factor) orelse return null;
    const m = std.heap.page_allocator.create(mobile_mod.MobileState) catch return null;
    m.* = init_state;
    return @ptrCast(m);
}

pub export fn burin_mobile_destroy(handle: ?*BurinMobileHandle) void {
    const h = handle orelse return;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    std.heap.page_allocator.destroy(m);
}

pub export fn burin_mobile_resize(
    handle: ?*BurinMobileHandle,
    width: u32,
    height: u32,
    scale_factor: f32,
    orientation: u8,
) i32 {
    const h = handle orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    return if (m.resize(width, height, scale_factor, orientation)) 0 else -2;
}

pub export fn burin_mobile_set_safe_area_insets(
    handle: ?*BurinMobileHandle,
    insets: ?*const mobile_mod.SafeAreaInsets,
    orientation: u8,
    scale_factor: f32,
) i32 {
    const h = handle orelse return -1;
    const ins = insets orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    return if (m.setSafeAreaInsets(ins.*, orientation, scale_factor)) 0 else -2;
}

pub export fn burin_mobile_set_keyboard_inset(
    handle: ?*BurinMobileHandle,
    bottom_pt: f32,
    visible: u8,
) i32 {
    const h = handle orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    return if (m.setKeyboardInset(bottom_pt, visible != 0)) 0 else -2;
}

pub export fn burin_mobile_inject_touch(
    handle: ?*BurinMobileHandle,
    touch: ?*const mobile_mod.TouchPoint,
) i32 {
    const h = handle orelse return -1;
    const pt = touch orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    return if (m.injectTouch(pt.*)) 0 else -2;
}

pub export fn burin_mobile_inject_pinch(
    handle: ?*BurinMobileHandle,
    pinch: ?*const mobile_mod.PinchGesture,
) i32 {
    const h = handle orelse return -1;
    const p = pinch orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    return if (m.injectPinch(p.*)) 0 else -2;
}

pub export fn burin_mobile_inject_pan(
    handle: ?*BurinMobileHandle,
    pan: ?*const mobile_mod.PanGesture,
) i32 {
    const h = handle orelse return -1;
    const p = pan orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    return if (m.injectPan(p.*)) 0 else -2;
}

pub export fn burin_mobile_set_ime_preedit(
    handle: ?*BurinMobileHandle,
    utf8_bytes: ?[*]const u8,
    utf8_len: u32,
    cursor_byte_offset: u32,
) i32 {
    const h = handle orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    if (utf8_len == 0) {
        return if (m.setImePreedit(&.{}, cursor_byte_offset)) 0 else -2;
    }
    const ptr = utf8_bytes orelse return -1;
    return if (m.setImePreedit(ptr[0..utf8_len], cursor_byte_offset)) 0 else -2;
}

/// Appends committed UTF-8 text into the mobile state's 512-byte committed queue.
/// Returns 0 on success, -1 on null handle/ptr, -2 on invalid length (0 or > 512) or invalid UTF-8,
/// or -3 when valid UTF-8 cannot fit in the remaining committed buffer capacity.
pub export fn burin_mobile_commit_ime(
    handle: ?*BurinMobileHandle,
    utf8_bytes: ?[*]const u8,
    utf8_len: u32,
) i32 {
    const h = handle orelse return -1;
    const ptr = utf8_bytes orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    const slice = ptr[0..utf8_len];
    if (slice.len == 0 or slice.len > mobile_mod.max_ime_bytes) return -2;
    if (!std.unicode.utf8ValidateSlice(slice)) return -2;
    if (@as(usize, m.ime_committed_len) + slice.len > mobile_mod.max_ime_bytes) return -3;
    return if (m.commitIme(slice)) 0 else -2;
}

pub export fn burin_mobile_consume_committed_ime(
    handle: ?*BurinMobileHandle,
    out_utf8: ?[*]u8,
    out_cap: u32,
) i32 {
    const h = handle orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    if (out_utf8) |dst| {
        if (out_cap == 0) return 0;
        return @intCast(m.consumeCommittedIme(dst[0..out_cap]));
    }
    return @intCast(m.consumeCommittedIme(null));
}

pub export fn burin_mobile_delete_committed_ime(
    handle: ?*BurinMobileHandle,
    before_count: u32,
    is_code_points: u8,
) i32 {
    const h = handle orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    return @intCast(m.deleteCommittedTrailing(before_count, is_code_points != 0));
}

pub export fn burin_mobile_set_lifecycle(
    handle: ?*BurinMobileHandle,
    lifecycle_state: u8,
) i32 {
    const h = handle orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    return if (m.setLifecycle(lifecycle_state)) 0 else -2;
}

pub export fn burin_mobile_get_usable_viewport(
    handle: ?*const BurinMobileHandle,
    out_x: ?*f32,
    out_y: ?*f32,
    out_w: ?*f32,
    out_h: ?*f32,
) i32 {
    const h = handle orelse return -1;
    const m: *const mobile_mod.MobileState = @ptrCast(@alignCast(h));
    const vp = m.usableViewport();
    if (out_x) |p| p.* = vp.x;
    if (out_y) |p| p.* = vp.y;
    if (out_w) |p| p.* = vp.w;
    if (out_h) |p| p.* = vp.h;
    return 0;
}

pub export fn burin_mobile_set_text_measurer(
    handle: ?*BurinMobileHandle,
    callback: ?mobile_mod.MeasureTextFn,
    user_data: ?*anyopaque,
) i32 {
    const h = handle orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    m.setTextMeasurer(callback, user_data);
    return 0;
}

pub export fn burin_mobile_measure_text(
    handle: ?*const BurinMobileHandle,
    text_ptr: ?[*]const u8,
    text_len: u32,
    max_width_pt: f32,
    font_size_pt: f32,
    weight: u8,
    out_width_pt: ?*f32,
    out_height_pt: ?*f32,
) i32 {
    const h = handle orelse return -1;
    if (text_len > 0 and text_ptr == null) return -1;
    if (!std.math.isFinite(font_size_pt) or font_size_pt <= 0.0) return -2;
    if (!std.math.isFinite(max_width_pt) or max_width_pt < 0.0) return -2;
    if (weight > 3) return -2;
    const m: *const mobile_mod.MobileState = @ptrCast(@alignCast(h));
    const slice: []const u8 = if (text_len > 0) text_ptr.?[0..text_len] else "";
    const metrics = m.measureText(slice, max_width_pt, font_size_pt, weight);
    if (out_width_pt) |pw| pw.* = metrics.width_pt;
    if (out_height_pt) |ph| ph.* = metrics.height_pt;
    return 0;
}

pub export fn burin_mobile_state_hash(handle: ?*const BurinMobileHandle) u64 {
    const h = handle orelse return 0;
    const m: *const mobile_mod.MobileState = @ptrCast(@alignCast(h));
    return m.stateHash64();
}

pub const BurinMobileTraceEvent = extern struct {
    kind: u8 = 0,
    orientation: u8 = 0,
    keyboard_visible: u8 = 0,
    lifecycle_state: u8 = 0,
    width: u32 = 0,
    height: u32 = 0,
    scale_factor: f32 = 0.0,
    keyboard_bottom_inset_pt: f32 = 0.0,
    safe_area: mobile_mod.SafeAreaInsets = .{},
    touch: mobile_mod.TouchPoint = .{},
    pinch: mobile_mod.PinchGesture = .{},
    pan: mobile_mod.PanGesture = .{},
    dt_ns: u64 = 0,
    ime_cursor_offset: u32 = 0,
    invoke_node_id: u32 = 0,
    invoke_value_i32: i32 = 0,
    invoke_action: u8 = 0,
    ime_len: u8 = 0,
    ime_bytes: [mobile_trace.MAX_TRACE_TEXT_BYTES]u8 = @splat(0),
    _pad: [7]u8 = .{ 0, 0, 0, 0, 0, 0, 0 },
};

comptime {
    if (@sizeOf(BurinMobileTraceEvent) != 192) @compileError("BurinMobileTraceEvent must be 192 bytes");
    if (@offsetOf(BurinMobileTraceEvent, "dt_ns") != 112) @compileError("BurinMobileTraceEvent.dt_ns must be at offset 112");
}

pub export fn burin_mobile_reset_baseline(handle: ?*BurinMobileHandle) i32 {
    const h = handle orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    m.* = mobile_trace.initStagedMobileState(m);
    return 0;
}

pub export fn burin_mobile_trace_validate_bytes(
    handle: ?*const BurinMobileHandle,
    wire_bytes: ?[*]const u8,
    wire_len: usize,
    out_frame_count: ?*u32,
) i32 {
    return validateMobileTrace(handle, wire_bytes, wire_len, .state_only, out_frame_count);
}

pub export fn burin_mobile_trace_validate_host_bytes(
    handle: ?*const BurinMobileHandle,
    wire_bytes: ?[*]const u8,
    wire_len: usize,
    has_ime_callback: u8,
    out_frame_count: ?*u32,
) i32 {
    const policy: mobile_trace.ImePolicy = if (has_ime_callback != 0) .host_callback else .host_queue;
    return validateMobileTrace(handle, wire_bytes, wire_len, policy, out_frame_count);
}

fn validateMobileTrace(
    handle: ?*const BurinMobileHandle,
    wire_bytes: ?[*]const u8,
    wire_len: usize,
    ime_policy: mobile_trace.ImePolicy,
    out_frame_count: ?*u32,
) i32 {
    const h = handle orelse return -1;
    const ptr = wire_bytes orelse return -1;
    const m: *const mobile_mod.MobileState = @ptrCast(@alignCast(h));
    const slice: []const u8 = ptr[0..wire_len];
    const count = mobile_trace.validateWireBytesWithImePolicy(m, slice, ime_policy) catch |err| switch (err) {
        error.InvalidAlignment => return -1,
        error.InvalidCommand, error.InvalidFixture, error.LogFull, error.BufferTooSmall => return -2,
    };
    if (out_frame_count) |p| p.* = count;
    return 0;
}

pub export fn burin_mobile_trace_decode_frame(
    frame_128: ?[*]const u8,
    out_event: ?*BurinMobileTraceEvent,
) i32 {
    const src = frame_128 orelse return -1;
    const dst = out_event orelse return -1;
    const frame: *const [128]u8 = @ptrCast(src);
    const cmd = protocol.Command.fromBytes(frame) catch return -2;
    const ev = mobile_trace.MobileTraceEvent.fromCommand(&cmd) orelse return -2;
    var out: BurinMobileTraceEvent = .{};
    switch (ev) {
        .resize => |r| {
            out.kind = 1;
            out.width = r.width;
            out.height = r.height;
            out.scale_factor = r.scale_factor;
            out.orientation = r.orientation;
        },
        .safe_area => |sa| {
            out.kind = 2;
            out.safe_area = sa.insets;
            out.orientation = sa.orientation;
            out.scale_factor = sa.scale_factor;
        },
        .keyboard => |k| {
            out.kind = 3;
            out.keyboard_bottom_inset_pt = k.bottom_inset_pt;
            out.keyboard_visible = if (k.visible) 1 else 0;
        },
        .touch => |t| {
            out.kind = 4;
            out.touch = t;
        },
        .pinch => |p| {
            out.kind = 5;
            out.pinch = p;
        },
        .pan => |p| {
            out.kind = 6;
            out.pan = p;
        },
        .ime_preedit => |p| {
            out.kind = 7;
            out.ime_cursor_offset = p.cursor_byte_offset;
            out.ime_len = p.len;
            out.ime_bytes = p.bytes;
        },
        .ime_commit => |c| {
            out.kind = 8;
            out.ime_len = c.len;
            out.ime_bytes = c.bytes;
        },
        .lifecycle => |lc| {
            out.kind = 9;
            out.lifecycle_state = lc;
        },
        .tick => |dt| {
            out.kind = 10;
            out.dt_ns = dt;
        },
        .invoke => |inv| {
            out.kind = 11;
            out.invoke_node_id = inv.node_id;
            out.invoke_action = @backingInt(inv.action);
            out.invoke_value_i32 = inv.value_i32;
        },
    }
    dst.* = out;
    return 0;
}

pub export fn burin_mobile_trace_replay_bytes(
    handle: ?*BurinMobileHandle,
    wire_bytes: ?[*]const u8,
    wire_len: usize,
    out_commands_applied: ?*u32,
    out_frames_ticked: ?*u32,
    out_state_hash: ?*u64,
) i32 {
    const h = handle orelse return -1;
    const ptr = wire_bytes orelse return -1;
    const m: *mobile_mod.MobileState = @ptrCast(@alignCast(h));
    const slice: []const u8 = ptr[0..wire_len];
    const summary = mobile_trace.replayBytesIntoMobileState(m, slice) catch |err| switch (err) {
        error.InvalidAlignment => return -1,
        error.InvalidCommand, error.InvalidFixture, error.LogFull, error.BufferTooSmall => return -2,
    };
    if (out_commands_applied) |p| p.* = summary.commands_applied;
    if (out_frames_ticked) |p| p.* = summary.frames_ticked;
    if (out_state_hash) |p| p.* = summary.state_hash;
    return 0;
}

pub export fn burin_mobile_trace_encode_fixture(
    fixture_id: u8,
    out_buf: ?[*]u8,
    out_cap: usize,
    out_written: ?*usize,
) i32 {
    const buf = out_buf orelse return -1;
    const fid = mobile_trace.RealityFixtureId.fromU8(fixture_id) orelse return -2;
    const written = mobile_trace.encodeRealityFixtureBytes(fid, buf[0..out_cap]) catch |err| switch (err) {
        error.BufferTooSmall => return -3,
        else => return -2,
    };
    if (out_written) |p| p.* = written.len;
    return 0;
}

fn encodeSingleTraceEvent(seq: u32, ev: mobile_trace.MobileTraceEvent, out_128: ?[*]u8) i32 {
    const dst = out_128 orelse return -1;
    const cmd = ev.toCommand(seq) catch return -2;
    const wire = cmd.toBytes();
    @memcpy(dst[0..@sizeOf(protocol.Command)], &wire);
    return 0;
}

pub export fn burin_mobile_trace_encode_resize(
    seq: u32,
    width: u32,
    height: u32,
    scale_factor: f32,
    orientation: u8,
    out_128: ?[*]u8,
) i32 {
    return encodeSingleTraceEvent(seq, .{ .resize = .{
        .width = width,
        .height = height,
        .scale_factor = scale_factor,
        .orientation = orientation,
    } }, out_128);
}

pub export fn burin_mobile_trace_encode_safe_area(
    seq: u32,
    insets: ?*const mobile_mod.SafeAreaInsets,
    orientation: u8,
    scale_factor: f32,
    out_128: ?[*]u8,
) i32 {
    const ins = insets orelse return -1;
    return encodeSingleTraceEvent(seq, .{ .safe_area = .{
        .insets = ins.*,
        .orientation = orientation,
        .scale_factor = scale_factor,
    } }, out_128);
}

pub export fn burin_mobile_trace_encode_keyboard(
    seq: u32,
    bottom_inset_pt: f32,
    visible: u8,
    out_128: ?[*]u8,
) i32 {
    return encodeSingleTraceEvent(seq, .{ .keyboard = .{
        .bottom_inset_pt = bottom_inset_pt,
        .visible = visible != 0,
    } }, out_128);
}

pub export fn burin_mobile_trace_encode_touch(
    seq: u32,
    touch: ?*const mobile_mod.TouchPoint,
    out_128: ?[*]u8,
) i32 {
    const t = touch orelse return -1;
    return encodeSingleTraceEvent(seq, .{ .touch = t.* }, out_128);
}

pub export fn burin_mobile_trace_encode_tick(
    seq: u32,
    dt_ns: u64,
    out_128: ?[*]u8,
) i32 {
    return encodeSingleTraceEvent(seq, .{ .tick = dt_ns }, out_128);
}

pub export fn burin_mobile_trace_encode_invoke(
    seq: u32,
    node_id: u32,
    action_kind: u8,
    value_i32: i32,
    out_128: ?[*]u8,
) i32 {
    const kind = std.enums.fromInt(protocol.ActionKind, action_kind) orelse return -2;
    return encodeSingleTraceEvent(seq, .{ .invoke = .{
        .node_id = node_id,
        .action = kind,
        .value_i32 = value_i32,
    } }, out_128);
}

test "c abi mobile trace replay rejects null wire_bytes, preserves state on 0-frame, and validates/decodes frames" {
    const m = burin_mobile_create(393, 852, 3.0) orelse return error.TestUnexpectedResult;
    defer burin_mobile_destroy(m);

    try std.testing.expectEqual(@as(i32, 0), burin_mobile_set_keyboard_inset(m, 250.0, 1));
    const before_hash = burin_mobile_state_hash(m);

    // NULL wire_bytes is rejected even when wire_len == 0.
    try std.testing.expectEqual(@as(i32, -1), burin_mobile_trace_replay_bytes(m, null, 0, null, null, null));
    try std.testing.expectEqual(@as(i32, -1), burin_mobile_trace_validate_bytes(m, null, 0, null));
    try std.testing.expectEqual(@as(i32, -1), burin_mobile_trace_validate_host_bytes(m, null, 0, 1, null));
    try std.testing.expectEqual(before_hash, burin_mobile_state_hash(m));

    // Non-NULL 0-length buffer is a no-op that preserves state.
    const empty: [1]u8 = .{0};
    var cmds: u32 = 99;
    var ticks: u32 = 99;
    var hash: u64 = 0;
    try std.testing.expectEqual(@as(i32, 0), burin_mobile_trace_replay_bytes(m, &empty, 0, &cmds, &ticks, &hash));
    try std.testing.expectEqual(@as(u32, 0), cmds);
    try std.testing.expectEqual(@as(u32, 0), ticks);
    try std.testing.expectEqual(before_hash, hash);

    // Encode, validate, and decode an invoke frame.
    var frame: [128]u8 = undefined;
    try std.testing.expectEqual(@as(i32, 0), burin_mobile_trace_encode_invoke(1, 77, 0, 0, &frame));
    var fcount: u32 = 0;
    try std.testing.expectEqual(@as(i32, -1), burin_mobile_trace_validate_host_bytes(m, &frame, frame.len - 1, 0, &fcount));
    try std.testing.expectEqual(@as(u32, 0), fcount);
    try std.testing.expectEqual(@as(i32, 0), burin_mobile_trace_validate_bytes(m, &frame, frame.len, &fcount));
    try std.testing.expectEqual(@as(u32, 1), fcount);
    var ev: BurinMobileTraceEvent = .{};
    try std.testing.expectEqual(@as(i32, 0), burin_mobile_trace_decode_frame(&frame, &ev));
    try std.testing.expectEqual(@as(u8, 11), ev.kind);
    try std.testing.expectEqual(@as(u32, 77), ev.invoke_node_id);
    try std.testing.expectEqual(@as(u8, 0), ev.invoke_action);

    // Unsupported invoke action (.set_value = 3) rejected at encode time.
    try std.testing.expectEqual(@as(i32, -2), burin_mobile_trace_encode_invoke(2, 77, 3, 0, &frame));

    // Only hosts can accept more committed text than the raw queue holds.
    const chunk = mobile_trace.MobileTraceEvent{ .ime_commit = .{ .len = 51, .bytes = @splat('a') } };
    var commits: [11][128]u8 = undefined;
    for (&commits, 1..) |*bytes, seq| bytes.* = (try chunk.toCommand(@intCast(seq))).toBytes();
    const wire = std.mem.asBytes(&commits);
    try std.testing.expectEqual(-2, burin_mobile_trace_validate_bytes(m, wire, wire.len, &fcount));
    try std.testing.expectEqual(-2, burin_mobile_trace_replay_bytes(m, wire, wire.len, null, null, null));
    for ([_]u8{ 0, 1 }) |callback| {
        try std.testing.expectEqual(0, burin_mobile_trace_validate_host_bytes(m, wire, wire.len, callback, &fcount));
        try std.testing.expectEqual(commits.len, fcount);
    }
    try std.testing.expectEqual(before_hash, burin_mobile_state_hash(m));

    // Reset baseline clears transient keyboard state.
    try std.testing.expectEqual(@as(i32, 0), burin_mobile_reset_baseline(m));
    try std.testing.expect(burin_mobile_state_hash(m) != before_hash);
}

test "c abi mobile handle validates inputs, computes usable viewport, and replays deterministically" {
    try std.testing.expectEqual(@as(?*BurinMobileHandle, null), burin_mobile_create(0, 852, 3.0));
    try std.testing.expectEqual(@as(?*BurinMobileHandle, null), burin_mobile_create(393, 9000, 3.0));
    try std.testing.expectEqual(@as(?*BurinMobileHandle, null), burin_mobile_create(393, 852, 0.1));

    const run = struct {
        fn exec() !u64 {
            const m = burin_mobile_create(393, 852, 3.0) orelse return error.TestUnexpectedResult;
            defer burin_mobile_destroy(m);

            const insets = mobile_mod.SafeAreaInsets{ .top = 59.0, .right = 0.0, .bottom = 34.0, .left = 0.0 };
            try std.testing.expectEqual(@as(i32, 0), burin_mobile_set_safe_area_insets(m, &insets, 0, 3.0));
            try std.testing.expectEqual(@as(i32, 0), burin_mobile_set_keyboard_inset(m, 336.0, 1));

            var vx: f32 = 0;
            var vy: f32 = 0;
            var vw: f32 = 0;
            var vh: f32 = 0;
            try std.testing.expectEqual(@as(i32, 0), burin_mobile_get_usable_viewport(m, &vx, &vy, &vw, &vh));
            try std.testing.expectApproxEqAbs(@as(f32, 0.0), vx, 0.001);
            try std.testing.expectApproxEqAbs(@as(f32, 59.0), vy, 0.001);
            try std.testing.expectApproxEqAbs(@as(f32, 393.0), vw, 0.001);
            try std.testing.expectApproxEqAbs(@as(f32, 457.0), vh, 0.001);

            try std.testing.expectEqual(@as(i32, 0), burin_mobile_resize(m, 852, 393, 3.0, 1));
            try std.testing.expectEqual(@as(i32, 0), burin_mobile_get_usable_viewport(m, &vx, &vy, &vw, &vh));
            try std.testing.expectApproxEqAbs(@as(f32, 852.0), vw, 0.001);
            try std.testing.expectEqual(@as(i32, 0), burin_mobile_resize(m, 393, 852, 3.0, 0));

            const touch = mobile_mod.TouchPoint{
                .touch_id = 1,
                .surface_id = 1,
                .phase = 0,
                .is_primary = 1,
                .logical_x = 120.0,
                .logical_y = 300.0,
                .pressure = 0.9,
                .radius_px = 12.0,
            };
            try std.testing.expectEqual(@as(i32, 0), burin_mobile_inject_touch(m, &touch));

            const bad_pinch = mobile_mod.PinchGesture{
                .surface_id = 1,
                .phase = 1,
                .focal_x = 100.0,
                .focal_y = 200.0,
                .scale = -1.0,
                .velocity = 0.0,
            };
            try std.testing.expectEqual(@as(i32, -2), burin_mobile_inject_pinch(m, &bad_pinch));

            const good_pinch = mobile_mod.PinchGesture{
                .surface_id = 1,
                .phase = 1,
                .focal_x = 100.0,
                .focal_y = 200.0,
                .scale = 1.25,
                .velocity = 0.1,
            };
            try std.testing.expectEqual(@as(i32, 0), burin_mobile_inject_pinch(m, &good_pinch));

            const pan = mobile_mod.PanGesture{
                .surface_id = 1,
                .phase = 1,
                .finger_count = 2,
                .translation_x = 10.0,
                .translation_y = -20.0,
                .velocity_x = 40.0,
                .velocity_y = -80.0,
            };
            try std.testing.expectEqual(@as(i32, 0), burin_mobile_inject_pan(m, &pan));

            const preedit = "ab";
            try std.testing.expectEqual(@as(i32, 0), burin_mobile_set_ime_preedit(m, preedit.ptr, preedit.len, 2));
            const commit = "abc";
            try std.testing.expectEqual(@as(i32, 0), burin_mobile_commit_ime(m, commit.ptr, commit.len));
            const bad_utf8 = [_]u8{0xFF};
            try std.testing.expectEqual(@as(i32, -2), burin_mobile_commit_ime(m, &bad_utf8, 1));
            var fill_510: [510]u8 = @splat('x');
            try std.testing.expectEqual(@as(i32, -3), burin_mobile_commit_ime(m, &fill_510, 510));
            try std.testing.expectEqual(@as(i32, 1), burin_mobile_delete_committed_ime(m, 1, 1));
            try std.testing.expectEqual(@as(i32, 2), burin_mobile_consume_committed_ime(m, null, 0));
            try std.testing.expectEqual(@as(i32, 0), burin_mobile_set_lifecycle(m, 1));
            return burin_mobile_state_hash(m);
        }
    };

    const h1 = try run.exec();
    const h2 = try run.exec();
    try std.testing.expect(h1 != 0);
    try std.testing.expectEqual(h1, h2);
}

test "c abi atlas loads ttf slice, sets HiDPI scale, uploads host glyph, and rasterizes bgra" {
    const k = burin_kernel_create(64, 64) orelse return error.TestUnexpectedResult;
    defer burin_kernel_destroy(k);
    const a = burin_atlas_create() orelse return error.TestUnexpectedResult;
    defer burin_atlas_destroy(a);

    try std.testing.expectEqual(@as(i32, 0), burin_atlas_set_scale_factor(a, 2.0));
    try std.testing.expectEqual(@as(i32, -2), burin_atlas_set_scale_factor(a, 0.1));

    var ttf_buf: [512]u8 = undefined;
    const ttf_len = ttf.buildSyntheticTestTtf(&ttf_buf);
    try std.testing.expectEqual(@as(i32, 0), burin_atlas_load_ttf_slice(a, 0, &ttf_buf, @intCast(ttf_len)));
    try std.testing.expectEqual(@as(i32, -2), burin_atlas_load_ttf_slice(a, 9, &ttf_buf, @intCast(ttf_len)));

    const host_bmp = [_]u8{ 255, 128, 128, 255 };
    try std.testing.expectEqual(@as(i32, 0), burin_atlas_upload_glyph(a, 'A', 12, 3, 2, 2, 6.0, &host_bmp, 2));

    var bgra: [64 * 64 * 4]u8 = undefined;
    const h = burin_kernel_rasterize_bgra_premul_with_atlas(k, a, &bgra, 64, 64, 2.0, 0.9);
    try std.testing.expect(h != 0);

    // Verify public C-ABI text measurement + glyph instance emission + BGRA rasterization.
    const measured = burin_atlas_measure_text(a, "A", 1, 12, 3);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), measured, 0.01);

    var glyph_insts: [4]instance.Instance = undefined;
    var inst_count: u32 = 0;
    try std.testing.expectEqual(
        @as(i32, 0),
        burin_atlas_emit_text(a, &glyph_insts, 4, &inst_count, "A", 1, 4.0, 4.0, 12, 3, 1.0, 1.0, 1.0, 1.0),
    );
    try std.testing.expectEqual(@as(u32, 1), inst_count);

    const gh = burin_rasterize_instances_bgra_premul(&glyph_insts, inst_count, a, &bgra, 64, 64, 2.0, 0.0, 0.0, 0.0, 0.0);
    try std.testing.expect(gh != 0);
    // Physical pixel (8, 8) corresponds to top-left of logical (4, 4) at scale 2.0.
    const px_off: usize = (8 * 64 + 8) * 4;
    try std.testing.expect(bgra[px_off + 3] > 200);
    try std.testing.expect(bgra[px_off + 0] > 200);

    // Invalid instance kind must be rejected safely with 0 rather than panicking.
    var bad_insts = [1]instance.Instance{glyph_insts[0]};
    bad_insts[0].kind = 99;
    try std.testing.expectEqual(
        @as(u64, 0),
        burin_rasterize_instances_bgra_premul(&bad_insts, 1, a, &bgra, 64, 64, 2.0, 0.0, 0.0, 0.0, 0.0),
    );
}

/// Returns the native `PlatformIdiom` ordinal (`0=macos_aqua`, `1=windows_fluent`, `2=linux_freedesktop`, `3=web_dom`).
pub export fn burin_platform_native_idiom() u8 {
    return @backingInt(platform.PlatformIdiom.nativeTarget());
}

/// Resolves a key chord (`mods` bitmask + `ShortcutKey` ordinal) under `idiom_ordinal` into a `ShortcutAction` ordinal,
/// or returns `-1` if the chord is unbound or arguments are invalid.
pub export fn burin_platform_resolve_shortcut(idiom_ordinal: u8, mods: u8, key_ordinal: u8) i32 {
    const idiom = std.enums.fromInt(platform.PlatformIdiom, idiom_ordinal) orelse return -1;
    const key = std.enums.fromInt(platform.ShortcutKey, key_ordinal) orelse return -1;
    const action = idiom.resolveShortcut(mods, key) orelse return -1;
    return @intCast(@backingInt(action));
}

/// Returns `1` when `idiom_ordinal` places the confirm button first (Windows Fluent), `0` when cancel comes first
/// (macOS Aqua, Linux Freedesktop, Web DOM), or `-1` on invalid idiom ordinal.
pub export fn burin_platform_dialog_confirm_first(idiom_ordinal: u8) i32 {
    const idiom = std.enums.fromInt(platform.PlatformIdiom, idiom_ordinal) orelse return -1;
    return if (idiom.spec().dialog_button_order == .confirm_then_cancel) 1 else 0;
}

/// Writes `[titlebar_height_px, leading_controls_inset_px, trailing_controls_inset_px, corner_radius_px, resize_border_px]`
/// into `out_metrics[0..5]` for `(idiom_ordinal, surface_role_ordinal, scale_factor)`. Returns 0 on success, < 0 on error.
pub export fn burin_platform_chrome_metrics(
    idiom_ordinal: u8,
    surface_role_ordinal: u8,
    scale_factor: f32,
    out_metrics: ?[*]f32,
) i32 {
    const dst = out_metrics orelse return -1;
    const idiom = std.enums.fromInt(platform.PlatformIdiom, idiom_ordinal) orelse return -2;
    const role = std.enums.fromInt(platform.DesktopSurfaceRole, surface_role_ordinal) orelse return -3;
    const m = idiom.chromeMetrics(role, scale_factor);
    dst[0] = m.titlebar_height_px;
    dst[1] = m.leading_controls_inset_px;
    dst[2] = m.trailing_controls_inset_px;
    dst[3] = m.corner_radius_px;
    dst[4] = m.resize_border_px;
    return 0;
}

comptime {
    std.debug.assert(platform.MOD_SHIFT == (1 << 0));
    std.debug.assert(platform.MOD_CTRL == (1 << 1));
    std.debug.assert(platform.MOD_ALT == (1 << 2));
    std.debug.assert(platform.MOD_SUPER == (1 << 3));
    std.debug.assert(@backingInt(platform.PlatformIdiom.macos_aqua) == 0);
    std.debug.assert(@backingInt(platform.PlatformIdiom.windows_fluent) == 1);
    std.debug.assert(@backingInt(platform.PlatformIdiom.linux_freedesktop) == 2);
    std.debug.assert(@backingInt(platform.PlatformIdiom.web_dom) == 3);
    std.debug.assert(@backingInt(platform.DesktopSurfaceRole.primary_window) == 0);
    std.debug.assert(@backingInt(platform.DesktopSurfaceRole.inspector_utility) == 4);
    std.debug.assert(@backingInt(platform.ShortcutKey.none) == 0);
    std.debug.assert(@backingInt(platform.ShortcutKey.a) == 1);
    std.debug.assert(@backingInt(platform.ShortcutKey.z) == 5);
    std.debug.assert(@backingInt(platform.ShortcutKey.y) == 6);
    std.debug.assert(@backingInt(platform.ShortcutKey.end) == 16);
    std.debug.assert(@backingInt(platform.ShortcutAction.copy) == 0);
    std.debug.assert(@backingInt(platform.ShortcutAction.undo) == 3);
    std.debug.assert(@backingInt(platform.ShortcutAction.redo) == 4);
    std.debug.assert(@backingInt(platform.ShortcutAction.toggle_inspector) == 20);
}

test "c abi platform idiom queries resolve macOS Aqua and Windows Fluent conventions" {
    try std.testing.expect(burin_platform_native_idiom() <= 3);
    // macOS Cmd+Z (mods=MOD_SUPER=8, key=z=5) -> undo (3)
    try std.testing.expectEqual(@as(i32, 3), burin_platform_resolve_shortcut(0, 8, 5));
    // Windows Ctrl+Y (mods=MOD_CTRL=2, key=y=6) -> redo (4)
    try std.testing.expectEqual(@as(i32, 4), burin_platform_resolve_shortcut(1, 2, 6));
    try std.testing.expectEqual(@as(i32, 0), burin_platform_dialog_confirm_first(0));
    try std.testing.expectEqual(@as(i32, 1), burin_platform_dialog_confirm_first(1));

    var metrics_1x: [5]f32 = @splat(0.0);
    var metrics_2x: [5]f32 = @splat(0.0);
    try std.testing.expectEqual(@as(i32, 0), burin_platform_chrome_metrics(0, 0, 1.0, &metrics_1x));
    try std.testing.expectEqual(@as(i32, 0), burin_platform_chrome_metrics(0, 0, 2.0, &metrics_2x));
    try std.testing.expect(metrics_2x[1] > metrics_2x[2]);
    try std.testing.expectApproxEqAbs(metrics_1x[0] * 2.0, metrics_2x[0], 0.001);
    try std.testing.expectApproxEqAbs(metrics_1x[1] * 2.0, metrics_2x[1], 0.001);
}

pub const BurinRectC = extern struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,
};

pub const BurinMonitorDescC = extern struct {
    monitor_rect: BurinRectC,
    work_area: BurinRectC,
    scale_factor: f32,
    is_primary: i32,
};

pub const BurinTrayPlacementC = extern struct {
    x: i32,
    y: i32,
    phys_width: u32,
    phys_height: u32,
    logical_width: u32,
    logical_height: u32,
    inset_phys_x: i64,
    inset_phys_y: i64,
    scale_factor: f32,
};

pub const BurinActionDescC = extern struct {
    action_id: u32,
    label_utf8: ?[*:0]const u8,
    enabled: u8,
    focused: u8,
    checked: u8,
    reserved: u8,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
};

pub const BurinActionItemC = extern struct {
    action_id: u32,
    enabled: u8,
    focused: u8,
    checked: u8,
    label_len: u8,
    label_utf8: [64]u8,
    x: f32,
    y: f32,
    width: f32,
    height: f32,
};

pub const BurinActionEventC = extern struct {
    surface_id: u32,
    action_id: u32,
    generation: u64,
    logical_x: f32,
    logical_y: f32,
    source: u8,
    reserved: [3]u8,
};

const ActionSurfaceBox = struct {
    surface: a11y.ActionSurface,
    inbox: a11y.ActionInbox(64),
};

fn trayPlacementToC(p: platform.TrayPopupPlacement) BurinTrayPlacementC {
    return .{
        .x = p.x,
        .y = p.y,
        .phys_width = p.phys_width,
        .phys_height = p.phys_height,
        .logical_width = p.logical_width,
        .logical_height = p.logical_height,
        .inset_phys_x = p.inset_phys_x,
        .inset_phys_y = p.inset_phys_y,
        .scale_factor = p.scale_factor,
    };
}

/// Computes deterministic bottom-right primary-monitor work-area placement for a borderless tray popup.
/// Returns 1 on success, 0 on invalid arguments or degenerate work area.
pub export fn burin_win32_compute_tray_placement(
    primary_work_area: ?*const BurinRectC,
    primary_scale: f32,
    logical_width: u32,
    logical_height: u32,
    logical_inset_px: u32,
    out_placement: ?*BurinTrayPlacementC,
) i32 {
    const wa = primary_work_area orelse return 0;
    const dst = out_placement orelse return 0;
    const placed = platform.computePrimaryWorkAreaPlacement(
        .{ .left = wa.left, .top = wa.top, .right = wa.right, .bottom = wa.bottom },
        primary_scale,
        logical_width,
        logical_height,
        logical_inset_px,
    ) orelse return 0;
    dst.* = trayPlacementToC(placed);
    return 1;
}

/// Resolves primary-monitor work-area placement across an arbitrary-length multi-monitor topology.
/// Selects the first monitor marked `is_primary != 0`, falling back to the monitor containing `(0, 0)`
/// and then `monitors[0]`, without truncating topologies larger than 32 monitors.
/// Returns 1 on success, 0 on invalid arguments.
pub export fn burin_win32_resolve_tray_placement(
    monitors: ?[*]const BurinMonitorDescC,
    monitor_count: usize,
    pointer_x: i32,
    pointer_y: i32,
    logical_width: u32,
    logical_height: u32,
    logical_inset_px: u32,
    out_placement: ?*BurinTrayPlacementC,
) i32 {
    _ = pointer_x;
    _ = pointer_y;
    const src = monitors orelse return 0;
    const dst = out_placement orelse return 0;
    if (monitor_count == 0) return 0;

    var chosen: ?BurinMonitorDescC = null;
    for (0..monitor_count) |i| {
        if (src[i].is_primary != 0) {
            chosen = src[i];
            break;
        }
    }
    if (chosen == null) {
        for (0..monitor_count) |i| {
            const mr = src[i].monitor_rect;
            if (0 >= mr.left and 0 < mr.right and 0 >= mr.top and 0 < mr.bottom) {
                chosen = src[i];
                break;
            }
        }
    }
    const primary = chosen orelse src[0];
    return burin_win32_compute_tray_placement(
        &primary.work_area,
        primary.scale_factor,
        logical_width,
        logical_height,
        logical_inset_px,
        dst,
    );
}

pub export fn burin_action_surface_create(surface_id: u32) ?*BurinActionSurfaceHandle {
    const box = std.heap.page_allocator.create(ActionSurfaceBox) catch return null;
    box.* = .{
        .surface = a11y.ActionSurface.init(surface_id),
        .inbox = .{},
    };
    return @ptrCast(box);
}

pub export fn burin_action_surface_destroy(handle: ?*BurinActionSurfaceHandle) void {
    const h = handle orelse return;
    const box: *ActionSurfaceBox = @ptrCast(@alignCast(h));
    std.heap.page_allocator.destroy(box);
}

pub export fn burin_action_surface_publish(
    handle: ?*BurinActionSurfaceHandle,
    actions: ?[*]const BurinActionDescC,
    action_count: usize,
) i32 {
    const h = handle orelse return 0;
    if (action_count > 0 and actions == null) return 0;
    const box: *ActionSurfaceBox = @ptrCast(@alignCast(h));

    var items: [a11y.MAX_SURFACE_ACTIONS]a11y.ActionItem = @splat(.{});
    var n: usize = 0;
    if (actions) |src| {
        for (0..action_count) |i| {
            const raw = src[i];
            if (raw.action_id == 0) continue;
            var dup = false;
            for (items[0..n]) |existing| {
                if (existing.action_id == raw.action_id) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            if (n >= a11y.MAX_SURFACE_ACTIONS) break;
            const rx: f32 = if (std.math.isFinite(raw.x)) raw.x else 0.0;
            const ry: f32 = if (std.math.isFinite(raw.y)) raw.y else 0.0;
            const rw: f32 = if (std.math.isFinite(raw.width) and raw.width > 0.0) raw.width else 0.0;
            const rh: f32 = if (std.math.isFinite(raw.height) and raw.height > 0.0) raw.height else 0.0;
            const lbl: []const u8 = if (raw.label_utf8) |ptr| std.mem.span(ptr) else "";
            var item = a11y.ActionItem.init(raw.action_id, lbl, raw.enabled != 0, .{ rx, ry, rw, rh });
            item.focused = raw.focused != 0;
            item.checked = raw.checked != 0;
            items[n] = item;
            n += 1;
        }
    }
    box.surface.publish(items[0..n]);
    return 1;
}

pub export fn burin_action_surface_generation(handle: ?*const BurinActionSurfaceHandle) u64 {
    const h = handle orelse return 0;
    const box: *const ActionSurfaceBox = @ptrCast(@alignCast(h));
    return box.surface.generation;
}

pub export fn burin_action_surface_structure_changed(handle: ?*const BurinActionSurfaceHandle) i32 {
    const h = handle orelse return 0;
    const box: *const ActionSurfaceBox = @ptrCast(@alignCast(h));
    return if (box.surface.structure_changed) 1 else 0;
}

pub export fn burin_action_surface_focused_id(handle: ?*const BurinActionSurfaceHandle) u32 {
    const h = handle orelse return 0;
    const box: *const ActionSurfaceBox = @ptrCast(@alignCast(h));
    return box.surface.focused_action_id;
}

pub export fn burin_action_surface_count(handle: ?*const BurinActionSurfaceHandle) usize {
    const h = handle orelse return 0;
    const box: *const ActionSurfaceBox = @ptrCast(@alignCast(h));
    return box.surface.count;
}

pub export fn burin_action_surface_get_item(
    handle: ?*const BurinActionSurfaceHandle,
    index: usize,
    out_item: ?*BurinActionItemC,
) i32 {
    const h = handle orelse return 0;
    const dst = out_item orelse return 0;
    const box: *const ActionSurfaceBox = @ptrCast(@alignCast(h));
    if (index >= box.surface.count) return 0;
    const src = &box.surface.items[index];
    const safe_len: usize = a11y.utf8SafePrefixLen(src.labelSlice(), 63);
    dst.* = .{
        .action_id = src.action_id,
        .enabled = if (src.enabled) 1 else 0,
        .focused = if (src.focused) 1 else 0,
        .checked = if (src.checked) 1 else 0,
        .label_len = @intCast(safe_len),
        .label_utf8 = @splat(0),
        .x = src.rect[0],
        .y = src.rect[1],
        .width = src.rect[2],
        .height = src.rect[3],
    };
    if (safe_len > 0) @memcpy(dst.label_utf8[0..safe_len], src.label[0..safe_len]);
    dst.label_utf8[safe_len] = 0;
    return 1;
}

pub export fn burin_action_surface_focus_by_id(handle: ?*BurinActionSurfaceHandle, action_id: u32) i32 {
    const h = handle orelse return 0;
    const box: *ActionSurfaceBox = @ptrCast(@alignCast(h));
    if (action_id == 0) {
        box.surface.clearFocus();
        return 0;
    }
    box.surface.focusById(action_id) catch return 0;
    return 1;
}

pub export fn burin_action_surface_navigate(handle: ?*BurinActionSurfaceHandle, delta: i32) u32 {
    const h = handle orelse return 0;
    const box: *ActionSurfaceBox = @ptrCast(@alignCast(h));
    if (delta == 0) {
        if (box.surface.focusedItem()) |it| return it.action_id;
        return box.surface.navigate(.first);
    }
    return box.surface.navigate(if (delta > 0) .next else .prev);
}

pub export fn burin_action_surface_invoke_by_id(
    handle: ?*BurinActionSurfaceHandle,
    action_id: u32,
    source: u8,
) i32 {
    const h = handle orelse return 0;
    const box: *ActionSurfaceBox = @ptrCast(@alignCast(h));
    const src_enum = std.enums.fromInt(a11y.ActionInvokeSource, source) orelse .uia_invoke;
    _ = box.surface.invokeById(action_id, src_enum, &box.inbox) catch return 0;
    return 1;
}

pub export fn burin_action_surface_invoke_focused(
    handle: ?*BurinActionSurfaceHandle,
    source: u8,
) i32 {
    const h = handle orelse return 0;
    const box: *ActionSurfaceBox = @ptrCast(@alignCast(h));
    const src_enum = std.enums.fromInt(a11y.ActionInvokeSource, source) orelse .keyboard;
    _ = box.surface.invokeFocused(src_enum, &box.inbox) catch return 0;
    return 1;
}

pub export fn burin_action_surface_invoke_at_point(
    handle: ?*BurinActionSurfaceHandle,
    logical_x: f32,
    logical_y: f32,
) i32 {
    const h = handle orelse return 0;
    const box: *ActionSurfaceBox = @ptrCast(@alignCast(h));
    _ = box.surface.invokeAtPoint(logical_x, logical_y, &box.inbox) catch return 0;
    return 1;
}

pub export fn burin_action_surface_poll_validated(
    handle: ?*BurinActionSurfaceHandle,
    out_event: ?*BurinActionEventC,
) i32 {
    const h = handle orelse return 0;
    const dst = out_event orelse return 0;
    const box: *ActionSurfaceBox = @ptrCast(@alignCast(h));
    const ev = box.inbox.popValidated(&box.surface) orelse return 0;
    dst.* = .{
        .surface_id = ev.surface_id,
        .action_id = ev.action_id,
        .generation = ev.generation,
        .logical_x = ev.logical_x,
        .logical_y = ev.logical_y,
        .source = @backingInt(ev.source),
        .reserved = .{ 0, 0, 0 },
    };
    return 1;
}

pub export fn burin_action_surface_stale_rejected(handle: ?*const BurinActionSurfaceHandle) u64 {
    const h = handle orelse return 0;
    const box: *const ActionSurfaceBox = @ptrCast(@alignCast(h));
    return box.inbox.staleRejectedCount();
}

pub export fn burin_action_surface_dropped(handle: ?*const BurinActionSurfaceHandle) u64 {
    const h = handle orelse return 0;
    const box: *const ActionSurfaceBox = @ptrCast(@alignCast(h));
    return box.inbox.droppedCount();
}

test "c abi tray placement and action surface delegate to platform and a11y" {
    const wa: BurinRectC = .{ .left = 0, .top = 0, .right = 1920, .bottom = 1040 };
    var placed: BurinTrayPlacementC = undefined;
    try std.testing.expectEqual(@as(i32, 1), burin_win32_compute_tray_placement(&wa, 1.5, 360, 480, 12, &placed));
    try std.testing.expectEqual(@as(u32, 540), placed.phys_width);
    try std.testing.expectEqual(@as(u32, 720), placed.phys_height);
    try std.testing.expectEqual(@as(i32, 1920 - 540 - 18), placed.x);
    try std.testing.expectEqual(@as(i32, 1040 - 720 - 18), placed.y);

    // Verify 33-monitor topology where the primary monitor is at index 32 (past index 31).
    var many_monitors: [33]BurinMonitorDescC = undefined;
    for (0..32) |idx| {
        const left: i32 = -@as(i32, @intCast((idx + 1) * 1920));
        many_monitors[idx] = .{
            .monitor_rect = .{ .left = left, .top = 0, .right = left + 1920, .bottom = 1080 },
            .work_area = .{ .left = left, .top = 0, .right = left + 1920, .bottom = 1040 },
            .scale_factor = 1.0,
            .is_primary = 0,
        };
    }
    many_monitors[32] = .{
        .monitor_rect = .{ .left = 0, .top = 0, .right = 1920, .bottom = 1080 },
        .work_area = wa,
        .scale_factor = 1.5,
        .is_primary = 1,
    };
    var resolved: BurinTrayPlacementC = undefined;
    try std.testing.expectEqual(@as(i32, 1), burin_win32_resolve_tray_placement(&many_monitors, many_monitors.len, -500, 400, 360, 480, 12, &resolved));
    try std.testing.expectEqual(placed.x, resolved.x);
    try std.testing.expectEqual(placed.y, resolved.y);

    const surf = burin_action_surface_create(7) orelse return error.OutOfMemory;
    defer burin_action_surface_destroy(surf);

    const descs = [_]BurinActionDescC{
        .{ .action_id = 10, .label_utf8 = "First", .enabled = 1, .focused = 0, .checked = 0, .reserved = 0, .x = 10, .y = 20, .width = 100, .height = 30 },
        .{ .action_id = 20, .label_utf8 = "Second", .enabled = 1, .focused = 0, .checked = 0, .reserved = 0, .x = 110, .y = 20, .width = 100, .height = 30 },
    };
    try std.testing.expectEqual(@as(i32, 1), burin_action_surface_publish(surf, &descs, descs.len));
    try std.testing.expectEqual(@as(usize, 2), burin_action_surface_count(surf));
    try std.testing.expectEqual(@as(u32, 10), burin_action_surface_focused_id(surf));
    try std.testing.expectEqual(@as(u32, 20), burin_action_surface_navigate(surf, 1));
    try std.testing.expectEqual(@as(i32, 1), burin_action_surface_invoke_at_point(surf, 110.0, 35.0));

    var ev: BurinActionEventC = undefined;
    try std.testing.expectEqual(@as(i32, 1), burin_action_surface_poll_validated(surf, &ev));
    try std.testing.expectEqual(@as(u32, 20), ev.action_id);
    try std.testing.expectEqual(@as(u32, 7), ev.surface_id);

    // Verify duplicate action_ids are deduplicated before enforcing the MAX_SURFACE_ACTIONS capacity limit,
    // and 64-byte labels ending in a multi-byte UTF-8 character are truncated on a codepoint boundary.
    const utf8_boundary_label: [*:0]const u8 = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\xC3\xA9";
    var dup_descs: [a11y.MAX_SURFACE_ACTIONS + 1]BurinActionDescC = undefined;
    dup_descs[0] = .{ .action_id = 1, .label_utf8 = utf8_boundary_label, .enabled = 1, .focused = 0, .checked = 0, .reserved = 0, .x = 0, .y = 0, .width = 20, .height = 20 };
    dup_descs[1] = .{ .action_id = 1, .label_utf8 = "Duplicate", .enabled = 1, .focused = 0, .checked = 0, .reserved = 0, .x = 0, .y = 0, .width = 20, .height = 20 };
    for (2..dup_descs.len) |idx| {
        dup_descs[idx] = .{
            .action_id = @intCast(idx),
            .label_utf8 = "Item",
            .enabled = 1,
            .focused = 0,
            .checked = 0,
            .reserved = 0,
            .x = 0,
            .y = 0,
            .width = 20,
            .height = 20,
        };
    }
    try std.testing.expectEqual(@as(i32, 1), burin_action_surface_publish(surf, &dup_descs, dup_descs.len));
    try std.testing.expectEqual(@as(usize, a11y.MAX_SURFACE_ACTIONS), burin_action_surface_count(surf));

    var item0: BurinActionItemC = undefined;
    try std.testing.expectEqual(@as(i32, 1), burin_action_surface_get_item(surf, 0, &item0));
    try std.testing.expectEqual(@as(u8, 62), item0.label_len);
    try std.testing.expectEqual(@as(u8, 0), item0.label_utf8[62]);
    try std.testing.expect(std.unicode.utf8ValidateSlice(item0.label_utf8[0..item0.label_len]));

    // Oversized viewport dimensions above layout.MAX_DIMENSION are rejected before allocation.
    try std.testing.expectEqual(@as(?*BurinHandle, null), burin_kernel_create(1_000_001, 600));
    try std.testing.expectEqual(@as(?*BurinHandle, null), burin_kernel_create(800, 1_000_001));
    try std.testing.expectEqual(@as(?*EtchHandle, null), burin_etch_create(1_000_001, 600));
    try std.testing.expectEqual(@as(?*EtchHandle, null), burin_etch_create(800, 1_000_001));
}

test "c_api atlas pixels readout and embedded mobile GPU shader exports" {
    const ga = burin_atlas_create() orelse return error.OutOfMemory;
    defer burin_atlas_destroy(ga);

    var w: u32 = 0;
    var h: u32 = 0;
    var gen0: u32 = 0;
    const px0 = burin_atlas_pixels_r8(ga, &w, &h, &gen0) orelse return error.MissingAtlasPixels;
    try std.testing.expectEqual(atlas_mod.ATLAS_W, w);
    try std.testing.expectEqual(atlas_mod.ATLAS_H, h);
    try std.testing.expect(gen0 > 0);
    _ = px0[0];

    var insts: [64]instance.Instance = undefined;
    var count: u32 = 0;
    const msg = "GPU Tier 3 — HiDPI";
    try std.testing.expectEqual(
        @as(i32, 0),
        burin_atlas_emit_text(ga, &insts, insts.len, &count, msg.ptr, msg.len, 10, 20, 14, 0, 1, 1, 1, 1),
    );
    try std.testing.expect(count > 0);

    var gen1: u32 = 0;
    _ = burin_atlas_pixels_r8(ga, null, null, &gen1) orelse return error.MissingAtlasPixels;
    try std.testing.expect(gen1 != gen0);
    try std.testing.expectEqual(@as(?[*]const u8, null), burin_atlas_pixels_r8(null, null, null, null));

    var metal_len: u32 = 0;
    const metal_ptr = burin_shader_metal_uber(&metal_len);
    const metal_src = metal_ptr[0..metal_len];
    try std.testing.expect(metal_len > 1024);
    try std.testing.expectEqual(@as(u8, 0), metal_ptr[metal_len]);
    try std.testing.expect(std.mem.indexOf(u8, metal_src, "#include <metal_stdlib>") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal_src, "vs_main") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal_src, "fs_main") != null);

    var vs_len: u32 = 0;
    const vs_ptr = burin_shader_gles3_vertex(&vs_len);
    const vs_src = vs_ptr[0..vs_len];
    try std.testing.expect(vs_len > 256);
    try std.testing.expectEqual(@as(u8, 0), vs_ptr[vs_len]);
    try std.testing.expect(std.mem.indexOf(u8, vs_src, "#version 300 es") != null);
    try std.testing.expect(std.mem.indexOf(u8, vs_src, "u_viewport") != null);

    var fs_len: u32 = 0;
    const fs_ptr = burin_shader_gles3_fragment(&fs_len);
    const fs_src = fs_ptr[0..fs_len];
    try std.testing.expect(fs_len > 512);
    try std.testing.expectEqual(@as(u8, 0), fs_ptr[fs_len]);
    try std.testing.expect(std.mem.indexOf(u8, fs_src, "#version 300 es") != null);
    try std.testing.expect(std.mem.indexOf(u8, fs_src, "u_glyph_atlas") != null);
}

test "c abi mobile text measurer registers native callback and validates strict C inputs" {
    const m = burin_mobile_create(393, 852, 3.0) orelse return error.TestUnexpectedResult;
    defer burin_mobile_destroy(m);

    const sample = "Tier 1 native UILabel and TextView multi-line measurement parity";
    var def_w: f32 = 0.0;
    var def_h: f32 = 0.0;
    try std.testing.expectEqual(@as(i32, -1), burin_mobile_measure_text(null, sample.ptr, sample.len, 180.0, 15.0, 0, &def_w, &def_h));
    try std.testing.expectEqual(@as(i32, -1), burin_mobile_measure_text(m, null, 4, 180.0, 15.0, 0, &def_w, &def_h));
    try std.testing.expectEqual(@as(i32, -2), burin_mobile_measure_text(m, sample.ptr, sample.len, 180.0, 0.0, 0, &def_w, &def_h));
    try std.testing.expectEqual(@as(i32, -2), burin_mobile_measure_text(m, sample.ptr, sample.len, -1.0, 15.0, 0, &def_w, &def_h));
    try std.testing.expectEqual(@as(i32, -2), burin_mobile_measure_text(m, sample.ptr, sample.len, 180.0, 15.0, 4, &def_w, &def_h));

    try std.testing.expectEqual(@as(i32, 0), burin_mobile_measure_text(m, sample.ptr, sample.len, 180.0, 15.0, 0, &def_w, &def_h));
    try std.testing.expect(def_w > 0.0 and def_w <= 180.0 and def_h > 30.0);

    const cb = struct {
        fn measure(
            _: ?*anyopaque,
            _: [*]const u8,
            _: u32,
            _: f32,
            _: f32,
            weight: u8,
            out_w: *f32,
            out_h: *f32,
        ) callconv(.c) i32 {
            out_w.* = 172.0;
            out_h.* = if (weight >= 2) 78.0 else 64.0;
            return 0;
        }
    }.measure;

    try std.testing.expectEqual(@as(i32, 0), burin_mobile_set_text_measurer(m, cb, null));
    var cw: f32 = 0.0;
    var ch: f32 = 0.0;
    try std.testing.expectEqual(@as(i32, 0), burin_mobile_measure_text(m, sample.ptr, sample.len, 180.0, 15.0, 2, &cw, &ch));
    try std.testing.expectApproxEqAbs(@as(f32, 172.0), cw, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 78.0), ch, 0.01);
    try std.testing.expectEqual(@as(i32, 0), burin_mobile_set_text_measurer(m, null, null));
}

test "c abi burin_hit_test_instances handles null, empty, non-finite, invalid records, count overflow, and rectId picking" {
    try std.testing.expectEqual(@as(u32, 0), burin_hit_test_instances(null, 4, 10.0, 10.0));
    const insts = [_]instance.Instance{
        .{ .rect = .{ 10, 10, 100, 40 }, .fill_rgba = .{ 0.2, 0.2, 0.2, 1.0 }, .node_id = 42 },
        .{ .rect = .{ 60, 10, 60, 40 }, .fill_rgba = .{ 0.1, 0.1, 0.1, 1.0 }, .node_id = 0 },
    };
    try std.testing.expectEqual(@as(u32, 0), burin_hit_test_instances(&insts, 0, 20.0, 20.0));
    try std.testing.expectEqual(@as(u32, 0), burin_hit_test_instances(&insts, insts.len, std.math.nan(f32), 20.0));
    try std.testing.expectEqual(@as(u32, 42), burin_hit_test_instances(&insts, insts.len, 25.0, 25.0));
    try std.testing.expectEqual(@as(u32, 0), burin_hit_test_instances(&insts, insts.len, 80.0, 25.0));

    // Reject oversized counts that would overflow usize byte length or pointer arithmetic.
    const mul_overflow_count: usize = (std.math.maxInt(usize) / @sizeOf(instance.Instance)) + 1;
    try std.testing.expectEqual(@as(u32, 0), burin_hit_test_instances(&insts, mul_overflow_count, 25.0, 25.0));
    const high_ptr: [*]const instance.Instance = @ptrFromInt(std.math.maxInt(usize) - (@sizeOf(instance.Instance) - 1));
    try std.testing.expectEqual(@as(u32, 0), burin_hit_test_instances(high_ptr, 1, 25.0, 25.0));

    // Reject slices containing any invalid Instance record (parity with C-ABI rasterizers).
    const invalid_alpha = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 10, 10 }, .fill_rgba = .{ 0.2, 0.2, 0.2, std.math.nan(f32) }, .node_id = 42 },
    };
    try std.testing.expectEqual(@as(u32, 0), burin_hit_test_instances(&invalid_alpha, invalid_alpha.len, 5.0, 5.0));

    const invalid_kind = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 10, 10 }, .fill_rgba = .{ 0.2, 0.2, 0.2, 1.0 }, .kind = 255, .node_id = 42 },
    };
    try std.testing.expectEqual(@as(u32, 0), burin_hit_test_instances(&invalid_kind, invalid_kind.len, 5.0, 5.0));

    // Whole-slice validation rejects even when a valid topmost record would otherwise hit.
    const mixed_invalid = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 10, 10 }, .fill_rgba = .{ 0.2, 0.2, 0.2, std.math.nan(f32) }, .node_id = 1 },
        .{ .rect = .{ 0, 0, 10, 10 }, .fill_rgba = .{ 0.2, 0.2, 0.2, 1.0 }, .node_id = 99 },
    };
    try std.testing.expectEqual(@as(u32, 0), burin_hit_test_instances(&mixed_invalid, mixed_invalid.len, 5.0, 5.0));
}

test "c abi mobile trace replay and harvested OS reality fixtures match native hash parity" {
    var wire: [16384]u8 = undefined;
    var written: usize = 0;

    try std.testing.expectEqual(@as(i32, -2), burin_mobile_trace_encode_fixture(99, &wire, wire.len, &written));
    try std.testing.expectEqual(@as(i32, -3), burin_mobile_trace_encode_fixture(0, &wire, 64, &written));

    var fid: u8 = 0;
    while (fid < 4) : (fid += 1) {
        try std.testing.expectEqual(@as(i32, 0), burin_mobile_trace_encode_fixture(fid, &wire, wire.len, &written));
        try std.testing.expect(written >= @sizeOf(protocol.Command));
        try std.testing.expectEqual(@as(usize, 0), written % @sizeOf(protocol.Command));

        const h = burin_mobile_create(390, 844, 3.0) orelse return error.TestUnexpectedResult;
        defer burin_mobile_destroy(h);

        var applied: u32 = 0;
        var ticked: u32 = 0;
        var c_hash: u64 = 0;
        try std.testing.expectEqual(@as(i32, 0), burin_mobile_trace_replay_bytes(h, &wire, written, &applied, &ticked, &c_hash));
        try std.testing.expect(applied > 0);
        try std.testing.expectEqual(c_hash, burin_mobile_state_hash(h));

        var native_ms = mobile_mod.MobileState.init(390, 844, 3.0).?;
        const native_summary = try mobile_trace.replayBytesIntoMobileState(&native_ms, wire[0..written]);
        try std.testing.expectEqual(native_summary.commands_applied, applied);
        try std.testing.expectEqual(native_summary.frames_ticked, ticked);
        try std.testing.expectEqual(native_summary.state_hash, c_hash);
    }

    // Corrupt a checksum byte and verify rejection.
    wire[0] ^= 0xFF;
    const h2 = burin_mobile_create(390, 844, 3.0) orelse return error.TestUnexpectedResult;
    defer burin_mobile_destroy(h2);
    try std.testing.expect(burin_mobile_trace_replay_bytes(h2, &wire, written, null, null, null) < 0);
}

test "c abi image atlas uploads, dedups, and rejects bad input without mutation" {
    const h = burin_image_atlas_create() orelse return error.OutOfMemory;
    defer burin_image_atlas_destroy(h);

    const texels: [2 * 2 * 4]u8 = @splat(0x80);
    var region: BurinImageRegion = undefined;
    try std.testing.expectEqual(@as(i32, 0), burin_image_atlas_upload_rgba(h, 2, 2, &texels, texels.len, &region));
    const pad: u16 = image_atlas_mod.IMG_PADDING;
    try std.testing.expectEqual(BurinImageRegion{ .x = pad, .y = pad, .w = 2, .h = 2 }, region);

    var w: u32 = 0;
    var ht: u32 = 0;
    var gen: u32 = 0;
    _ = burin_image_atlas_pixels_rgba(h, &w, &ht, &gen) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(image_atlas_mod.IMG_ATLAS_W, w);
    try std.testing.expectEqual(image_atlas_mod.IMG_ATLAS_H, ht);

    // Identical content dedups to the same region without bumping the generation.
    var again: BurinImageRegion = undefined;
    try std.testing.expectEqual(@as(i32, 0), burin_image_atlas_upload_rgba(h, 2, 2, &texels, texels.len, &again));
    try std.testing.expectEqual(region, again);
    var gen_after: u32 = 0;
    _ = burin_image_atlas_pixels_rgba(h, null, null, &gen_after);
    try std.testing.expectEqual(gen, gen_after);

    var untouched: BurinImageRegion = .{ .x = 7, .y = 7, .w = 7, .h = 7 };
    try std.testing.expectEqual(@as(i32, -1), burin_image_atlas_upload_rgba(null, 2, 2, &texels, texels.len, &untouched));
    try std.testing.expectEqual(@as(i32, -1), burin_image_atlas_upload_rgba(h, 2, 2, null, texels.len, &untouched));
    try std.testing.expectEqual(@as(i32, -1), burin_image_atlas_upload_rgba(h, 2, 2, &texels, texels.len, null));
    try std.testing.expectEqual(@as(i32, -2), burin_image_atlas_upload_rgba(h, 0, 2, &texels, texels.len, &untouched));
    try std.testing.expectEqual(@as(i32, -2), burin_image_atlas_upload_rgba(h, std.math.maxInt(u32), 2, &texels, texels.len, &untouched));
    // In-bounds width that cannot fit beside the padding gutter.
    const wide_row: [image_atlas_mod.IMG_ATLAS_W * 4]u8 = @splat(0x80);
    try std.testing.expectEqual(@as(i32, -2), burin_image_atlas_upload_rgba(h, image_atlas_mod.IMG_ATLAS_W, 1, &wide_row, wide_row.len, &untouched));
    try std.testing.expectEqual(@as(i32, -3), burin_image_atlas_upload_rgba(h, 2, 2, &texels, texels.len - 1, &untouched));
    try std.testing.expectEqual(BurinImageRegion{ .x = 7, .y = 7, .w = 7, .h = 7 }, untouched);
    _ = burin_image_atlas_pixels_rgba(h, null, null, &gen_after);
    try std.testing.expectEqual(gen, gen_after);
    const ia: *const image_atlas_mod.ImageAtlas = @ptrCast(@alignCast(h));
    try std.testing.expectEqual(@as(u32, 1), ia.entry_count);

    burin_image_atlas_reset(h);
    try std.testing.expectEqual(@as(u32, 0), ia.entry_count);
    _ = burin_image_atlas_pixels_rgba(h, null, null, &gen_after);
    try std.testing.expect(gen_after != gen);
    try std.testing.expectEqual(@as(?[*]const u8, null), burin_image_atlas_pixels_rgba(null, null, null, null));
}

test "c abi borrowImageAtlas projects a Zig atlas without copying into the image raster path" {
    const ia = try std.testing.allocator.create(image_atlas_mod.ImageAtlas);
    defer std.testing.allocator.destroy(ia);
    ia.reset();
    var texels: [4 * 4 * 4]u8 = undefined;
    for (0..16) |i| texels[i * 4 ..][0..4].* = .{ 0xC0, 0x40, 0x20, 0xFF };
    const entry = try ia.uploadRgba(4, 4, &texels);

    const borrowed = borrowImageAtlas(ia);
    try std.testing.expectEqual(@intFromPtr(ia), @intFromPtr(borrowed));
    var gen: u32 = 0;
    const px = burin_image_atlas_pixels_rgba(borrowed, null, null, &gen) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@intFromPtr(&ia.pixels), @intFromPtr(px));
    try std.testing.expectEqual(ia.generation, gen);

    const insts = [_]instance.Instance{
        image_atlas_mod.computeFittedImageQuad(.{ 4, 4, 8, 8 }, entry, .stretch).toInstance(0, @splat(1), @splat(0), 0, null, 1, 0),
    };
    var c_px: [16 * 16 * 4]u8 = undefined;
    var z_px: [16 * 16 * 4]u8 = undefined;
    const c_hash = burin_rasterize_instances_rgba_with_atlases(&insts, insts.len, null, borrowed, &c_px, 16, 16, 1.0, 0, 0, 0, 1);
    var fb = cpu_raster.Framebuffer.init(16, 16, &z_px);
    cpu_raster.rasterizeWithAtlases(&fb, &insts, .{ 0, 0, 0, 1 }, null, ia, null);
    try std.testing.expectEqual(fb.hash64(), c_hash);
    try std.testing.expectEqualSlices(u8, &z_px, &c_px);
    const center: usize = (8 * 16 + 8) * 4;
    try std.testing.expectApproxEqAbs(@as(f32, 0xC0), @as(f32, @floatFromInt(c_px[center])), 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0x40), @as(f32, @floatFromInt(c_px[center + 1])), 1.0);
}

test "c abi legacy instance rasterizers match the null-image with_atlases path and share rejection" {
    const insts = [_]instance.Instance{
        .{ .rect = .{ 2, 2, 20, 12 }, .fill_rgba = .{ 0.9, 0.3, 0.1, 0.75 }, .node_id = 1 },
        .{ .rect = .{ 10, 6, 14, 14 }, .radii = @splat(4), .fill_rgba = .{ 0.1, 0.5, 0.9, 1.0 }, .node_id = 2 },
    };
    var old_px: [32 * 32 * 4]u8 = undefined;
    var new_px: [32 * 32 * 4]u8 = undefined;
    const nan = std.math.nan(f32);
    for ([_]f32{ 1.0, 2.0, nan, 9.0 }) |scale| {
        const old_rgba = burin_rasterize_instances_rgba(&insts, insts.len, null, &old_px, 32, 32, scale, 0.2, nan, 3.0, 0.5);
        const new_rgba = burin_rasterize_instances_rgba_with_atlases(&insts, insts.len, null, null, &new_px, 32, 32, scale, 0.2, nan, 3.0, 0.5);
        try std.testing.expect(old_rgba != 0);
        try std.testing.expectEqual(old_rgba, new_rgba);
        try std.testing.expectEqualSlices(u8, &old_px, &new_px);

        const old_bgra = burin_rasterize_instances_bgra_premul(&insts, insts.len, null, &old_px, 32, 32, scale, 0.2, nan, 3.0, nan);
        const new_bgra = burin_rasterize_instances_bgra_premul_with_atlases(&insts, insts.len, null, null, &new_px, 32, 32, scale, 0.2, nan, 3.0, nan);
        try std.testing.expect(old_bgra != 0);
        try std.testing.expectEqual(old_bgra, new_bgra);
        try std.testing.expectEqualSlices(u8, &old_px, &new_px);
    }

    var bad = insts;
    bad[1].kind = 99;
    try std.testing.expectEqual(@as(u64, 0), burin_rasterize_instances_rgba_with_atlases(&insts, insts.len, null, null, null, 32, 32, 1, 0, 0, 0, 1));
    try std.testing.expectEqual(@as(u64, 0), burin_rasterize_instances_bgra_premul_with_atlases(&insts, insts.len, null, null, null, 32, 32, 1, 0, 0, 0, 1));
    try std.testing.expectEqual(@as(u64, 0), burin_rasterize_instances_rgba_with_atlases(&bad, bad.len, null, null, &new_px, 32, 32, 1, 0, 0, 0, 1));
    try std.testing.expectEqual(@as(u64, 0), burin_rasterize_instances_bgra_premul_with_atlases(&bad, bad.len, null, null, &new_px, 32, 32, 1, 0, 0, 0, 1));
    try std.testing.expectEqual(@as(u64, 0), burin_rasterize_instances_rgba_with_atlases(null, 1, null, null, &new_px, 32, 32, 1, 0, 0, 0, 1));
    try std.testing.expectEqual(@as(u64, 0), burin_rasterize_instances_bgra_premul_with_atlases(null, 1, null, null, &new_px, 32, 32, 1, 0, 0, 0, 1));
    try std.testing.expect(burin_rasterize_instances_rgba_with_atlases(null, 0, null, null, &new_px, 32, 32, 1, 0, 0, 0, 1) != 0);
}
