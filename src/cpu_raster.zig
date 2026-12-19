const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const spatial_grid = @import("spatial_grid.zig");
const damage_mod = @import("damage.zig");

/// Caller-owned RGBA8 framebuffer. Zero allocations during rasterization.
pub const MAX_FB_DIM: u32 = 8192;

pub const Framebuffer = struct {
    width: u32,
    height: u32,
    pixels: []u8,
    scale_factor: f32 = 1.0,

    pub fn init(width: u32, height: u32, pixels: []u8) Framebuffer {
        return initScaled(width, height, 1.0, pixels);
    }

    pub fn initScaled(width: u32, height: u32, scale_factor: f32, pixels: []u8) Framebuffer {
        assert(width > 0 and width <= MAX_FB_DIM);
        assert(height > 0 and height <= MAX_FB_DIM);
        assert(std.math.isFinite(scale_factor) and scale_factor >= 0.5 and scale_factor <= 4.0);
        const expected: usize = @as(usize, width) * @as(usize, height) * 4;
        assert(pixels.len >= expected);
        return .{
            .width = width,
            .height = height,
            .pixels = pixels[0..expected],
            .scale_factor = scale_factor,
        };
    }

    pub fn clear(self: *Framebuffer, color: theme.Color) void {
        theme.assertValidColor(color);
        const r = floatToU8(color[0]);
        const g = floatToU8(color[1]);
        const b = floatToU8(color[2]);
        const a = floatToU8(color[3]);
        // Store one complete pixel per element, including for unaligned C buffers.
        const pixels: [*]align(1) u32 = @ptrCast(self.pixels.ptr);
        @memset(pixels[0 .. self.pixels.len / 4], @bitCast([4]u8{ r, g, b, a }));
    }

    pub fn clearRect(self: *Framebuffer, x0: u32, y0: u32, x1: u32, y1: u32, color: theme.Color) void {
        theme.assertValidColor(color);
        const cx0 = @min(x0, self.width);
        const cy0 = @min(y0, self.height);
        const cx1 = @min(x1, self.width);
        const cy1 = @min(y1, self.height);
        if (cx0 >= cx1 or cy0 >= cy1) return;
        const r = floatToU8(color[0]);
        const g = floatToU8(color[1]);
        const b = floatToU8(color[2]);
        const a = floatToU8(color[3]);
        var py: u32 = cy0;
        while (py < cy1) : (py += 1) {
            const row_off: usize = @as(usize, py) * @as(usize, self.width) * 4;
            var px: u32 = cx0;
            while (px < cx1) : (px += 1) {
                const off = row_off + @as(usize, px) * 4;
                self.pixels[off + 0] = r;
                self.pixels[off + 1] = g;
                self.pixels[off + 2] = b;
                self.pixels[off + 3] = a;
            }
        }
    }

    /// FNV-1a 64-bit hash of the pixel buffer for exact determinism checks.
    pub fn hash64(self: *const Framebuffer) u64 {
        var h: u64 = 14695981039346656037;
        for (self.pixels) |byte| {
            h ^= byte;
            h *%= 1099511628211;
        }
        return h;
    }

    /// Swizzles straight RGBA8 pixels in-place into premultiplied BGRA8 (`B, G, R, A` in memory)
    /// for direct zero-copy consumption by Win32 top-down DIBs, UpdateLayeredWindow, and DWM surfaces.
    pub fn toBgraPremulInPlace(self: *Framebuffer) void {
        var i: usize = 0;
        while (i + 3 < self.pixels.len) : (i += 4) {
            const r: u32 = self.pixels[i + 0];
            const g: u32 = self.pixels[i + 1];
            const b: u32 = self.pixels[i + 2];
            const a: u32 = self.pixels[i + 3];
            self.pixels[i + 0] = @intCast((b * a + 127) / 255);
            self.pixels[i + 1] = @intCast((g * a + 127) / 255);
            self.pixels[i + 2] = @intCast((r * a + 127) / 255);
        }
    }

    /// Converts straight RGBA8 pixels into premultiplied BGRA8 inside caller-owned `out_bgra`.
    pub fn toBgraPremul(self: *const Framebuffer, out_bgra: []u8) void {
        assert(out_bgra.len >= self.pixels.len);
        var i: usize = 0;
        while (i + 3 < self.pixels.len) : (i += 4) {
            const r: u32 = self.pixels[i + 0];
            const g: u32 = self.pixels[i + 1];
            const b: u32 = self.pixels[i + 2];
            const a: u32 = self.pixels[i + 3];
            out_bgra[i + 0] = @intCast((b * a + 127) / 255);
            out_bgra[i + 1] = @intCast((g * a + 127) / 255);
            out_bgra[i + 2] = @intCast((r * a + 127) / 255);
            out_bgra[i + 3] = @intCast(a);
        }
    }
};

/// Scalar CPU SDF reference rasterizer consuming the exact 128-byte Instance stream.
pub fn rasterize(
    fb: *Framebuffer,
    instances: []const instance.Instance,
    clear_color: theme.Color,
) void {
    rasterizeWithAtlas(fb, instances, clear_color, null, null);
}

/// Full CPU reference rasterizer supporting rects, gradients, frosted-glass backdrop blur,
/// ambient glows, capsule segments, radial arcs, R8 glyph atlas text, and RGBA8 textured images.
/// If `scratch_pixels` is provided (same size as `fb.pixels`), `backdrop_blur` performs
/// a true two-pass separable blur of the underlying framebuffer.
/// Composites `instances` over an existing framebuffer without clearing it,
/// enabling custom background pixel fields/shaders to refract behind `backdrop_blur` glass UI.
pub fn rasterizeOverlayWithAtlas(
    fb: *Framebuffer,
    instances: []const instance.Instance,
    glyph_atlas: ?*const atlas_mod.GlyphAtlas,
    scratch_pixels: ?[]u8,
) void {
    rasterizeOverlayWithAtlases(fb, instances, glyph_atlas, null, scratch_pixels);
}

pub fn rasterizeOverlayWithAtlases(
    fb: *Framebuffer,
    instances: []const instance.Instance,
    glyph_atlas: ?*const atlas_mod.GlyphAtlas,
    image_atlas: ?*const image_atlas_mod.ImageAtlas,
    scratch_pixels: ?[]u8,
) void {
    for (instances) |*raw_inst| {
        const scaled = tryScaleInstanceForFb(raw_inst, fb.scale_factor) orelse continue;
        const inst = &scaled;
        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
        switch (k) {
            .rect => drawRect(fb, inst),
            .glyph => if (glyph_atlas) |ga| drawGlyph(fb, inst, ga),
            .backdrop_blur => drawBackdropBlur(fb, inst, scratch_pixels),
            .glow => drawGlow(fb, inst),
            .segment => drawSegment(fb, inst),
            .arc => drawArc(fb, inst),
            .image => drawImage(fb, inst, image_atlas),
            .bezier_glyph => {},
            .shard => drawShard(fb, inst),
        }
    }
}

fn drawClipped(
    fb: *Framebuffer,
    inst: instance.Instance,
    clip: damage_mod.RectF,
    glyph_atlas: ?*const atlas_mod.GlyphAtlas,
    image_atlas: ?*const image_atlas_mod.ImageAtlas,
) void {
    var clipped = inst;
    if (clipped.clipEnabled()) {
        const cx0 = @max(clipped.clip_rect[0], clip.x);
        const cy0 = @max(clipped.clip_rect[1], clip.y);
        const cx1 = @min(clipped.clip_rect[0] + clipped.clip_rect[2], clip.x + clip.w);
        const cy1 = @min(clipped.clip_rect[1] + clipped.clip_rect[3], clip.y + clip.h);
        clipped.clip_rect = .{ cx0, cy0, @max(0.0, cx1 - cx0), @max(0.0, cy1 - cy0) };
    } else {
        clipped.flags |= instance.Instance.FLAG_CLIP_ENABLED;
        clipped.clip_rect = .{ clip.x, clip.y, clip.w, clip.h };
    }
    const k = std.enums.fromInt(instance.Kind, clipped.kind) orelse unreachable;
    switch (k) {
        .rect => drawRect(fb, &clipped),
        .glyph => if (glyph_atlas) |ga| drawGlyph(fb, &clipped, ga),
        .backdrop_blur => {
            // Both damage paths use a full draw for real blur. The fallback
            // requires a visible card body, but its shadow can reach a dirty
            // region outside the body. Only apply the damage clip to painting.
            const b = backdropBounds(fb, &inst);
            if (b[0] < b[2] and b[1] < b[3]) drawRect(fb, &clipped);
        },
        .glow => drawGlow(fb, &clipped),
        .segment => drawSegment(fb, &clipped),
        .arc => drawArc(fb, &clipped),
        .image => drawImage(fb, &clipped, image_atlas),
        .bezier_glyph => {},
        .shard => drawShard(fb, &clipped),
    }
}

/// Half-open, integer framebuffer coordinates suitable for partial texture uploads.
pub const PixelRect = extern struct { x0: u32, y0: u32, x1: u32, y1: u32 };

/// Converts tracker damage in logical units into half-open framebuffer pixels
/// at `scale`, rounding outward and clipping to `width` x `height`. Writes only
/// `out` and returns the used prefix. Only declared damage is converted here.
/// For tile-grid invalidations use `rasterizeTiledDamageAndUploads`.
/// Full damage, a non-finite rect or an invalid scale reports the whole frame.
/// Empty rects are skipped. Rects may overlap; copy them in any order. When
/// `out` is shorter than the damage, the excess is merged into its last slot.
pub fn damagePixelRects(
    damage: *const damage_mod.DamageTracker,
    width: u32,
    height: u32,
    scale: f32,
    out: []PixelRect,
) error{BufferTooSmall}![]const PixelRect {
    if (width == 0 or height == 0 or (damage.count == 0 and !damage.full_damage)) return out[0..0];
    if (out.len == 0) return error.BufferTooSmall;
    const all = PixelRect{ .x0 = 0, .y0 = 0, .x1 = width, .y1 = height };
    if (damage.full_damage or !std.math.isFinite(scale) or scale <= 0) {
        out[0] = all;
        return out[0..1];
    }
    var n: usize = 0;
    for (damage.rects[0..@min(damage.count, damage_mod.MAX_DAMAGE_RECTS)]) |rect| {
        const x0 = rect.x * scale;
        const y0 = rect.y * scale;
        const x1 = (rect.x + rect.w) * scale;
        const y1 = (rect.y + rect.h) * scale;
        if (!std.math.isFinite(x0) or !std.math.isFinite(y0) or
            !std.math.isFinite(x1) or !std.math.isFinite(y1))
        {
            out[0] = all;
            return out[0..1];
        }
        const r = PixelRect{
            .x0 = pixelEdge(@floor(x0), width),
            .y0 = pixelEdge(@floor(y0), height),
            .x1 = pixelEdge(@ceil(x1), width),
            .y1 = pixelEdge(@ceil(y1), height),
        };
        if (r.x0 >= r.x1 or r.y0 >= r.y1) continue;
        if (n < out.len) {
            out[n] = r;
            n += 1;
        } else {
            const last = &out[out.len - 1];
            last.* = .{
                .x0 = @min(last.x0, r.x0),
                .y0 = @min(last.y0, r.y0),
                .x1 = @max(last.x1, r.x1),
                .y1 = @max(last.y1, r.y1),
            };
        }
    }
    return out[0..n];
}

fn pixelEdge(v: f32, limit: u32) u32 {
    const clamped = std.math.clamp(v, 0, @as(f32, @floatFromInt(limit)));
    return @intCast(@min(@as(u64, limit), @as(u64, @intFromFloat(clamped))));
}

/// A retained straight-RGBA8 surface with memory bounded by draw list size.
/// For small, sparse overlays this avoids a tile grid even at desktop sizes.
/// Keep history storage alive and unmodified while retained. Use setHistory
/// when repurposing storage, even if its address and capacity stay the same.
/// Call invalidate after writing to the surface externally.
pub const DamageRenderer = struct {
    const Key = struct {
        width: u32,
        height: u32,
        pixels: usize,
        history_ptr: usize,
        history_capacity: usize,
        clear: theme.Color,
        glyphs: usize,
        images: usize,
    };

    history: []instance.Instance,
    len: usize = 0,
    key: ?Key = null,
    damage: damage_mod.DamageTracker = .{},
    regions: [damage_mod.MAX_DAMAGE_RECTS]PixelRect = undefined,

    pub fn invalidate(self: *DamageRenderer) void {
        self.key = null;
        self.len = 0;
    }

    pub fn setHistory(self: *DamageRenderer, history: []instance.Instance) void {
        self.history = history;
        self.invalidate();
    }

    fn overlapsHistory(self: *const DamageRenderer, instances: []const instance.Instance) bool {
        if (instances.len == 0 or self.history.len == 0) return false;
        const src = @intFromPtr(instances.ptr);
        const dst = @intFromPtr(self.history.ptr);
        const stride = @sizeOf(instance.Instance);
        return if (src < dst)
            dst - src < instances.len * stride
        else
            src - dst < self.history.len * stride;
    }

    /// Returns the pixels rewritten this call, valid until the next draw.
    /// Overlapping regions are safe to copy in any order. An empty slice means
    /// no upload. Scaling, non-local blur and insufficient or overlapping history
    /// fall back to a full draw without writing history. The next draw is full too.
    pub fn draw(
        self: *DamageRenderer,
        fb: *Framebuffer,
        instances: []const instance.Instance,
        clear_color: theme.Color,
        glyph_atlas: ?*const atlas_mod.GlyphAtlas,
        image_atlas: ?*const image_atlas_mod.ImageAtlas,
        scratch_pixels: ?[]u8,
    ) []const PixelRect {
        const next = Key{
            .width = fb.width,
            .height = fb.height,
            .pixels = @intFromPtr(fb.pixels.ptr),
            .history_ptr = @intFromPtr(self.history.ptr),
            .history_capacity = self.history.len,
            .clear = clear_color,
            .glyphs = @intFromPtr(glyph_atlas),
            .images = @intFromPtr(image_atlas),
        };
        const reusable = self.key != null and self.len <= self.history.len and std.meta.eql(self.key.?, next);
        var retain = fb.scale_factor == 1 and instances.len <= self.history.len and !self.overlapsHistory(instances);
        for (instances) |*inst| {
            if (!isValidInstanceGeometry(inst) or (scratch_pixels != null and inst.kind == @backingInt(instance.Kind.backdrop_blur))) {
                retain = false;
                break;
            }
        }
        if (retain) {
            const w: f32 = @floatFromInt(fb.width);
            const h: f32 = @floatFromInt(fb.height);
            self.damage.diffInstancesWithAtlases(
                if (reusable) self.history[0..self.len] else instances,
                instances,
                w,
                h,
                if (glyph_atlas) |ga| ga.generation else 0,
                if (image_atlas) |ia| ia.generation else 0,
            );
            @memcpy(self.history[0..instances.len], instances);
            self.len = instances.len;
            self.key = next;
        } else {
            self.invalidate();
        }
        if (!retain or !reusable or self.damage.full_damage) {
            rasterizeWithAtlases(fb, instances, clear_color, glyph_atlas, image_atlas, scratch_pixels);
            self.regions[0] = .{ .x0 = 0, .y0 = 0, .x1 = fb.width, .y1 = fb.height };
            return self.regions[0..1];
        }

        // Replay in painter's order for each rectangle. Always clear before
        // replaying so overlaps never accumulate a second layer of alpha.
        const regions = damagePixelRects(&self.damage, fb.width, fb.height, 1, &self.regions) catch unreachable;
        for (regions) |r| {
            fb.clearRect(r.x0, r.y0, r.x1, r.y1, clear_color);
            const clip = damage_mod.RectF{
                .x = @floatFromInt(r.x0),
                .y = @floatFromInt(r.y0),
                .w = @floatFromInt(r.x1 - r.x0),
                .h = @floatFromInt(r.y1 - r.y0),
            };
            for (instances) |inst| drawClipped(fb, inst, clip, glyph_atlas, image_atlas);
        }
        return regions;
    }
};

/// Tile-binned partial-damage CPU SDF rasterizer:
/// Uses `SpatialGrid` (32x32 tiles) and `DamageTracker` dirty rects to clear and
/// re-rasterize ONLY the dirty tiles, achieving bit-for-bit identical pixel parity
/// with full-frame `rasterizeWithAtlas` while skipping untouched regions.
/// Returns the number of 32x32 tiles rasterized.
pub fn rasterizeTiledDamageWithAtlas(
    fb: *Framebuffer,
    instances: []const instance.Instance,
    clear_color: theme.Color,
    glyph_atlas: ?*const atlas_mod.GlyphAtlas,
    scratch_pixels: ?[]u8,
    grid: *spatial_grid.SpatialGrid,
    damage: *const damage_mod.DamageTracker,
) u32 {
    return rasterizeTiledDamageWithAtlases(fb, instances, clear_color, glyph_atlas, null, scratch_pixels, grid, damage);
}

pub fn rasterizeTiledDamageWithAtlases(
    fb: *Framebuffer,
    instances: []const instance.Instance,
    clear_color: theme.Color,
    glyph_atlas: ?*const atlas_mod.GlyphAtlas,
    image_atlas: ?*const image_atlas_mod.ImageAtlas,
    scratch_pixels: ?[]u8,
    grid: *spatial_grid.SpatialGrid,
    damage: *const damage_mod.DamageTracker,
) u32 {
    return tiledDamage(fb, instances, clear_color, glyph_atlas, image_atlas, scratch_pixels, grid, damage).tiles;
}

/// Tiles rasterized plus the framebuffer pixels to upload, borrowed from `out`.
pub const TiledUploads = struct { tiles: u32, rects: []const PixelRect };

/// Renders the frame and returns the pixels a retained host needs to upload.
/// Includes resize, scale, clear color, atlas and glass blur mode invalidations
/// even when `damage` is empty. The upload can be smaller than the tiles
/// redrawn. Rects are half-open and may be copied in any order. An empty slice
/// means no upload. When `out` is shorter than needed, the excess is merged
/// into its last slot. An empty `out` is rejected before the grid or
/// framebuffer change.
pub fn rasterizeTiledDamageAndUploads(
    fb: *Framebuffer,
    instances: []const instance.Instance,
    clear_color: theme.Color,
    glyph_atlas: ?*const atlas_mod.GlyphAtlas,
    image_atlas: ?*const image_atlas_mod.ImageAtlas,
    scratch_pixels: ?[]u8,
    grid: *spatial_grid.SpatialGrid,
    damage: *const damage_mod.DamageTracker,
    out: []PixelRect,
) error{BufferTooSmall}!TiledUploads {
    if (out.len == 0) return error.BufferTooSmall;
    const r = tiledDamage(fb, instances, clear_color, glyph_atlas, image_atlas, scratch_pixels, grid, damage);
    if (r.skipped) return .{ .tiles = 0, .rects = out[0..0] };
    if (r.all) {
        out[0] = .{ .x0 = 0, .y0 = 0, .x1 = fb.width, .y1 = fb.height };
        return .{ .tiles = r.tiles, .rects = out[0..1] };
    }
    const rects = if (!r.glyphs and !r.images)
        damagePixelRects(damage, fb.width, fb.height, fb.scale_factor, out)
    else blk: {
        // The caller's diff may not know about the atlas, so add its users to
        // a copy. Tiles outside them were repainted with identical pixels.
        var touched = damage.*;
        const w = @as(f32, @floatFromInt(fb.width)) / fb.scale_factor;
        const h = @as(f32, @floatFromInt(fb.height)) / fb.scale_factor;
        touched.addAtlasDamage(instances, r.glyphs, r.images, w, h);
        break :blk damagePixelRects(&touched, fb.width, fb.height, fb.scale_factor, out);
    };
    return .{ .tiles = r.tiles, .rects = try rects };
}

/// What one tiled call repainted beyond `damage`: everything, or the users of
/// a glyph or image atlas whose generation or identity changed. `skipped`
/// means `damage` was found redundant and nothing was drawn.
const Repaint = struct { tiles: u32, all: bool = false, glyphs: bool = false, images: bool = false, skipped: bool = false };

fn tiledDamage(
    fb: *Framebuffer,
    instances: []const instance.Instance,
    clear_color: theme.Color,
    glyph_atlas: ?*const atlas_mod.GlyphAtlas,
    image_atlas: ?*const image_atlas_mod.ImageAtlas,
    scratch_pixels: ?[]u8,
    grid: *spatial_grid.SpatialGrid,
    damage: *const damage_mod.DamageTracker,
) Repaint {
    const cur_glyph_gen: u32 = if (glyph_atlas) |ga| ga.generation else 0;
    const cur_image_gen: u32 = if (image_atlas) |ia| ia.generation else 0;
    const cur_glyph_ptr: usize = if (glyph_atlas) |ga| @intFromPtr(ga) else 0;
    const cur_image_ptr: usize = if (image_atlas) |ia| @intFromPtr(ia) else 0;
    const glyph_gen_changed = grid.has_atlas_baseline and
        (grid.last_glyph_atlas_gen != cur_glyph_gen or grid.last_glyph_atlas_ptr != cur_glyph_ptr);
    const image_gen_changed = grid.has_atlas_baseline and
        (grid.last_image_atlas_gen != cur_image_gen or grid.last_image_atlas_ptr != cur_image_ptr);
    // Scratch storage turns glass into real blur; its address does not matter.
    const real_blur = scratch_pixels != null;
    const blur_switched = grid.has_atlas_baseline and grid.last_backdrop_scratch != real_blur;
    const has_backdrop = (real_blur or blur_switched) and hasBackdrop(instances);
    // Scale, clear color and the glass mode change pixels the diff cannot see.
    const restyled = grid.has_atlas_baseline and
        (grid.last_scale_factor != fb.scale_factor or !std.meta.eql(grid.last_clear, clear_color) or
            (blur_switched and has_backdrop));
    const had_baseline = grid.has_atlas_baseline;
    grid.has_atlas_baseline = true;
    grid.last_glyph_atlas_gen = cur_glyph_gen;
    grid.last_image_atlas_gen = cur_image_gen;
    grid.last_glyph_atlas_ptr = cur_glyph_ptr;
    grid.last_image_atlas_ptr = cur_image_ptr;
    grid.last_scale_factor = fb.scale_factor;
    grid.last_clear = clear_color;
    grid.last_backdrop_scratch = real_blur;
    // Retained pixels and bins are stale at a new size, whatever the diff says.
    const resized = grid.setViewport(fb.width, fb.height);

    const force_full = damage.full_damage or glyph_gen_changed or image_gen_changed or resized or restyled;
    if (damage.count == 0 and !force_full) return .{ .tiles = 0 };
    // The tracker re-damages atlas users when it has no generation baseline.
    // This grid kept its own, and an identical list drawn from the same
    // atlases repaints the same pixels.
    if (damage.unknown_atlas_only and had_baseline and !force_full) return .{ .tiles = 0, .skipped = true };
    const repaint: Repaint = .{ .tiles = grid.cols * grid.rows, .all = resized or restyled, .glyphs = glyph_gen_changed, .images = image_gen_changed };

    const has_backdrop_blur = real_blur and has_backdrop;
    const grid_max_w = grid.cols * spatial_grid.TILE_SIZE;
    const grid_max_h = grid.rows * spatial_grid.TILE_SIZE;
    if (@abs(fb.scale_factor - 1.0) > 1e-4 or
        fb.width > grid_max_w or
        fb.height > grid_max_h or
        has_backdrop_blur)
    {
        rasterizeWithAtlases(fb, instances, clear_color, glyph_atlas, image_atlas, scratch_pixels);
        var r = repaint;
        r.all = r.all or has_backdrop_blur; // blur samples outside its bounds
        return r;
    }
    grid.build(instances) catch {
        // The replay rewrites every pixel, so report every pixel. The host
        // then matches a full raster even where the retained pixels outside
        // the damage did not, such as a surface last written elsewhere.
        rasterizeWithAtlases(fb, instances, clear_color, glyph_atlas, image_atlas, scratch_pixels);
        var r = repaint;
        r.all = true;
        return r;
    };

    const ts: u32 = spatial_grid.TILE_SIZE;
    var dirty_tiles: u32 = 0;

    var tr: u32 = 0;
    while (tr < grid.rows) : (tr += 1) {
        const ty0: u32 = tr * ts;
        const ty1: u32 = @min(fb.height, ty0 + ts);
        const tile_rect_y: f32 = @floatFromInt(ty0);
        const tile_rect_h: f32 = @floatFromInt(ty1 - ty0);

        var tc: u32 = 0;
        while (tc < grid.cols) : (tc += 1) {
            const tx0: u32 = tc * ts;
            const tx1: u32 = @min(fb.width, tx0 + ts);
            const tile_rect: damage_mod.RectF = .{
                .x = @floatFromInt(tx0),
                .y = tile_rect_y,
                .w = @floatFromInt(tx1 - tx0),
                .h = tile_rect_h,
            };

            var is_dirty = force_full;
            if (!is_dirty) {
                var di: u32 = 0;
                while (di < damage.count) : (di += 1) {
                    if (damage.rects[di].intersects(tile_rect)) {
                        is_dirty = true;
                        break;
                    }
                }
            }
            if (!is_dirty) continue;

            dirty_tiles += 1;
            fb.clearRect(tx0, ty0, tx1, ty1, clear_color);

            const bucket = grid.queryTile(tc, tr);
            for (bucket) |inst_idx| {
                if (!isValidInstanceGeometry(&instances[inst_idx])) continue;
                drawClipped(fb, instances[inst_idx], tile_rect, glyph_atlas, image_atlas);
            }
        }
    }
    var r = repaint;
    r.tiles = dirty_tiles;
    return r;
}

fn hasBackdrop(instances: []const instance.Instance) bool {
    for (instances) |*inst| {
        if (inst.kind == @backingInt(instance.Kind.backdrop_blur)) return true;
    }
    return false;
}

/// Rasterizes `instances` and converts the framebuffer in-place to premultiplied BGRA8.
pub fn rasterizeBgraPremulWithAtlas(
    fb: *Framebuffer,
    instances: []const instance.Instance,
    clear_color: theme.Color,
    glyph_atlas: ?*const atlas_mod.GlyphAtlas,
    scratch_pixels: ?[]u8,
) void {
    rasterizeWithAtlas(fb, instances, clear_color, glyph_atlas, scratch_pixels);
    fb.toBgraPremulInPlace();
}

pub fn rasterizeWithAtlas(
    fb: *Framebuffer,
    instances: []const instance.Instance,
    clear_color: theme.Color,
    glyph_atlas: ?*const atlas_mod.GlyphAtlas,
    scratch_pixels: ?[]u8,
) void {
    rasterizeWithAtlases(fb, instances, clear_color, glyph_atlas, null, scratch_pixels);
}

pub fn rasterizeWithAtlases(
    fb: *Framebuffer,
    instances: []const instance.Instance,
    clear_color: theme.Color,
    glyph_atlas: ?*const atlas_mod.GlyphAtlas,
    image_atlas: ?*const image_atlas_mod.ImageAtlas,
    scratch_pixels: ?[]u8,
) void {
    fb.clear(clear_color);
    rasterizeOverlayWithAtlases(fb, instances, glyph_atlas, image_atlas, scratch_pixels);
}

pub fn isValidInstanceGeometry(inst: *const instance.Instance) bool {
    const k = std.enums.fromInt(instance.Kind, inst.kind) orelse return false;
    for (inst.rect) |v| if (!std.math.isFinite(v)) return false;
    for (inst.radii) |v| if (!std.math.isFinite(v)) return false;
    for (inst.fill_rgba) |v| if (!std.math.isFinite(v)) return false;
    for (inst.border_rgba) |v| if (!std.math.isFinite(v)) return false;
    for (inst.shadow_rgba) |v| if (!std.math.isFinite(v)) return false;
    if (!std.math.isFinite(inst.border_width) or inst.border_width < 0.0) return false;
    if (!std.math.isFinite(inst.shadow_blur) or inst.shadow_blur < 0.0) return false;
    if (!std.math.isFinite(inst.shadow_offset_x) or !std.math.isFinite(inst.shadow_offset_y)) return false;
    if (inst.clipEnabled()) {
        for (inst.clip_rect) |v| if (!std.math.isFinite(v)) return false;
        if (!std.math.isFinite(inst.clip_rect[0] + inst.clip_rect[2]) or
            !std.math.isFinite(inst.clip_rect[1] + inst.clip_rect[3])) return false;
    }
    switch (k) {
        .rect, .backdrop_blur, .glow, .glyph, .image, .bezier_glyph => {
            if (inst.rect[2] < 0.0 or inst.rect[3] < 0.0) return false;
            if (!std.math.isFinite(inst.rect[0] + inst.rect[2]) or
                !std.math.isFinite(inst.rect[1] + inst.rect[3])) return false;
        },
        .arc => {
            if (inst.rect[2] < 0.0 or inst.rect[3] < 0.0) return false;
        },
        .segment, .shard => {},
    }
    return true;
}

pub fn tryScaleInstanceForFb(inst: *const instance.Instance, scale: f32) ?instance.Instance {
    if (!std.math.isFinite(scale) or scale <= 0.0) return null;
    if (!isValidInstanceGeometry(inst)) return null;
    if (@abs(scale - 1.0) <= 1e-4) return inst.*;
    var out = inst.*;
    const k = std.enums.fromInt(instance.Kind, out.kind) orelse return null;
    switch (k) {
        .glyph, .image, .bezier_glyph => {
            // Scale logical screen rect into physical framebuffer pixels; preserve physical atlas UVs in `radii`.
            out.rect[0] *= scale;
            out.rect[1] *= scale;
            out.rect[2] *= scale;
            out.rect[3] *= scale;
        },
        .arc => {
            // rect = (cx, cy, radius, thickness); radii = (start_a, sweep_a, glow, 0).
            out.rect[0] *= scale;
            out.rect[1] *= scale;
            out.rect[2] *= scale;
            out.rect[3] *= scale;
            out.radii[2] *= scale;
        },
        else => {
            out.rect[0] *= scale;
            out.rect[1] *= scale;
            out.rect[2] *= scale;
            out.rect[3] *= scale;
            out.radii[0] *= scale;
            out.radii[1] *= scale;
            out.radii[2] *= scale;
            out.radii[3] *= scale;
        },
    }
    if (out.clipEnabled()) {
        out.clip_rect[0] *= scale;
        out.clip_rect[1] *= scale;
        out.clip_rect[2] *= scale;
        out.clip_rect[3] *= scale;
    }
    out.border_width *= scale;
    out.shadow_blur *= scale;
    if (!out.gradientEnabled()) out.shadow_offset_x *= scale;
    if (!out.specularRimEnabled()) out.shadow_offset_y *= scale;
    if (!isValidInstanceGeometry(&out)) return null;
    return out;
}

pub fn scaleInstanceForFb(inst: *const instance.Instance, scale: f32) ?instance.Instance {
    return tryScaleInstanceForFb(inst, scale);
}

fn computeClippedBounds(fb: *const Framebuffer, inst: *const instance.Instance, min_x: f32, min_y: f32, max_x: f32, max_y: f32) [4]u32 {
    if (!std.math.isFinite(min_x) or !std.math.isFinite(min_y) or
        !std.math.isFinite(max_x) or !std.math.isFinite(max_y))
    {
        return .{ 0, 0, 0, 0 };
    }
    const fb_w_f: f32 = @floatFromInt(fb.width);
    const fb_h_f: f32 = @floatFromInt(fb.height);
    var x0_f = min_x;
    var y0_f = min_y;
    var x1_f = max_x;
    var y1_f = max_y;

    if (inst.clipEnabled()) {
        if (!std.math.isFinite(inst.clip_rect[0]) or !std.math.isFinite(inst.clip_rect[1]) or
            !std.math.isFinite(inst.clip_rect[2]) or !std.math.isFinite(inst.clip_rect[3]) or
            inst.clip_rect[2] <= 0.0 or inst.clip_rect[3] <= 0.0)
        {
            return .{ 0, 0, 0, 0 };
        }
        const clip_x1 = inst.clip_rect[0] + inst.clip_rect[2];
        const clip_y1 = inst.clip_rect[1] + inst.clip_rect[3];
        if (!std.math.isFinite(clip_x1) or !std.math.isFinite(clip_y1)) return .{ 0, 0, 0, 0 };
        x0_f = @max(x0_f, inst.clip_rect[0]);
        y0_f = @max(y0_f, inst.clip_rect[1]);
        x1_f = @min(x1_f, clip_x1);
        y1_f = @min(y1_f, clip_y1);
    }

    x0_f = std.math.clamp(x0_f, 0.0, fb_w_f);
    y0_f = std.math.clamp(y0_f, 0.0, fb_h_f);
    x1_f = std.math.clamp(x1_f, 0.0, fb_w_f);
    y1_f = std.math.clamp(y1_f, 0.0, fb_h_f);
    if (!std.math.isFinite(x0_f) or !std.math.isFinite(y0_f) or
        !std.math.isFinite(x1_f) or !std.math.isFinite(y1_f) or
        x1_f <= x0_f or y1_f <= y0_f)
    {
        return .{ 0, 0, 0, 0 };
    }

    const x0: u32 = @min(fb.width, @as(u32, @intFromFloat(@floor(x0_f))));
    const y0: u32 = @min(fb.height, @as(u32, @intFromFloat(@floor(y0_f))));
    const x1: u32 = @min(fb.width, @as(u32, @intFromFloat(@ceil(x1_f))));
    const y1: u32 = @min(fb.height, @as(u32, @intFromFloat(@ceil(y1_f))));
    if (x0 >= x1 or y0 >= y1) return .{ 0, 0, 0, 0 };
    return .{ x0, y0, x1, y1 };
}

inline fn pixelClipped(inst: *const instance.Instance, sx: f32, sy: f32) bool {
    if (!inst.clipEnabled()) return false;
    if (inst.clip_rect[2] <= 0.0 or inst.clip_rect[3] <= 0.0) return true;
    return sx < inst.clip_rect[0] or sy < inst.clip_rect[1] or
        sx > inst.clip_rect[0] + inst.clip_rect[2] or sy > inst.clip_rect[1] + inst.clip_rect[3];
}

fn drawRect(fb: *Framebuffer, inst: *const instance.Instance) void {
    if (inst.rect[2] <= 0.0 or inst.rect[3] <= 0.0) return;

    const grad = inst.gradientEnabled();
    const spec = inst.specularRimEnabled();
    const shadow_ox, const shadow_oy = inst.rectShadowOffset();
    const pad = inst.rectVisualPad();

    const b = computeClippedBounds(
        fb,
        inst,
        inst.rect[0] - pad,
        inst.rect[1] - pad,
        inst.rect[0] + inst.rect[2] + pad,
        inst.rect[1] + inst.rect[3] + pad,
    );
    const x0 = b[0];
    const y0 = b[1];
    const x1 = b[2];
    const y1 = b[3];
    if (x0 >= x1 or y0 >= y1) return;
    assert(x1 <= fb.width and y1 <= fb.height);

    const half_w = inst.rect[2] * 0.5;
    const half_h = inst.rect[3] * 0.5;
    const cx = inst.rect[0] + half_w;
    const cy = inst.rect[1] + half_h;
    const max_r = @min(half_w, half_h);
    const r4 = [4]f32{
        std.math.clamp(inst.radii[0], 0.0, max_r),
        std.math.clamp(inst.radii[1], 0.0, max_r),
        std.math.clamp(inst.radii[2], 0.0, max_r),
        std.math.clamp(inst.radii[3], 0.0, max_r),
    };
    const radius = @max(@max(r4[0], r4[1]), @max(r4[2], r4[3]));

    const has_shadow = inst.shadow_rgba[3] > 0.001 and inst.shadow_blur > 0.001;
    const has_fill = inst.fill_rgba[3] > 0.001 or (grad and inst.border_rgba[3] > 0.001);
    const has_border = !grad and inst.border_width > 0.001 and inst.border_rgba[3] > 0.001;

    const cos_a = if (grad) @cos(inst.shadow_offset_x) else 1.0;
    const sin_a = if (grad) @sin(inst.shadow_offset_x) else 0.0;

    const clip_valid = !inst.clipEnabled() or (inst.clip_rect[2] > 0.0 and inst.clip_rect[3] > 0.0);
    const fast_opaque = clip_valid and !has_shadow and !grad and !spec and !has_border and inst.fill_rgba[3] >= 1.0;
    const fast_r = floatToU8(inst.fill_rgba[0]);
    const fast_g = floatToU8(inst.fill_rgba[1]);
    const fast_b = floatToU8(inst.fill_rgba[2]);
    const raw_inner_x0 = inst.rect[0] + radius + 1.5;
    const raw_inner_x1 = inst.rect[0] + inst.rect[2] - radius - 1.5;
    const raw_inner_y0 = inst.rect[1] + radius + 1.5;
    const raw_inner_y1 = inst.rect[1] + inst.rect[3] - radius - 1.5;
    const inner_x0 = if (inst.clipEnabled()) @max(raw_inner_x0, inst.clip_rect[0]) else raw_inner_x0;
    const inner_x1 = if (inst.clipEnabled()) @min(raw_inner_x1, inst.clip_rect[0] + inst.clip_rect[2]) else raw_inner_x1;
    const inner_y0 = if (inst.clipEnabled()) @max(raw_inner_y0, inst.clip_rect[1]) else raw_inner_y0;
    const inner_y1 = if (inst.clipEnabled()) @min(raw_inner_y1, inst.clip_rect[1] + inst.clip_rect[3]) else raw_inner_y1;

    var py: u32 = y0;
    while (py < y1) : (py += 1) {
        const sample_y: f32 = @as(f32, @floatFromInt(py)) + 0.5;
        const row_off: usize = @as(usize, py) * @as(usize, fb.width) * 4;
        const ny = (sample_y - inst.rect[1]) / @max(1.0, inst.rect[3]);
        var fast_fx0: u32 = 0;
        var fast_fx1: u32 = 0;
        if (fast_opaque and sample_y >= inner_y0 and sample_y <= inner_y1 and inner_x0 < inner_x1) {
            const fb_w_f: f32 = @floatFromInt(fb.width);
            const clamped_x0 = std.math.clamp(inner_x0, 0.0, fb_w_f);
            const clamped_x1 = std.math.clamp(inner_x1, 0.0, fb_w_f);
            const fx0: u32 = @max(x0, @as(u32, @intFromFloat(@ceil(clamped_x0))));
            const fx1: u32 = @min(x1, @as(u32, @intFromFloat(@floor(clamped_x1))));
            if (fx0 < fx1) {
                fast_fx0 = fx0;
                fast_fx1 = fx1;
                var px_in: u32 = fx0;
                while (px_in < fx1) : (px_in += 1) {
                    const off = row_off + @as(usize, px_in) * 4;
                    fb.pixels[off + 0] = fast_r;
                    fb.pixels[off + 1] = fast_g;
                    fb.pixels[off + 2] = fast_b;
                    fb.pixels[off + 3] = 255;
                }
            }
        }

        var px: u32 = x0;
        while (px < x1) : (px += 1) {
            if (fast_fx0 < fast_fx1 and px >= fast_fx0 and px < fast_fx1) continue;
            const sample_x: f32 = @as(f32, @floatFromInt(px)) + 0.5;
            if (pixelClipped(inst, sample_x, sample_y)) continue;
            const pix_off = row_off + @as(usize, px) * 4;

            if (has_shadow) {
                const sd_shadow = sdRoundedBox4(
                    sample_x - (cx + shadow_ox),
                    sample_y - (cy + shadow_oy),
                    half_w,
                    half_h,
                    r4,
                );
                const sigma = @max(0.5, inst.shadow_blur * 0.5);
                const s_cov = smoothstep(sigma * 2.0, -sigma * 0.5, sd_shadow);
                if (s_cov > 0.001) {
                    blendPixel(fb.pixels[pix_off..][0..4], inst.shadow_rgba, s_cov);
                }
            }

            const sd = sdRoundedBox4(sample_x - cx, sample_y - cy, half_w, half_h, r4);
            const fill_cov = std.math.clamp(0.5 - sd, 0.0, 1.0);
            if (has_fill and fill_cov > 0.001) {
                const col = if (grad) blk: {
                    const nx = (sample_x - inst.rect[0]) / @max(1.0, inst.rect[2]);
                    const t = std.math.clamp((nx - 0.5) * cos_a + (ny - 0.5) * sin_a + 0.5, 0.0, 1.0);
                    break :blk lerpColor(inst.fill_rgba, inst.border_rgba, t);
                } else inst.fill_rgba;
                blendPixel(fb.pixels[pix_off..][0..4], col, fill_cov);
            }

            if (has_border and fill_cov > 0.001) {
                const inner_cov = std.math.clamp(0.5 - (sd + inst.border_width), 0.0, 1.0);
                const ring_cov = @max(0.0, fill_cov - inner_cov);
                if (ring_cov > 0.001) {
                    blendPixel(fb.pixels[pix_off..][0..4], inst.border_rgba, ring_cov);
                }
            }

            if (spec and fill_cov > 0.001) {
                const inner_cov = std.math.clamp(0.5 - (sd + 1.4), 0.0, 1.0);
                const rim_cov = @max(0.0, fill_cov - inner_cov);
                const top_bias = std.math.clamp(1.25 - ny * 1.6, 0.15, 1.0);
                if (rim_cov > 0.001) {
                    blendPixel(fb.pixels[pix_off..][0..4], .{ 1.0, 1.0, 1.0, 0.45 * top_bias }, rim_cov);
                }
            }
        }
    }
}

fn backdropBounds(fb: *const Framebuffer, inst: *const instance.Instance) [4]u32 {
    if (inst.rect[2] <= 0 or inst.rect[3] <= 0) return @splat(0);
    return computeClippedBounds(
        fb,
        inst,
        inst.rect[0],
        inst.rect[1],
        inst.rect[0] + inst.rect[2],
        inst.rect[1] + inst.rect[3],
    );
}

fn drawBackdropBlur(fb: *Framebuffer, inst: *const instance.Instance, scratch_opt: ?[]u8) void {
    const b = backdropBounds(fb, inst);
    const x0 = b[0];
    const y0 = b[1];
    const x1 = b[2];
    const y1 = b[3];
    if (x0 >= x1 or y0 >= y1) return;

    const blur_r: i32 = @intFromFloat(std.math.clamp(inst.shadow_blur, 1.0, 18.0));
    const half_w = inst.rect[2] * 0.5;
    const half_h = inst.rect[3] * 0.5;
    const cx = inst.rect[0] + half_w;
    const cy = inst.rect[1] + half_h;
    const max_r = @min(half_w, half_h);
    const r4 = [4]f32{
        std.math.clamp(inst.radii[0], 0.0, max_r),
        std.math.clamp(inst.radii[1], 0.0, max_r),
        std.math.clamp(inst.radii[2], 0.0, max_r),
        std.math.clamp(inst.radii[3], 0.0, max_r),
    };

    // Two-pass separable box blur (2 iterations approximates Gaussian smoothly).
    if (scratch_opt) |scratch| {
        assert(scratch.len >= fb.pixels.len);
        const w_i: i32 = @intCast(fb.width);
        const h_i: i32 = @intCast(fb.height);
        const x0_i: i32 = @intCast(x0);
        const y0_i: i32 = @intCast(y0);
        const x1_i: i32 = @intCast(x1);
        const y1_i: i32 = @intCast(y1);

        // Horizontal pass into scratch.
        var py_i: i32 = @max(0, y0_i - blur_r);
        const py_end: i32 = @min(h_i, y1_i + blur_r);
        while (py_i < py_end) : (py_i += 1) {
            const row_off: usize = @as(usize, @intCast(py_i)) * @as(usize, fb.width) * 4;
            var px_i: i32 = x0_i;
            while (px_i < x1_i) : (px_i += 1) {
                var sr: u32 = 0;
                var sg: u32 = 0;
                var sb: u32 = 0;
                var cnt: u32 = 0;
                var k: i32 = -blur_r;
                while (k <= blur_r) : (k += 2) {
                    const sx = std.math.clamp(px_i + k, 0, w_i - 1);
                    const off = row_off + @as(usize, @intCast(sx)) * 4;
                    sr += fb.pixels[off + 0];
                    sg += fb.pixels[off + 1];
                    sb += fb.pixels[off + 2];
                    cnt += 1;
                }
                const dst = row_off + @as(usize, @intCast(px_i)) * 4;
                scratch[dst + 0] = @intCast(sr / cnt);
                scratch[dst + 1] = @intCast(sg / cnt);
                scratch[dst + 2] = @intCast(sb / cnt);
                scratch[dst + 3] = 255;
            }
        }

        // Vertical pass composited through rounded SDF mask + glass tint + specular rim.
        var py: u32 = y0;
        while (py < y1) : (py += 1) {
            const sample_y: f32 = @as(f32, @floatFromInt(py)) + 0.5;
            const ny = (sample_y - inst.rect[1]) / @max(1.0, inst.rect[3]);
            const row_off: usize = @as(usize, py) * @as(usize, fb.width) * 4;

            var px: u32 = x0;
            while (px < x1) : (px += 1) {
                const sample_x: f32 = @as(f32, @floatFromInt(px)) + 0.5;
                if (pixelClipped(inst, sample_x, sample_y)) continue;
                const sd = sdRoundedBox4(sample_x - cx, sample_y - cy, half_w, half_h, r4);
                const cov = std.math.clamp(0.5 - sd, 0.0, 1.0);
                if (cov <= 0.001) continue;

                var sr: u32 = 0;
                var sg: u32 = 0;
                var sb: u32 = 0;
                var cnt: u32 = 0;
                var k: i32 = -blur_r;
                while (k <= blur_r) : (k += 2) {
                    const sy = std.math.clamp(@as(i32, @intCast(py)) + k, 0, h_i - 1);
                    const off = @as(usize, @intCast(sy)) * @as(usize, fb.width) * 4 + @as(usize, px) * 4;
                    sr += scratch[off + 0];
                    sg += scratch[off + 1];
                    sb += scratch[off + 2];
                    cnt += 1;
                }

                const pix_off = row_off + @as(usize, px) * 4;
                const blurred: theme.Color = .{
                    @as(f32, @floatFromInt(sr / cnt)) / 255.0,
                    @as(f32, @floatFromInt(sg / cnt)) / 255.0,
                    @as(f32, @floatFromInt(sb / cnt)) / 255.0,
                    1.0,
                };
                blendPixel(fb.pixels[pix_off..][0..4], blurred, cov);

                // Glass tint overlay.
                if (inst.fill_rgba[3] > 0.001) {
                    blendPixel(fb.pixels[pix_off..][0..4], inst.fill_rgba, cov);
                }

                // Subtle top-to-bottom glass sheen.
                const sheen = std.math.clamp(0.10 * (1.0 - ny * 1.4), 0.0, 0.12);
                if (sheen > 0.002) {
                    blendPixel(fb.pixels[pix_off..][0..4], .{ 1.0, 1.0, 1.0, sheen }, cov);
                }

                // Crisp border + top-weighted specular rim.
                if (inst.border_width > 0.001 and inst.border_rgba[3] > 0.001) {
                    const inner_cov = std.math.clamp(0.5 - (sd + inst.border_width), 0.0, 1.0);
                    const ring_cov = @max(0.0, cov - inner_cov);
                    if (ring_cov > 0.001) {
                        const rim_boost = if (inst.specularRimEnabled())
                            std.math.clamp(1.4 - ny * 1.2, 0.35, 1.4)
                        else
                            1.0;
                        const rim_col: theme.Color = .{
                            @min(1.0, inst.border_rgba[0] * rim_boost),
                            @min(1.0, inst.border_rgba[1] * rim_boost),
                            @min(1.0, inst.border_rgba[2] * rim_boost),
                            @min(1.0, inst.border_rgba[3] * rim_boost),
                        };
                        blendPixel(fb.pixels[pix_off..][0..4], rim_col, ring_cov);
                    }
                }
            }
        }
    } else {
        drawRect(fb, inst);
    }
}

fn drawGlow(fb: *Framebuffer, inst: *const instance.Instance) void {
    if (inst.rect[2] <= 0.0 or inst.rect[3] <= 0.0) return;
    const b = computeClippedBounds(fb, inst, inst.rect[0], inst.rect[1], inst.rect[0] + inst.rect[2], inst.rect[1] + inst.rect[3]);
    const x0 = b[0];
    const y0 = b[1];
    const x1 = b[2];
    const y1 = b[3];
    if (x0 >= x1 or y0 >= y1) return;

    const half_w = inst.rect[2] * 0.5;
    const half_h = inst.rect[3] * 0.5;
    const cx = inst.rect[0] + half_w;
    const cy = inst.rect[1] + half_h;
    const inv_w = 1.0 / @max(1e-4, half_w);
    const inv_h = 1.0 / @max(1e-4, half_h);

    var py: u32 = y0;
    while (py < y1) : (py += 1) {
        const sy = @as(f32, @floatFromInt(py)) + 0.5;
        const dy = (sy - cy) * inv_h;
        const dy2 = dy * dy;
        const row_off: usize = @as(usize, py) * @as(usize, fb.width) * 4;
        var px: u32 = x0;
        while (px < x1) : (px += 1) {
            const sx = @as(f32, @floatFromInt(px)) + 0.5;
            if (pixelClipped(inst, sx, sy)) continue;
            const dx = (sx - cx) * inv_w;
            const d2 = dx * dx + dy2;
            if (d2 >= 1.0) continue;
            const t = 1.0 - @sqrt(d2);
            const falloff = t * t * (3.0 - 2.0 * t);
            const pix_off = row_off + @as(usize, px) * 4;
            blendPixel(fb.pixels[pix_off..][0..4], inst.fill_rgba, falloff);
        }
    }
}

fn sdTriangle(px: f32, py: f32, x0: f32, y0: f32, x1: f32, y1: f32, x2: f32, y2: f32) f32 {
    const e0x = x1 - x0;
    const e0y = y1 - y0;
    const e1x = x2 - x1;
    const e1y = y2 - y1;
    const e2x = x0 - x2;
    const e2y = y0 - y2;

    const v0x = px - x0;
    const v0y = py - y0;
    const v1x = px - x1;
    const v1y = py - y1;
    const v2x = px - x2;
    const v2y = py - y2;

    const t0 = std.math.clamp((v0x * e0x + v0y * e0y) / @max(e0x * e0x + e0y * e0y, 1e-6), 0.0, 1.0);
    const t1 = std.math.clamp((v1x * e1x + v1y * e1y) / @max(e1x * e1x + e1y * e1y, 1e-6), 0.0, 1.0);
    const t2 = std.math.clamp((v2x * e2x + v2y * e2y) / @max(e2x * e2x + e2y * e2y, 1e-6), 0.0, 1.0);

    const pq0x = v0x - e0x * t0;
    const pq0y = v0y - e0y * t0;
    const pq1x = v1x - e1x * t1;
    const pq1y = v1y - e1y * t1;
    const pq2x = v2x - e2x * t2;
    const pq2y = v2y - e2y * t2;

    const s: f32 = if ((e0x * e2y - e0y * e2x) >= 0.0) 1.0 else -1.0;
    const d0x = pq0x * pq0x + pq0y * pq0y;
    const d0y = s * (v0x * e0y - v0y * e0x);
    const d1x = pq1x * pq1x + pq1y * pq1y;
    const d1y = s * (v1x * e1y - v1y * e1x);
    const d2x = pq2x * pq2x + pq2y * pq2y;
    const d2y = s * (v2x * e2y - v2y * e2x);

    const min_dx = @min(@min(d0x, d1x), d2x);
    const min_dy = @min(@min(d0y, d1y), d2y);
    return -@sqrt(min_dx) * (if (min_dy >= 0.0) @as(f32, 1.0) else @as(f32, -1.0));
}

fn drawShard(fb: *Framebuffer, inst: *const instance.Instance) void {
    const x0 = inst.rect[0];
    const y0 = inst.rect[1];
    const x1 = inst.rect[2];
    const y1 = inst.rect[3];
    const x2 = inst.radii[0];
    const y2 = inst.radii[1];

    const e0x = x1 - x0;
    const e0y = y1 - y0;
    const e2x = x0 - x2;
    const e2y = y0 - y2;
    if (@abs(e0x * e2y - e0y * e2x) <= 1e-4) return;

    const half_bw = inst.border_width * 0.5;
    const pad = @max(0.5, half_bw) + 2.0;
    const min_x = @min(@min(x0, x1), x2) - pad;
    const min_y = @min(@min(y0, y1), y2) - pad;
    const max_x = @max(@max(x0, x1), x2) + pad;
    const max_y = @max(@max(y0, y1), y2) + pad;

    const b = computeClippedBounds(fb, inst, min_x, min_y, max_x, max_y);
    if (b[0] >= b[2] or b[1] >= b[3]) return;

    const has_border = inst.border_width > 0.05 and inst.border_rgba[3] > 0.001;

    var py: u32 = b[1];
    while (py < b[3]) : (py += 1) {
        const sy = @as(f32, @floatFromInt(py)) + 0.5;
        const row_off: usize = @as(usize, py) * @as(usize, fb.width) * 4;
        var px: u32 = b[0];
        while (px < b[2]) : (px += 1) {
            const sx = @as(f32, @floatFromInt(px)) + 0.5;
            if (pixelClipped(inst, sx, sy)) continue;
            const d = sdTriangle(sx, sy, x0, y0, x1, y1, x2, y2);
            const pix_off = row_off + @as(usize, px) * 4;
            const cov = std.math.clamp(0.5 - d, 0.0, 1.0);
            if (cov > 0.001) {
                blendPixel(fb.pixels[pix_off..][0..4], inst.fill_rgba, cov);
            }
            if (has_border) {
                const bcov = std.math.clamp(0.5 - (@abs(d) - half_bw), 0.0, 1.0);
                if (bcov > 0.001) {
                    blendPixel(fb.pixels[pix_off..][0..4], inst.border_rgba, bcov);
                }
            }
        }
    }
}

fn drawSegment(fb: *Framebuffer, inst: *const instance.Instance) void {
    const ax = inst.rect[0];
    const ay = inst.rect[1];
    const bx = inst.rect[2];
    const by = inst.rect[3];
    const r = @max(0.5, inst.border_width * 0.5);
    const glow = inst.shadow_blur;
    const pad = r + glow + 2.0;

    const b = computeClippedBounds(fb, inst, @min(ax, bx) - pad, @min(ay, by) - pad, @max(ax, bx) + pad, @max(ay, by) + pad);
    const x0 = b[0];
    const y0 = b[1];
    const x1 = b[2];
    const y1 = b[3];
    if (x0 >= x1 or y0 >= y1) return;

    const has_glow = glow > 0.1 and inst.shadow_rgba[3] > 0.001;

    var py: u32 = y0;
    while (py < y1) : (py += 1) {
        const sy = @as(f32, @floatFromInt(py)) + 0.5;
        const row_off: usize = @as(usize, py) * @as(usize, fb.width) * 4;
        var px: u32 = x0;
        while (px < x1) : (px += 1) {
            const sx = @as(f32, @floatFromInt(px)) + 0.5;
            if (pixelClipped(inst, sx, sy)) continue;
            const d = atlas_mod.sdSegment(sx, sy, ax, ay, bx, by);
            const pix_off = row_off + @as(usize, px) * 4;
            if (has_glow and d < r + glow) {
                const gt = std.math.clamp(1.0 - (d - r) / glow, 0.0, 1.0);
                blendPixel(fb.pixels[pix_off..][0..4], inst.shadow_rgba, gt * gt);
            }
            const cov = std.math.clamp(0.5 + (r - d), 0.0, 1.0);
            if (cov > 0.001) {
                blendPixel(fb.pixels[pix_off..][0..4], inst.fill_rgba, cov);
            }
        }
    }
}

fn drawArc(fb: *Framebuffer, inst: *const instance.Instance) void {
    const cx = inst.rect[0];
    const cy = inst.rect[1];
    const radius = inst.rect[2];
    const thickness = @max(1.0, inst.rect[3]);
    if (radius <= 0.5) return;

    const start_a = inst.radii[0];
    const sweep_a = std.math.clamp(inst.radii[1], 0.0, std.math.pi * 2.0);
    if (sweep_a <= 0.001) return;

    const glow = inst.radii[2];
    const half_t = thickness * 0.5;
    const pad = radius + half_t + glow + 2.0;

    const b = computeClippedBounds(fb, inst, cx - pad, cy - pad, cx + pad, cy + pad);
    const x0 = b[0];
    const y0 = b[1];
    const x1 = b[2];
    const y1 = b[3];
    if (x0 >= x1 or y0 >= y1) return;

    const end_a = start_a + sweep_a;
    const cap0_x = cx + @cos(start_a) * radius;
    const cap0_y = cy + @sin(start_a) * radius;
    const cap1_x = cx + @cos(end_a) * radius;
    const cap1_y = cy + @sin(end_a) * radius;
    const has_glow = glow > 0.1 and inst.shadow_rgba[3] > 0.001;

    var py: u32 = y0;
    while (py < y1) : (py += 1) {
        const sy = @as(f32, @floatFromInt(py)) + 0.5;
        const dy = sy - cy;
        const row_off: usize = @as(usize, py) * @as(usize, fb.width) * 4;
        var px: u32 = x0;
        while (px < x1) : (px += 1) {
            const sx = @as(f32, @floatFromInt(px)) + 0.5;
            if (pixelClipped(inst, sx, sy)) continue;
            const dx = sx - cx;
            const dist2 = dx * dx + dy * dy;
            const max_rad = radius + half_t + glow + 1.5;
            const min_rad = @max(0.0, radius - half_t - glow - 1.5);
            if (dist2 > max_rad * max_rad or dist2 < min_rad * min_rad) continue;
            const dist = @sqrt(dist2);
            const two_pi: f32 = std.math.pi * 2.0;
            var ang = @mod(std.math.atan2(dy, dx) - start_a, two_pi);
            if (ang < 0.0) ang += two_pi;

            const d: f32 = if (ang <= sweep_a)
                @abs(dist - radius)
            else blk: {
                const d0 = @sqrt((sx - cap0_x) * (sx - cap0_x) + (sy - cap0_y) * (sy - cap0_y));
                const d1 = @sqrt((sx - cap1_x) * (sx - cap1_x) + (sy - cap1_y) * (sy - cap1_y));
                break :blk @min(d0, d1);
            };

            const pix_off = row_off + @as(usize, px) * 4;
            if (has_glow and d < half_t + glow) {
                const gt = std.math.clamp(1.0 - (d - half_t) / glow, 0.0, 1.0);
                blendPixel(fb.pixels[pix_off..][0..4], inst.shadow_rgba, gt * gt);
            }
            const cov = std.math.clamp(0.5 + (half_t - d), 0.0, 1.0);
            if (cov > 0.001) {
                blendPixel(fb.pixels[pix_off..][0..4], inst.fill_rgba, cov);
            }
        }
    }
}

fn drawGlyph(fb: *Framebuffer, inst: *const instance.Instance, ga: *const atlas_mod.GlyphAtlas) void {
    if (inst.rect[2] <= 0.0 or inst.rect[3] <= 0.0) return;
    const b = computeClippedBounds(fb, inst, inst.rect[0], inst.rect[1], inst.rect[0] + inst.rect[2], inst.rect[1] + inst.rect[3]);
    const x0 = b[0];
    const y0 = b[1];
    const x1 = b[2];
    const y1 = b[3];
    if (x0 >= x1 or y0 >= y1) return;

    const uv_x0 = inst.radii[0];
    const uv_y0 = inst.radii[1];
    const uw = inst.radii[2] - uv_x0;
    const vh = inst.radii[3] - uv_y0;
    if (uw <= 0.0 or vh <= 0.0) return;

    const inv_rw = 1.0 / inst.rect[2];
    const inv_rh = 1.0 / inst.rect[3];

    var py: u32 = y0;
    while (py < y1) : (py += 1) {
        const sy = @as(f32, @floatFromInt(py)) + 0.5;
        const raw_ty = (sy - inst.rect[1]) * inv_rh;
        if (raw_ty < 0.0 or raw_ty > 1.0) continue;
        const ty = std.math.clamp(raw_ty, 0.0, 0.9999);
        const av: u32 = @intFromFloat(std.math.clamp(uv_y0 + ty * vh, 0.0, @as(f32, @floatFromInt(atlas_mod.ATLAS_H - 1))));
        const a_row: usize = @as(usize, av) * @as(usize, atlas_mod.ATLAS_W);
        const row_off: usize = @as(usize, py) * @as(usize, fb.width) * 4;

        var px: u32 = x0;
        while (px < x1) : (px += 1) {
            const sx = @as(f32, @floatFromInt(px)) + 0.5;
            if (pixelClipped(inst, sx, sy)) continue;
            const raw_tx = (sx - inst.rect[0]) * inv_rw;
            if (raw_tx < 0.0 or raw_tx > 1.0) continue;
            const tx = std.math.clamp(raw_tx, 0.0, 0.9999);
            const au: u32 = @intFromFloat(std.math.clamp(uv_x0 + tx * uw, 0.0, @as(f32, @floatFromInt(atlas_mod.ATLAS_W - 1))));
            const cov_u8 = ga.pixels[a_row + au];
            if (cov_u8 == 0) continue;
            const cov = @as(f32, @floatFromInt(cov_u8)) / 255.0;
            const pix_off = row_off + @as(usize, px) * 4;
            blendPixel(fb.pixels[pix_off..][0..4], inst.fill_rgba, cov);
        }
    }
}

/// Renders an RGBA8 textured image quad (`Kind.image`) with rounded-corner SDF clipping
/// (`inst.shadow_offset_x` stores the corner radius) and optional border ring (`inst.border_width`).
fn drawImage(fb: *Framebuffer, inst: *const instance.Instance, ia_opt: ?*const image_atlas_mod.ImageAtlas) void {
    if (inst.rect[2] <= 0.0 or inst.rect[3] <= 0.0) return;
    const b = computeClippedBounds(fb, inst, inst.rect[0], inst.rect[1], inst.rect[0] + inst.rect[2], inst.rect[1] + inst.rect[3]);
    const x0 = b[0];
    const y0 = b[1];
    const x1 = b[2];
    const y1 = b[3];
    if (x0 >= x1 or y0 >= y1) return;

    const uv_x0 = inst.radii[0];
    const uv_y0 = inst.radii[1];
    const uw = inst.radii[2] - uv_x0;
    const vh = inst.radii[3] - uv_y0;
    if (uw <= 0.0 or vh <= 0.0 or !std.math.isFinite(uw) or !std.math.isFinite(vh)) return;

    const half_w = inst.rect[2] * 0.5;
    const half_h = inst.rect[3] * 0.5;
    const cx = inst.rect[0] + half_w;
    const cy = inst.rect[1] + half_h;
    const corner_r = std.math.clamp(inst.shadow_offset_x, 0.0, @min(half_w, half_h));
    const has_border = inst.border_width > 0.001 and inst.border_rgba[3] > 0.001;
    const is_multiply = inst.multiplyBlendEnabled();

    const inv_rw = 1.0 / inst.rect[2];
    const inv_rh = 1.0 / inst.rect[3];
    if (!std.math.isFinite(inv_rw) or !std.math.isFinite(inv_rh)) return;
    // Sprite cells keep bilinear taps on their own texel centers. Zero is a no-op.
    const taps: [4]f32 = if (inst.flags & instance.Instance.FLAG_IMAGE_TAPS != 0) inst.shadow_rgba else @splat(0);

    var py: u32 = y0;
    while (py < y1) : (py += 1) {
        const sample_y: f32 = @as(f32, @floatFromInt(py)) + 0.5;
        const ty = @min(@max(std.math.clamp((sample_y - inst.rect[1]) * inv_rh, 0.0, 1.0), taps[1]), 1.0 - taps[3]);
        const row = if (ia_opt) |ia| ia.linearRow(uv_y0 + ty * vh) else null;
        const row_off: usize = @as(usize, py) * @as(usize, fb.width) * 4;

        var px: u32 = x0;
        while (px < x1) : (px += 1) {
            const sample_x: f32 = @as(f32, @floatFromInt(px)) + 0.5;
            if (pixelClipped(inst, sample_x, sample_y)) continue;
            const sd = sdRoundedBox(sample_x - cx, sample_y - cy, half_w, half_h, corner_r);
            const cov = std.math.clamp(0.5 - sd, 0.0, 1.0);
            if (cov <= 0.001) continue;

            const tex_col: theme.Color = if (row) |r| blk: {
                const tx = @min(@max(std.math.clamp((sample_x - inst.rect[0]) * inv_rw, 0.0, 1.0), taps[0]), 1.0 - taps[2]);
                const rgba: @Vector(4, f32) = r.sample(uv_x0 + tx * uw);
                break :blk rgba * @as(@Vector(4, f32), inst.fill_rgba);
            } else inst.fill_rgba;

            const pix_off = row_off + @as(usize, px) * 4;
            if (is_multiply) {
                var out_col: theme.Color = .{ 0.0, 0.0, 0.0, 0.0 };
                if (tex_col[3] > 0.001) {
                    out_col = porterDuffOverColor(out_col, tex_col, cov);
                }
                if (has_border) {
                    const inner_cov = std.math.clamp(0.5 - (sd + inst.border_width), 0.0, 1.0);
                    const ring_cov = @max(0.0, cov - inner_cov);
                    if (ring_cov > 0.001) {
                        out_col = porterDuffOverColor(out_col, inst.border_rgba, ring_cov);
                    }
                }
                if (out_col[3] > 0.0001) {
                    blendMultiplyPixel(fb.pixels[pix_off..][0..4], out_col, 1.0);
                }
            } else {
                if (tex_col[3] > 0.001) {
                    blendPixel(fb.pixels[pix_off..][0..4], tex_col, cov);
                }
                if (has_border) {
                    const inner_cov = std.math.clamp(0.5 - (sd + inst.border_width), 0.0, 1.0);
                    const ring_cov = @max(0.0, cov - inner_cov);
                    if (ring_cov > 0.001) {
                        blendPixel(fb.pixels[pix_off..][0..4], inst.border_rgba, ring_cov);
                    }
                }
            }
        }
    }
}

/// Signed distance to an axis-aligned rounded box centered at the origin.
pub fn sdRoundedBox(px: f32, py: f32, bx: f32, by: f32, r: f32) f32 {
    const qx = @abs(px) - bx + r;
    const qy = @abs(py) - by + r;
    const ox = @max(qx, 0.0);
    const oy = @max(qy, 0.0);
    const outside = @sqrt(ox * ox + oy * oy);
    const inside = @min(@max(qx, qy), 0.0);
    return outside + inside - r;
}

/// Signed distance to an axis-aligned rounded box centered at the origin with per-corner radii `[tl, tr, br, bl]`.
pub fn sdRoundedBox4(px: f32, py: f32, bx: f32, by: f32, radii: [4]f32) f32 {
    const r = if (px > 0.0)
        (if (py > 0.0) radii[2] else radii[1])
    else
        (if (py > 0.0) radii[3] else radii[0]);
    return sdRoundedBox(px, py, bx, by, r);
}

fn lerpColor(a: theme.Color, b: theme.Color, t: f32) theme.Color {
    return .{
        a[0] + (b[0] - a[0]) * t,
        a[1] + (b[1] - a[1]) * t,
        a[2] + (b[2] - a[2]) * t,
        a[3] + (b[3] - a[3]) * t,
    };
}

fn smoothstep(edge0: f32, edge1: f32, x: f32) f32 {
    const denom = edge1 - edge0;
    if (@abs(denom) < 1e-6) return 0.0;
    const t = std.math.clamp((x - edge0) / denom, 0.0, 1.0);
    return t * t * (3.0 - 2.0 * t);
}

fn blendPixel(dst: *[4]u8, src: theme.Color, coverage: f32) void {
    const sa = std.math.clamp(src[3] * coverage, 0.0, 1.0);
    if (sa <= 0.0) return;
    const inv_sa = 1.0 - sa;

    const dr = @as(f32, @floatFromInt(dst[0])) / 255.0;
    const dg = @as(f32, @floatFromInt(dst[1])) / 255.0;
    const db = @as(f32, @floatFromInt(dst[2])) / 255.0;
    const da = @as(f32, @floatFromInt(dst[3])) / 255.0;

    const out_a = sa + da * inv_sa;
    if (out_a <= 1e-6) {
        dst.* = .{ 0, 0, 0, 0 };
        return;
    }
    const dst_w = da * inv_sa;
    const inv_out_a = 1.0 / out_a;
    dst[0] = floatToU8((src[0] * sa + dr * dst_w) * inv_out_a);
    dst[1] = floatToU8((src[1] * sa + dg * dst_w) * inv_out_a);
    dst[2] = floatToU8((src[2] * sa + db * dst_w) * inv_out_a);
    dst[3] = floatToU8(out_a);
}

fn porterDuffOverColor(dst: theme.Color, src: theme.Color, coverage: f32) theme.Color {
    const sa = std.math.clamp(src[3] * coverage, 0.0, 1.0);
    if (sa <= 0.0001) return dst;
    const inv_sa = 1.0 - sa;
    const out_a = sa + dst[3] * inv_sa;
    if (out_a <= 0.0001) return .{ 0.0, 0.0, 0.0, 0.0 };
    const inv_out_a = 1.0 / out_a;
    return .{
        (src[0] * sa + dst[0] * dst[3] * inv_sa) * inv_out_a,
        (src[1] * sa + dst[1] * dst[3] * inv_sa) * inv_out_a,
        (src[2] * sa + dst[2] * dst[3] * inv_sa) * inv_out_a,
        out_a,
    };
}

/// W3C Compositing & Blending Level 1 `multiply` over Porter-Duff `source-over`
/// on straight RGBA8 destination pixels:
///   out_a = as + ab * (1 - as)
///   Co * out_a = (Cs * Cb) * as * ab + Cs * as * (1 - ab) + Cb * ab * (1 - as)
fn blendMultiplyPixel(dst: *[4]u8, src: theme.Color, coverage: f32) void {
    const sa = std.math.clamp(src[3] * coverage, 0.0, 1.0);
    if (sa <= 0.0) return;
    const inv_sa = 1.0 - sa;

    const dr = @as(f32, @floatFromInt(dst[0])) / 255.0;
    const dg = @as(f32, @floatFromInt(dst[1])) / 255.0;
    const db = @as(f32, @floatFromInt(dst[2])) / 255.0;
    const da = @as(f32, @floatFromInt(dst[3])) / 255.0;

    const out_a = sa + da * inv_sa;
    if (out_a <= 1e-6) {
        dst.* = .{ 0, 0, 0, 0 };
        return;
    }
    const inv_da = 1.0 - da;
    const sr = std.math.clamp(src[0], 0.0, 1.0);
    const sg = std.math.clamp(src[1], 0.0, 1.0);
    const sb = std.math.clamp(src[2], 0.0, 1.0);
    const sa_da = sa * da;
    const src_only = sa * inv_da;
    const dst_only = da * inv_sa;
    const inv_out_a = 1.0 / out_a;

    dst[0] = floatToU8(((sr * dr) * sa_da + sr * src_only + dr * dst_only) * inv_out_a);
    dst[1] = floatToU8(((sg * dg) * sa_da + sg * src_only + dg * dst_only) * inv_out_a);
    dst[2] = floatToU8(((sb * db) * sa_da + sb * src_only + db * dst_only) * inv_out_a);
    dst[3] = floatToU8(out_a);
}

inline fn srgbToLinear(c: f32) f32 {
    const x = std.math.clamp(c, 0.0, 1.0);
    if (x <= 0.04045) return x / 12.92;
    return std.math.pow(f32, (x + 0.055) / 1.055, 2.4);
}

inline fn linearToSrgb(c: f32) f32 {
    const x = std.math.clamp(c, 0.0, 1.0);
    if (x <= 0.0031308) return x * 12.92;
    return 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
}

/// Gamma-correct (linear-light sRGB) alpha blending for crisp anti-aliased glyph edges.
fn blendGlyphPixelLinear(dst: *[4]u8, src: theme.Color, coverage: f32) void {
    const sa = std.math.clamp(src[3] * coverage, 0.0, 1.0);
    if (sa <= 0.0) return;
    const inv_sa = 1.0 - sa;

    const sr = srgbToLinear(src[0]);
    const sg = srgbToLinear(src[1]);
    const sb = srgbToLinear(src[2]);

    const dr = srgbToLinear(@as(f32, @floatFromInt(dst[0])) / 255.0);
    const dg = srgbToLinear(@as(f32, @floatFromInt(dst[1])) / 255.0);
    const db = srgbToLinear(@as(f32, @floatFromInt(dst[2])) / 255.0);
    const da = @as(f32, @floatFromInt(dst[3])) / 255.0;

    const out_a = sa + da * inv_sa;
    if (out_a <= 1e-6) {
        dst.* = .{ 0, 0, 0, 0 };
        return;
    }
    const dst_w = da * inv_sa;
    const inv_out_a = 1.0 / out_a;
    dst[0] = floatToU8(linearToSrgb((sr * sa + dr * dst_w) * inv_out_a));
    dst[1] = floatToU8(linearToSrgb((sg * sa + dg * dst_w) * inv_out_a));
    dst[2] = floatToU8(linearToSrgb((sb * sa + db * dst_w) * inv_out_a));
    dst[3] = floatToU8(out_a);
}

fn floatToU8(v: f32) u8 {
    const clamped = std.math.clamp(v, 0.0, 1.0);
    return @intFromFloat(@round(clamped * 255.0));
}

/// Computes the exact byte size needed to encode `fb` as an uncompressed PNG.
pub fn pngBufferSize(width: u32, height: u32) usize {
    const raw_scanlines: usize = @as(usize, height) * (@as(usize, width) * 4 + 1);
    const block_count: usize = (raw_scanlines + 65534) / 65535;
    const zlib_size: usize = 2 + raw_len_calc(width, height) + block_count * 5 + 4;
    return 8 + 25 + 12 + zlib_size + 12;
}

inline fn raw_len_calc(width: u32, height: u32) usize {
    return @as(usize, height) * (@as(usize, width) * 4 + 1);
}

/// Encodes `fb` into a valid, uncompressed RGBA8 PNG inside caller-provided `out`.
/// Zero heap allocations.
pub fn encodePng(fb: *const Framebuffer, out: []u8) error{BufferTooSmall}![]const u8 {
    const needed = pngBufferSize(fb.width, fb.height);
    if (out.len < needed) return error.BufferTooSmall;

    var pos: usize = 0;

    const sig = [8]u8{ 137, 80, 78, 71, 13, 10, 26, 10 };
    @memcpy(out[pos..][0..8], &sig);
    pos += 8;

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], fb.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], fb.height, .big);
    ihdr[8] = 8;
    ihdr[9] = 6;
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    pos = writeChunk(out, pos, "IHDR", &ihdr);

    const raw_len: usize = @as(usize, fb.height) * (@as(usize, fb.width) * 4 + 1);
    const block_count: usize = (raw_len + 65534) / 65535;
    const zlib_len: usize = 2 + raw_len + block_count * 5 + 4;

    std.mem.writeInt(u32, out[pos..][0..4], @intCast(zlib_len), .big);
    pos += 4;
    const idat_type_pos = pos;
    @memcpy(out[pos..][0..4], "IDAT");
    pos += 4;

    out[pos] = 0x78;
    out[pos + 1] = 0x01;
    pos += 2;

    var adler_a: u32 = 1;
    var adler_b: u32 = 0;

    const row_stride: usize = @as(usize, fb.width) * 4;
    var row: u32 = 0;
    var col_byte: usize = 0;
    var remaining: usize = raw_len;

    while (remaining > 0) {
        const block_len: u16 = @intCast(@min(remaining, @as(usize, 65535)));
        const is_final: u8 = if (remaining <= 65535) 1 else 0;
        out[pos] = is_final;
        pos += 1;
        std.mem.writeInt(u16, out[pos..][0..2], block_len, .little);
        pos += 2;
        std.mem.writeInt(u16, out[pos..][0..2], ~block_len, .little);
        pos += 2;

        var written: usize = 0;
        while (written < block_len) {
            const byte: u8 = if (col_byte == 0) 0 else fb.pixels[@as(usize, row) * row_stride + (col_byte - 1)];
            out[pos] = byte;
            pos += 1;
            adler_a = (adler_a + byte) % 65521;
            adler_b = (adler_b + adler_a) % 65521;

            col_byte += 1;
            if (col_byte > row_stride) {
                col_byte = 0;
                row += 1;
            }
            written += 1;
        }
        remaining -= block_len;
    }

    const adler32: u32 = (adler_b << 16) | adler_a;
    std.mem.writeInt(u32, out[pos..][0..4], adler32, .big);
    pos += 4;

    const idat_crc = std.hash.Crc32.hash(out[idat_type_pos..pos]);
    std.mem.writeInt(u32, out[pos..][0..4], idat_crc, .big);
    pos += 4;

    pos = writeChunk(out, pos, "IEND", &.{});

    assert(pos == needed);
    return out[0..pos];
}

/// Computes the exact byte size needed to encode `fb` as an uncompressed 24-bit sRGB PNG (no alpha channel),
/// including the `sRGB` color-space chunk. Rejects zero or out-of-range dimensions without overflowing.
pub fn pngRgb24BufferSize(width: u32, height: u32) error{InvalidFramebuffer}!usize {
    if (width == 0 or height == 0 or width > MAX_FB_DIM or height > MAX_FB_DIM) {
        return error.InvalidFramebuffer;
    }
    const row_rgb: u64 = @as(u64, width) * 3 + 1;
    const raw_scanlines_u64: u64 = @as(u64, height) * row_rgb;
    const block_count_u64: u64 = (raw_scanlines_u64 + 65534) / 65535;
    const zlib_size_u64: u64 = 2 + raw_scanlines_u64 + block_count_u64 * 5 + 4;
    if (zlib_size_u64 > 0x7FFF_FFFF) return error.InvalidFramebuffer;
    // sig(8) + IHDR(25) + sRGB(13) + IDAT header/crc(12) + zlib_size + IEND(12)
    const total_u64: u64 = 8 + 25 + 13 + 12 + zlib_size_u64 + 12;
    return std.math.cast(usize, total_u64) orelse error.InvalidFramebuffer;
}

/// Encodes `fb` into a valid, uncompressed 24-bit sRGB PNG (IHDR color type 2 + `sRGB` chunk, zero alpha channel)
/// inside caller-provided `out` for App Store / Google Play store assets. Zero heap allocations.
pub fn encodePngRgb24(fb: *const Framebuffer, out: []u8) error{ BufferTooSmall, InvalidFramebuffer }![]const u8 {
    const needed = try pngRgb24BufferSize(fb.width, fb.height);
    const px_bytes = @as(u64, fb.width) * @as(u64, fb.height) * 4;
    if (@as(u64, fb.pixels.len) < px_bytes) return error.InvalidFramebuffer;
    if (out.len < needed) return error.BufferTooSmall;

    var pos: usize = 0;

    const sig = [8]u8{ 137, 80, 78, 71, 13, 10, 26, 10 };
    @memcpy(out[pos..][0..8], &sig);
    pos += 8;

    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], fb.width, .big);
    std.mem.writeInt(u32, ihdr[4..8], fb.height, .big);
    ihdr[8] = 8; // bit depth 8
    ihdr[9] = 2; // color type 2: Truecolour RGB (24-bit, no alpha)
    ihdr[10] = 0;
    ihdr[11] = 0;
    ihdr[12] = 0;
    pos = writeChunk(out, pos, "IHDR", &ihdr);
    pos = writeChunk(out, pos, "sRGB", &.{0}); // perceptual rendering intent

    const row_rgb_stride: usize = @as(usize, fb.width) * 3;
    const row_rgba_stride: usize = @as(usize, fb.width) * 4;
    const raw_len: usize = @as(usize, fb.height) * (row_rgb_stride + 1);
    const block_count: usize = (raw_len + 65534) / 65535;
    const zlib_len: usize = 2 + raw_len + block_count * 5 + 4;

    std.mem.writeInt(u32, out[pos..][0..4], @intCast(zlib_len), .big);
    pos += 4;
    const idat_type_pos = pos;
    @memcpy(out[pos..][0..4], "IDAT");
    pos += 4;

    out[pos] = 0x78;
    out[pos + 1] = 0x01;
    pos += 2;

    var adler_a: u32 = 1;
    var adler_b: u32 = 0;

    var row: u32 = 0;
    var col_byte: usize = 0;
    var remaining: usize = raw_len;

    while (remaining > 0) {
        const block_len: u16 = @intCast(@min(remaining, @as(usize, 65535)));
        const is_final: u8 = if (remaining <= 65535) 1 else 0;
        out[pos] = is_final;
        pos += 1;
        std.mem.writeInt(u16, out[pos..][0..2], block_len, .little);
        pos += 2;
        std.mem.writeInt(u16, out[pos..][0..2], ~block_len, .little);
        pos += 2;

        var written: usize = 0;
        while (written < block_len) {
            const byte: u8 = if (col_byte == 0) 0 else blk: {
                const rgb_idx = col_byte - 1;
                const px_x = rgb_idx / 3;
                const ch = rgb_idx % 3;
                break :blk fb.pixels[@as(usize, row) * row_rgba_stride + px_x * 4 + ch];
            };
            out[pos] = byte;
            pos += 1;
            adler_a = (adler_a + byte) % 65521;
            adler_b = (adler_b + adler_a) % 65521;

            col_byte += 1;
            if (col_byte > row_rgb_stride) {
                col_byte = 0;
                row += 1;
            }
            written += 1;
        }
        remaining -= block_len;
    }

    const adler32: u32 = (adler_b << 16) | adler_a;
    std.mem.writeInt(u32, out[pos..][0..4], adler32, .big);
    pos += 4;

    const idat_crc = std.hash.Crc32.hash(out[idat_type_pos..pos]);
    std.mem.writeInt(u32, out[pos..][0..4], idat_crc, .big);
    pos += 4;

    pos = writeChunk(out, pos, "IEND", &.{});

    assert(pos == needed);
    return out[0..pos];
}

fn writeChunk(out: []u8, start_pos: usize, chunk_type: *const [4]u8, data: []const u8) usize {
    var pos = start_pos;
    std.mem.writeInt(u32, out[pos..][0..4], @intCast(data.len), .big);
    pos += 4;
    const type_pos = pos;
    @memcpy(out[pos..][0..4], chunk_type);
    pos += 4;
    if (data.len > 0) {
        @memcpy(out[pos..][0..data.len], data);
        pos += data.len;
    }
    const crc = std.hash.Crc32.hash(out[type_pos..pos]);
    std.mem.writeInt(u32, out[pos..][0..4], crc, .big);
    pos += 4;
    return pos;
}

test "clear fills unaligned RGBA rows without disturbing caller padding" {
    var storage: [26]u8 align(4) = @splat(0x55);
    var fb = Framebuffer.init(3, 2, storage[1..]);
    fb.clear(.{ 1, 0.5, 0.25, 0 });
    try std.testing.expectEqual(@as(u8, 0x55), storage[0]);
    for (0..6) |i| try std.testing.expectEqualSlices(u8, &.{ 255, 128, 64, 0 }, fb.pixels[4 * i ..][0..4]);
    try std.testing.expectEqual(@as(u8, 0x55), storage[25]);
}

test "cpu sdf rasterizer renders rounded rect, glow, backdrop blur, arc, glyph, and textured image quad" {
    const gpa = std.testing.allocator;
    var pixels: [64 * 64 * 4]u8 = undefined;
    var scratch: [64 * 64 * 4]u8 = undefined;
    var fb = Framebuffer.init(64, 64, &pixels);

    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const ia = try gpa.create(image_atlas_mod.ImageAtlas);
    defer gpa.destroy(ia);
    ia.reset();
    var img_tex: [4 * 4 * 4]u8 = undefined;
    var ti: usize = 0;
    while (ti < img_tex.len) : (ti += 4) {
        img_tex[ti + 0] = 240;
        img_tex[ti + 1] = 80;
        img_tex[ti + 2] = 160;
        img_tex[ti + 3] = 255;
    }
    const img_entry = try ia.uploadRgba(4, 4, &img_tex);

    var insts: [16]instance.Instance = @splat(.{});
    var n: u32 = 0;
    insts[n] = .{
        .rect = .{ 0, 0, 64, 64 },
        .fill_rgba = .{ 0.2, 0.5, 1.0, 0.8 },
        .kind = @backingInt(instance.Kind.glow),
    };
    n += 1;
    insts[n] = .{
        .rect = .{ 8, 8, 48, 48 },
        .radii = .{ 10, 10, 10, 10 },
        .fill_rgba = .{ 0.1, 0.12, 0.16, 0.5 },
        .border_rgba = .{ 1.0, 1.0, 1.0, 0.35 },
        .border_width = 1.5,
        .shadow_blur = 6.0,
        .kind = @backingInt(instance.Kind.backdrop_blur),
        .flags = instance.Instance.FLAG_SPECULAR_RIM,
    };
    n += 1;
    insts[n] = .{
        .rect = .{ 32, 32, 14, 3.0 },
        .radii = .{ 0.0, 4.2, 4.0, 0.0 },
        .fill_rgba = .{ 0.2, 0.9, 0.6, 1.0 },
        .shadow_rgba = .{ 0.2, 0.9, 0.6, 0.4 },
        .kind = @backingInt(instance.Kind.arc),
    };
    n += 1;
    insts[n] = image_atlas_mod.computeFittedImageQuad(.{ 42, 42, 16, 16 }, img_entry, .cover).toInstance(
        4.0,
        .{ 1.0, 1.0, 1.0, 1.0 },
        .{ 1.0, 1.0, 1.0, 0.5 },
        1.0,
        null,
        99,
        n,
    );
    n += 1;
    try ga.emitText(&insts, &n, "HI", 22, 24, 14, theme.DARK.text_primary, null);

    rasterizeWithAtlases(&fb, insts[0..n], theme.DARK.bg, ga, ia, &scratch);
    const h1 = fb.hash64();
    rasterizeWithAtlases(&fb, insts[0..n], theme.DARK.bg, ga, ia, &scratch);
    try std.testing.expectEqual(h1, fb.hash64());

    var png_buf: [32768]u8 = undefined;
    const png = try encodePng(&fb, &png_buf);
    try std.testing.expectEqualSlices(u8, &.{ 137, 80, 78, 71, 13, 10, 26, 10 }, png[0..8]);
}

test "tiled partial-damage rasterizer achieves 0-pixel-diff parity with full-frame oracle" {
    const gpa = std.testing.allocator;
    const W: u32 = 320;
    const H: u32 = 192;
    const pix_full = try gpa.alloc(u8, W * H * 4);
    defer gpa.free(pix_full);
    const pix_tiled = try gpa.alloc(u8, W * H * 4);
    defer gpa.free(pix_tiled);

    var fb_full = Framebuffer.init(W, H, pix_full);
    var fb_tiled = Framebuffer.init(W, H, pix_tiled);

    var prev_insts: [24]instance.Instance = @splat(.{});
    var curr_insts: [24]instance.Instance = @splat(.{});
    var i: usize = 0;
    while (i < 24) : (i += 1) {
        const fx: f32 = @floatFromInt((i * 41) % 260);
        const fy: f32 = @floatFromInt((i * 29) % 140);
        const base: instance.Instance = .{
            .node_id = @intCast(i + 1),
            .rect = .{ fx, fy, 36, 24 },
            .radii = .{ 6, 6, 6, 6 },
            .fill_rgba = .{ 0.15, 0.55, 0.90, 0.90 },
            .border_rgba = .{ 0.8, 0.9, 1.0, 0.7 },
            .border_width = 1.0,
        };
        prev_insts[i] = base;
        curr_insts[i] = base;
    }

    // Frame 0: initial full render into fb_tiled
    var sg = spatial_grid.SpatialGrid.init(W, H);
    var dt: damage_mod.DamageTracker = .{};
    dt.markFull(@floatFromInt(W), @floatFromInt(H));
    const full_tiles = rasterizeTiledDamageWithAtlas(&fb_tiled, &prev_insts, theme.DARK.bg, null, null, &sg, &dt);
    try std.testing.expectEqual(sg.cols * sg.rows, full_tiles);

    // Frame 1: move a single widget (index 7) by +14px X, +8px Y
    curr_insts[7].rect[0] += 14.0;
    curr_insts[7].rect[1] += 8.0;
    dt.diffInstances(&prev_insts, &curr_insts, @floatFromInt(W), @floatFromInt(H));
    const dirty_tiles = rasterizeTiledDamageWithAtlas(&fb_tiled, &curr_insts, theme.DARK.bg, null, null, &sg, &dt);
    try std.testing.expect(dirty_tiles > 0 and dirty_tiles < full_tiles);

    // Compare against full-frame reference oracle on curr_insts: must be bit-for-bit identical!
    rasterizeWithAtlas(&fb_full, &curr_insts, theme.DARK.bg, null, null);
    try std.testing.expectEqual(fb_full.hash64(), fb_tiled.hash64());
    try std.testing.expectEqualSlices(u8, fb_full.pixels, fb_tiled.pixels);
}

test "framebuffer converts RGBA8 to premultiplied BGRA8 in-place and out-of-place" {
    var pix = [8]u8{
        200, 100, 50, 128, // 50% alpha
        255, 128, 64, 255, // 100% alpha
    };
    var fb = Framebuffer.init(2, 1, &pix);
    var out: [8]u8 = undefined;
    fb.toBgraPremul(&out);
    try std.testing.expectEqual(@as(u8, 25), out[0]); // B premul
    try std.testing.expectEqual(@as(u8, 50), out[1]); // G premul
    try std.testing.expectEqual(@as(u8, 100), out[2]); // R premul
    try std.testing.expectEqual(@as(u8, 128), out[3]); // A
    try std.testing.expectEqual(@as(u8, 64), out[4]); // B
    try std.testing.expectEqual(@as(u8, 128), out[5]); // G
    try std.testing.expectEqual(@as(u8, 255), out[6]); // R
    try std.testing.expectEqual(@as(u8, 255), out[7]); // A

    fb.toBgraPremulInPlace();
    try std.testing.expectEqualSlices(u8, &out, fb.pixels);
}

test "HiDPI scaled framebuffer maps 2x atlas glyphs 1:1 with sRGB Porter-Duff blending" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();
    try ga.setScaleFactor(2.0);

    // Upload a 4x4 physical glyph with 50% coverage (128/255) to verify both 1:1 HiDPI mapping and sRGB Porter-Duff blend.
    const half_cov: [16]u8 = @splat(128);
    _ = try ga.uploadGlyphR8('X', 12, .regular, 4, 4, 2.0, &half_cov, 4);

    var insts: [4]instance.Instance = undefined;
    var count: u32 = 0;
    try ga.emitText(&insts, &count, "X", 4.0, 5.0, 12, .{ 1.0, 1.0, 1.0, 1.0 }, null);
    try std.testing.expectEqual(@as(u32, 1), count);
    // Logical rect is (4, 5, 2, 2); on a 2x HiDPI framebuffer this lands on physical [8..12, 10..14].
    var pixels: [32 * 32 * 4]u8 = undefined;
    var fb = Framebuffer.initScaled(32, 32, 2.0, &pixels);
    rasterizeWithAtlas(&fb, insts[0..count], .{ 0.0, 0.0, 0.0, 1.0 }, ga, null);

    // Center pixel at physical (9, 11) must reflect sRGB 50% white on black (128).
    const off: usize = (11 * 32 + 9) * 4;
    try std.testing.expectEqual(@as(u8, 128), fb.pixels[off + 0]);
    try std.testing.expectEqual(fb.pixels[off + 0], fb.pixels[off + 1]);
    try std.testing.expectEqual(fb.pixels[off + 0], fb.pixels[off + 2]);
    // Outside physical rect at (7, 11) remains black.
    const out_off: usize = (11 * 32 + 7) * 4;
    try std.testing.expectEqual(@as(u8, 0), fb.pixels[out_off + 0]);
}

test "image quads preserve 1:1 texels and filter straight RGBA through the atlas gutters" {
    const ia = try std.testing.allocator.create(image_atlas_mod.ImageAtlas);
    defer std.testing.allocator.destroy(ia);
    ia.reset();
    const texels = [_]u8{
        0,  16,  32, 48,  160, 32,  48,  112,
        32, 176, 64, 176, 192, 192, 240, 240,
    };
    const entry = try ia.uploadRgba(2, 2, &texels);
    _ = try ia.uploadRgba(1, 2, &.{ 255, 0, 255, 255, 255, 0, 255, 255 });
    var inst = image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 2, 2 }, entry, .stretch).toInstance(
        0,
        @splat(1),
        @splat(0),
        0,
        null,
        0,
        0,
    );
    var pixels: [4 * 4 * 4]u8 = undefined;
    var fb = Framebuffer.init(2, 2, &pixels);
    rasterizeWithAtlases(&fb, &.{inst}, @splat(0), null, ia, null);
    try std.testing.expectEqualSlices(u8, &texels, fb.pixels);

    fb = Framebuffer.initScaled(4, 4, 2, &pixels);
    rasterizeWithAtlases(&fb, &.{inst}, @splat(0), null, ia, null);
    try std.testing.expectEqualSlices(u8, &.{ 0, 16, 32, 48 }, pixels[0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 160, 32, 48, 112 }, pixels[12..16]);
    try std.testing.expectEqualSlices(u8, &.{ 192, 192, 240, 240 }, pixels[60..64]);
    // Pixel (1, 2) is 1/4 across and 3/4 down the four texel centers.
    try std.testing.expectEqualSlices(u8, &.{ 64, 140, 90, 160 }, pixels[36..40]);

    inst.radii = .{ -std.math.floatMax(f32), 0, std.math.floatMax(f32), 1 };
    rasterizeWithAtlases(&fb, &.{inst}, @splat(0), null, ia, null);
    try std.testing.expectEqualSlices(u8, &@as([pixels.len]u8, @splat(0)), &pixels);
}

test "8x8 gradient sprite magnified to 20x20 interpolates between texel centers" {
    const ia = try std.testing.allocator.create(image_atlas_mod.ImageAtlas);
    defer std.testing.allocator.destroy(ia);
    ia.reset();
    var sprite: [8 * 8 * 4]u8 = undefined;
    for (0..8) |y| {
        for (0..8) |x| {
            sprite[(y * 8 + x) * 4 ..][0..4].* = .{ @intCast(40 + x * 28), @intCast(80 + y * 22), 235, 255 };
        }
    }
    const entry = try ia.uploadRgba(8, 8, &sprite);
    const inst = image_atlas_mod.computeFittedImageQuad(.{ 132, 54, 20, 20 }, entry, .stretch).toInstance(
        4,
        @splat(1),
        .{ 1, 1, 1, 0.7 },
        1.5,
        null,
        0,
        0,
    );
    var pixels: [160 * 96 * 4]u8 = undefined;
    var fb = Framebuffer.init(160, 96, &pixels);
    rasterizeWithAtlases(&fb, &.{inst}, @splat(0), null, ia, null);
    try std.testing.expectEqualSlices(u8, &.{ 166, 135, 235, 255 }, pixels[(61 * 160 + 144) * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 110, 170, 235, 255 }, pixels[(65 * 160 + 139) * 4 ..][0..4]);
    try std.testing.expectEqualSlices(u8, &.{ 211, 117, 235, 255 }, pixels[(59 * 160 + 148) * 4 ..][0..4]);
}

test "magnified sprite cells sample only their own texel centers while plain images keep gutter filtering" {
    const ia = try std.testing.allocator.create(image_atlas_mod.ImageAtlas);
    defer std.testing.allocator.destroy(ia);
    ia.reset();
    const red = [4]u8{ 255, 0, 0, 255 };
    const green = [4]u8{ 0, 255, 0, 255 };
    const blue = [4]u8{ 0, 0, 255, 255 };
    const Probe = struct {
        fn at(px: []const u8, x: usize, y: usize) [4]u8 {
            return px[(y * 20 + x) * 4 ..][0..4].*;
        }
        fn all(px: []const u8, want: [4]u8) !void {
            var i: usize = 0;
            while (i < px.len) : (i += 4) try std.testing.expectEqual(want, px[i..][0..4].*);
        }
        fn near(want: [4]u8, got: [4]u8) !void {
            for (want, got) |w, g| try std.testing.expect(@abs(@as(i16, w) - g) <= 1);
        }
    };
    var pixels: [20 * 20 * 4]u8 = undefined;
    var fb = Framebuffer.init(20, 20, &pixels);

    // At a large atlas coordinate a sub-ULP crop used to round to zero.
    var strip: [320 * 4]u8 = undefined;
    for (0..320) |i| strip[i * 4 ..][0..4].* = if (i == 300) blue else red;
    var tiny = (try ia.uploadRgba(320, 1, &strip)).*;
    tiny.x += 300;
    tiny.w = 1;
    tiny.sprite = true;
    tiny.source_aspect = 4096;
    const narrow = image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 1, 32 }, &tiny, .cover).toInstance(0, @splat(1), @splat(0), 0, null, 0, 0);
    rasterizeWithAtlases(&fb, &.{narrow}, @splat(0), null, ia, null);
    try std.testing.expectEqual(blue, Probe.at(&pixels, 0, 16));
    ia.reset();

    // 4x2 sheet, red left and blue right. Cells share the unpadded seam.
    var sheet_px: [4 * 2 * 4]u8 = undefined;
    for (0..8) |i| sheet_px[i * 4 ..][0..4].* = if (i % 4 < 2) red else blue;
    const sheet = try ia.uploadRgba(4, 2, &sheet_px);
    var right = sheet.*;
    right.x += 2;
    right.w = 2;
    right.sprite = true;
    const cell = image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 20, 20 }, &right, .stretch).toInstance(0, @splat(1), @splat(0), 0, null, 0, 0);
    rasterizeWithAtlases(&fb, &.{cell}, @splat(0), null, ia, null);
    // Previously the first column was 45% red, 55% blue.
    try Probe.all(&pixels, blue);

    // The same sheet drawn as an ordinary image keeps normal bilinear filtering.
    const plain = image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 20, 20 }, sheet, .stretch).toInstance(0, @splat(1), @splat(0), 0, null, 0, 0);
    try std.testing.expectEqual([4]f32{ 0, 0, 0, 0 }, plain.shadow_rgba);
    try std.testing.expectEqual(@as(u32, 0), plain.flags & instance.Instance.FLAG_IMAGE_TAPS);
    rasterizeWithAtlases(&fb, &.{plain}, @splat(0), null, ia, null);
    try std.testing.expectEqual(red, Probe.at(&pixels, 0, 10));
    try std.testing.expectEqual(blue, Probe.at(&pixels, 19, 10));
    // Pixel 9 sits 40% of the way from the last red center to the first blue one.
    try Probe.near(.{ 153, 0, 102, 255 }, Probe.at(&pixels, 9, 10));
    const plain_px: [pixels.len]u8 = pixels;

    // Raw image callers may leave legacy data in shadow_rgba. Without
    // FLAG_IMAGE_TAPS it is ignored, so a span that would pin t to [0.4, 0.6] is a no-op.
    var legacy = plain;
    legacy.shadow_rgba = @splat(0.4);
    rasterizeWithAtlases(&fb, &.{legacy}, @splat(0), null, ia, null);
    try std.testing.expectEqualSlices(u8, &plain_px, &pixels);

    // A single-pixel plain image is the flat control for a one-texel sprite cell.
    const dot = try ia.uploadRgba(1, 1, &blue);
    const dot_inst = image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 20, 20 }, dot, .stretch).toInstance(0, @splat(1), @splat(0), 0, null, 0, 0);
    rasterizeWithAtlases(&fb, &.{dot_inst}, @splat(0), null, ia, null);
    try Probe.all(&pixels, blue);

    // One-texel cells of a red|blue 2x1 sheet collapse onto their single center.
    const pair = try ia.uploadRgba(2, 1, &(red ++ blue));
    var one = pair.*;
    one.x += 1;
    one.w = 1;
    one.sprite = true;
    const one_inst = image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 20, 20 }, &one, .stretch).toInstance(0, @splat(1), @splat(0), 0, null, 0, 0);
    rasterizeWithAtlases(&fb, &.{one_inst}, @splat(0), null, ia, null);
    try Probe.all(&pixels, blue);

    // Red|red|green|blue: the right cell still interpolates between its own centers.
    const ramp = try ia.uploadRgba(4, 1, &(red ++ red ++ green ++ blue));
    var ramp_cell = ramp.*;
    ramp_cell.x += 2;
    ramp_cell.w = 2;
    ramp_cell.sprite = true;
    const ramp_inst = image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 20, 20 }, &ramp_cell, .stretch).toInstance(0, @splat(1), @splat(0), 0, null, 0, 0);
    rasterizeWithAtlases(&fb, &.{ramp_inst}, @splat(0), null, ia, null);
    const full: [pixels.len]u8 = pixels;
    try std.testing.expectEqual(green, Probe.at(&full, 0, 0));
    try std.testing.expectEqual(green, Probe.at(&full, 4, 0));
    try Probe.near(.{ 0, 140, 115, 255 }, Probe.at(&full, 9, 0));
    try std.testing.expectEqual(blue, Probe.at(&full, 19, 0));

    // Partial clipping, through either the instance clip or a damage tile, leaves
    // the visible samples identical because the bounds live in quad space.
    var clipped = image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 20, 20 }, &ramp_cell, .stretch).toInstance(0, @splat(1), @splat(0), 0, .{ 0, 0, 7, 20 }, 0, 0);
    try std.testing.expectEqual(ramp_inst.shadow_rgba, clipped.shadow_rgba);
    try std.testing.expectEqual(instance.Instance.FLAG_CLIP_ENABLED | instance.Instance.FLAG_IMAGE_TAPS, clipped.flags);
    rasterizeWithAtlases(&fb, &.{clipped}, @splat(0), null, ia, null);
    for (0..20) |y| {
        for (0..20) |x| {
            const want = if (x < 7) Probe.at(&full, x, y) else [4]u8{ 0, 0, 0, 0 };
            try std.testing.expectEqual(want, Probe.at(&pixels, x, y));
        }
    }
    @memset(&pixels, 0);
    clipped.flags &= ~instance.Instance.FLAG_CLIP_ENABLED;
    drawClipped(&fb, clipped, .{ .x = 5, .y = 0, .w = 10, .h = 20 }, null, ia);
    for (0..20) |y| {
        for (0..20) |x| {
            const want = if (x >= 5 and x < 15) Probe.at(&full, x, y) else [4]u8{ 0, 0, 0, 0 };
            try std.testing.expectEqual(want, Probe.at(&pixels, x, y));
        }
    }

    // Cover crops the cell's 2:1 texels to [x + 0.5, x + 1.5] without squeezing,
    // fills every pixel, and never reaches the red cell to its left.
    const covered = image_atlas_mod.computeFittedImageQuad(.{ 0, 0, 20, 20 }, &ramp_cell, .cover);
    const rx: f32 = @floatFromInt(ramp_cell.x);
    const ry: f32 = @floatFromInt(ramp_cell.y);
    try std.testing.expectEqual([4]f32{ rx + 0.5, ry, rx + 1.5, ry + 1 }, covered.uv);
    rasterizeWithAtlases(&fb, &.{covered.toInstance(0, @splat(1), @splat(0), 0, null, 0, 0)}, @splat(0), null, ia, null);
    try Probe.near(.{ 0, 249, 6, 255 }, Probe.at(&pixels, 0, 10));
    try Probe.near(.{ 0, 6, 249, 255 }, Probe.at(&pixels, 19, 10));
    for (0..20) |y| {
        for (0..20) |x| {
            const got = Probe.at(&pixels, x, y);
            try std.testing.expectEqual(@as(u8, 0), got[0]);
            try std.testing.expectEqual(@as(u8, 255), got[3]);
        }
    }
}

test "tiled damage rasterizer matches full-frame pixel parity for Kind.image with ImageAtlas" {
    const gpa = std.testing.allocator;
    const ia = try gpa.create(image_atlas_mod.ImageAtlas);
    defer gpa.destroy(ia);
    ia.reset();

    var red_tex: [4 * 4 * 4]u8 = undefined;
    var pi: usize = 0;
    while (pi < red_tex.len) : (pi += 4) {
        red_tex[pi + 0] = 255;
        red_tex[pi + 1] = 20;
        red_tex[pi + 2] = 40;
        red_tex[pi + 3] = 255;
    }
    const entry = try ia.uploadRgba(4, 4, &red_tex);
    const insts = [_]instance.Instance{.{
        .rect = .{ 8, 8, 16, 16 },
        .radii = .{ @floatFromInt(entry.x), @floatFromInt(entry.y), @floatFromInt(entry.x + entry.w), @floatFromInt(entry.y + entry.h) },
        .fill_rgba = .{ 1, 1, 1, 1 },
        .kind = @backingInt(instance.Kind.image),
    }};

    var px_full: [64 * 64 * 4]u8 = @splat(0);
    var px_tiled: [64 * 64 * 4]u8 = @splat(0);
    var fb_full = Framebuffer.init(64, 64, &px_full);
    var fb_tiled = Framebuffer.init(64, 64, &px_tiled);

    rasterizeWithAtlases(&fb_full, &insts, theme.DARK.bg, null, ia, null);

    const grid = try gpa.create(spatial_grid.SpatialGrid);
    defer gpa.destroy(grid);
    grid.* = spatial_grid.SpatialGrid.init(64, 64);
    var dmg: damage_mod.DamageTracker = .{};
    dmg.markFull(64, 64);
    _ = rasterizeTiledDamageWithAtlases(&fb_tiled, &insts, theme.DARK.bg, null, ia, null, grid, &dmg);

    try std.testing.expectEqualSlices(u8, &px_full, &px_tiled);

    // Mutate ImageAtlas (new generation) with identical Instance[] bytes: tiled rasterizer must detect generation bump.
    ia.reset();
    var blue_tex: [4 * 4 * 4]u8 = undefined;
    var bi: usize = 0;
    while (bi < blue_tex.len) : (bi += 4) {
        blue_tex[bi + 0] = 20;
        blue_tex[bi + 1] = 80;
        blue_tex[bi + 2] = 255;
        blue_tex[bi + 3] = 255;
    }
    _ = try ia.uploadRgba(4, 4, &blue_tex);
    dmg.diffInstances(&insts, &insts, 64, 64);
    try std.testing.expectEqual(@as(u32, 0), dmg.count);
    const redrawn = rasterizeTiledDamageWithAtlases(&fb_tiled, &insts, theme.DARK.bg, null, ia, null, grid, &dmg);
    try std.testing.expect(redrawn > 0);
    rasterizeWithAtlases(&fb_full, &insts, theme.DARK.bg, null, ia, null);
    try std.testing.expectEqualSlices(u8, &px_full, &px_tiled);
}

test "tiled uploads keep a host copy equal to a full render when the grid repaints on its own" {
    const gpa = std.testing.allocator;
    const max_bytes = 1000 * 600 * 4;
    const host = try gpa.alloc(u8, max_bytes);
    defer gpa.free(host);
    const reference = try gpa.alloc(u8, max_bytes);
    defer gpa.free(reference);
    const actual = try gpa.alloc(u8, max_bytes);
    defer gpa.free(actual);
    const a = try gpa.create(image_atlas_mod.ImageAtlas);
    defer gpa.destroy(a);
    const b = try gpa.create(image_atlas_mod.ImageAtlas);
    defer gpa.destroy(b);
    const grid = try gpa.create(spatial_grid.SpatialGrid);
    defer gpa.destroy(grid);
    grid.* = spatial_grid.SpatialGrid.init(64, 64);

    const Solid = struct {
        fn fill(atlas: *image_atlas_mod.ImageAtlas, rgba: [4]u8) ![4]f32 {
            atlas.reset();
            var tex: [4 * 4 * 4]u8 = undefined;
            for (0..16) |i| @memcpy(tex[i * 4 ..][0..4], &rgba);
            const e = try atlas.uploadRgba(4, 4, &tex);
            return .{ @floatFromInt(e.x), @floatFromInt(e.y), @floatFromInt(e.x + e.w), @floatFromInt(e.y + e.h) };
        }
    };
    const uv = try Solid.fill(a, .{ 255, 20, 40, 255 });
    const image = instance.Instance{ .rect = .{ 8, 8, 16, 16 }, .radii = uv, .fill_rgba = @splat(1), .kind = @backingInt(instance.Kind.image) };
    const dot = instance.Instance{ .rect = .{ 40, 40, 4, 4 }, .fill_rgba = .{ 1, 1, 0, 1 } };
    var moved = dot;
    moved.rect[0] = 48;
    var far = dot;
    far.rect[1] = 4;
    const base = [_]instance.Instance{ image, dot };
    const shifted = [_]instance.Instance{ image, moved };
    const split = [_]instance.Instance{ image, moved, far };

    const Host = struct {
        width: u32 = 64,
        height: u32 = 64,
        scale: f32 = 1,
        list: []const instance.Instance = &.{},
        damage: damage_mod.DamageTracker = .{},
        slots: [8]PixelRect = undefined,

        // Renders, copies only the reported rects into the host buffer and
        // checks the copy against a full render.
        fn frame(self: *@This(), bufs: [3][]u8, g: *spatial_grid.SpatialGrid, atlas: *const image_atlas_mod.ImageAtlas, next: []const instance.Instance, out_len: usize) !TiledUploads {
            const n = @as(usize, self.width) * self.height * 4;
            var fb = Framebuffer.initScaled(self.width, self.height, self.scale, bufs[1][0..n]);
            const up = try rasterizeTiledDamageAndUploads(&fb, next, theme.DARK.bg, null, atlas, null, g, &self.damage, self.slots[0..out_len]);
            const stride = @as(usize, self.width) * 4;
            for (up.rects) |r| {
                try std.testing.expect(r.x0 < r.x1 and r.y0 < r.y1 and r.x1 <= self.width and r.y1 <= self.height);
                for (r.y0..r.y1) |y| {
                    const row = y * stride;
                    @memcpy(bufs[0][row + r.x0 * 4 .. row + r.x1 * 4], fb.pixels[row + r.x0 * 4 .. row + r.x1 * 4]);
                }
            }
            var full = Framebuffer.initScaled(self.width, self.height, self.scale, bufs[2][0..n]);
            rasterizeWithAtlases(&full, next, theme.DARK.bg, null, atlas, null);
            try std.testing.expectEqualSlices(u8, full.pixels, fb.pixels);
            try std.testing.expectEqualSlices(u8, full.pixels, bufs[0][0..n]);
            self.list = next;
            return up;
        }
        // Damage is in logical units, the framebuffer and uploads in pixels.
        fn diff(self: *@This(), next: []const instance.Instance) void {
            const w = @as(f32, @floatFromInt(self.width)) / self.scale;
            const h = @as(f32, @floatFromInt(self.height)) / self.scale;
            self.damage.diffInstances(self.list, next, w, h);
        }
        fn isWhole(self: *const @This(), up: TiledUploads) bool {
            return up.rects.len == 1 and std.meta.eql(up.rects[0], PixelRect{ .x0 = 0, .y0 = 0, .x1 = self.width, .y1 = self.height });
        }
        fn area(up: TiledUploads) u64 {
            var sum: u64 = 0;
            for (up.rects) |r| sum += @as(u64, r.x1 - r.x0) * (r.y1 - r.y0);
            return sum;
        }
        // Pixels of the image's padded logical bounds, 6..26 on both axes.
        fn imageArea(self: *const @This()) u64 {
            const span: u64 = @intFromFloat(@ceil(26 * self.scale) - @floor(6 * self.scale));
            return span * span;
        }
    };
    const bufs = [3][]u8{ host, actual, reference };
    var h: Host = .{};
    @memset(host, 0);
    h.damage.markFull(64, 64);
    try std.testing.expect(h.isWhole(try h.frame(bufs, grid, a, &base, 8)));

    // Idle: nothing drawn, nothing to copy.
    h.diff(&base);
    const idle = try h.frame(bufs, grid, a, &base, 8);
    try std.testing.expectEqual(@as(u32, 0), idle.tiles);
    try std.testing.expectEqual(@as(usize, 0), idle.rects.len);

    // A small edit within one tile needs only the changed bounds.
    h.diff(&shifted);
    const sparse = try h.frame(bufs, grid, a, &shifted, 8);
    try std.testing.expect(sparse.rects.len > 0 and Host.area(sparse) <= 16 * 8);

    // Same draw list, new atlas stamp on the same atlas: the submitted diff is
    // empty, so converting it misses the repaint. The upload covers the image
    // and nothing else, and the host copy matches a full render byte for byte.
    _ = try Solid.fill(a, .{ 20, 80, 255, 255 });
    h.diff(&shifted);
    try std.testing.expectEqual(@as(usize, 0), (try damagePixelRects(&h.damage, 64, 64, 1, &h.slots)).len);
    const restamped = try h.frame(bufs, grid, a, &shifted, 8);
    try std.testing.expectEqual(@as(u32, 4), restamped.tiles);
    const restamped_area = Host.area(restamped); // The next call reuses the same output slots.
    try std.testing.expect(restamped.rects.len > 0 and restamped_area <= h.imageArea());

    // An unrelated simultaneous edit is uploaded with the atlas repaint.
    _ = try Solid.fill(a, .{ 0, 200, 0, 255 });
    h.diff(&base);
    const both = try h.frame(bufs, grid, a, &base, 8);
    try std.testing.expect(Host.area(both) > restamped_area and Host.area(both) * 4 < 64 * 64);

    // Another atlas that shares the generation stamp.
    _ = try Solid.fill(b, .{ 200, 0, 200, 255 });
    b.generation = a.generation;
    h.diff(&base);
    const swapped = try h.frame(bufs, grid, b, &base, 8);
    try std.testing.expect(swapped.rects.len > 0 and Host.area(swapped) <= h.imageArea());

    // Missing storage is rejected before anything changes, so the pending
    // atlas switch is still reported by the next call.
    h.diff(&base);
    @memcpy(reference[0 .. 64 * 64 * 4], actual[0 .. 64 * 64 * 4]);
    var probe = Framebuffer.init(64, 64, actual[0 .. 64 * 64 * 4]);
    try std.testing.expectError(error.BufferTooSmall, rasterizeTiledDamageAndUploads(&probe, &base, theme.DARK.bg, null, a, null, grid, &h.damage, h.slots[0..0]));
    try std.testing.expectEqualSlices(u8, reference[0 .. 64 * 64 * 4], actual[0 .. 64 * 64 * 4]);
    const pending = try h.frame(bufs, grid, a, &base, 8);
    try std.testing.expect(pending.rects.len > 0 and Host.area(pending) <= h.imageArea());

    // Short storage merges into its last slot and still covers the change.
    h.diff(&split);
    const merged = try h.frame(bufs, grid, a, &split, 1);
    try std.testing.expectEqual(@as(usize, 1), merged.rects.len);

    // One slot also holds an atlas repaint together with an edit.
    _ = try Solid.fill(a, .{ 90, 90, 9, 255 });
    h.diff(&shifted);
    const one = try h.frame(bufs, grid, a, &shifted, 1);
    try std.testing.expect(one.rects.len == 1 and !h.isWhole(one));

    // A resize with an empty diff uploads the new frame.
    h.width = 40;
    h.height = 50;
    h.diff(&split);
    h.damage.reset();
    try std.testing.expect(h.isWhole(try h.frame(bufs, grid, a, &split, 8)));

    // A full software redraw caused by a fractional or 2x scale or a size past
    // the grid cap still uploads only the declared damage and atlas users.
    // 96 px at 1.5x and 128 px at 2x share a 64 unit viewport, so only the
    // pixel size tells the second one apart.
    for ([_][3]f32{ .{ 64, 64, 0.5 }, .{ 96, 96, 1.5 }, .{ 128, 128, 2 }, .{ 1000, 600, 1 } }) |size| {
        h.width = @intFromFloat(size[0]);
        h.height = @intFromFloat(size[1]);
        h.scale = size[2];
        h.diff(&base);
        try std.testing.expect(h.isWhole(try h.frame(bufs, grid, a, &base, 8)));
        h.diff(&shifted);
        const partial = try h.frame(bufs, grid, a, &shifted, 8);
        try std.testing.expect(partial.rects.len > 0 and Host.area(partial) * 8 < @as(u64, h.width) * h.height);
        h.diff(&shifted);
        try std.testing.expectEqual(@as(usize, 0), (try h.frame(bufs, grid, a, &shifted, 8)).rects.len);
        const channel: u8 = if (h.scale < 1 or h.scale == 2) 255 else 0;
        _ = try Solid.fill(a, .{ channel, 255, 255, 255 });
        h.diff(&shifted);
        const refill = try h.frame(bufs, grid, a, &shifted, 8);
        try std.testing.expect(refill.rects.len > 0 and Host.area(refill) <= h.imageArea());
    }

    // At half scale the last visible logical units are beyond the physical
    // viewport dimensions. Clipping in pixel units would lose this upload.
    var edge = image;
    edge.rect = .{ 108, 108, 16, 16 };
    const at_edge = [_]instance.Instance{edge};
    h.width = 64;
    h.height = 64;
    h.scale = 0.5;
    h.diff(&at_edge);
    _ = try h.frame(bufs, grid, a, &at_edge, 1);
    _ = try Solid.fill(a, .{ 240, 10, 20, 255 });
    h.diff(&at_edge);
    const edge_change = try h.frame(bufs, grid, a, &at_edge, 1);
    try std.testing.expectEqualSlices(PixelRect, &.{.{ .x0 = 53, .y0 = 53, .x1 = 63, .y1 = 63 }}, edge_change.rects);
}

test "opaque rect fast path leaves zero interior pixel holes on 10x10 square" {
    var pixels: [10 * 10 * 4]u8 = @splat(0);
    var fb = Framebuffer.init(10, 10, &pixels);
    const rect_inst = instance.Instance{
        .rect = .{ 0, 0, 10, 10 },
        .fill_rgba = .{ 1.0, 0.0, 0.0, 1.0 },
        .kind = @backingInt(instance.Kind.rect),
    };
    rasterize(&fb, &.{rect_inst}, .{ 0, 0, 0, 1 });
    var y: u32 = 0;
    while (y < 10) : (y += 1) {
        var x: u32 = 0;
        while (x < 10) : (x += 1) {
            const off: usize = (y * 10 + x) * 4;
            try std.testing.expectEqual(@as(u8, 255), pixels[off + 0]);
        }
    }
}

test "cpu rasterizer validates scaled instance geometry and renders normal high-DPI frames" {
    var pixels: [64 * 64 * 4]u8 = @splat(0);
    var fb = Framebuffer.initScaled(64, 64, 2.0, &pixels);

    // Normal 2x high-DPI instance: logical (5, 5, 10, 10) -> physical (10, 10, 20, 20).
    const valid_inst: instance.Instance = .{
        .rect = .{ 5.0, 5.0, 10.0, 10.0 },
        .fill_rgba = .{ 1.0, 0.0, 0.0, 1.0 },
        .kind = @backingInt(instance.Kind.rect),
    };
    // Invalid / post-scale overflowing instances that must be rejected without crashing or drawing.
    const bad_insts = [_]instance.Instance{
        .{
            .rect = .{ std.math.floatMax(f32) * 0.75, 0.0, 10.0, 10.0 },
            .fill_rgba = .{ 0.0, 1.0, 0.0, 1.0 },
            .kind = @backingInt(instance.Kind.rect),
        },
        .{
            .rect = .{ 0.0, 0.0, std.math.nan(f32), 10.0 },
            .fill_rgba = .{ 0.0, 1.0, 0.0, 1.0 },
            .kind = @backingInt(instance.Kind.rect),
        },
        .{
            .rect = .{ 0.0, 0.0, 20.0, 20.0 },
            .clip_rect = .{ 0.0, 0.0, std.math.floatMax(f32) * 0.75, 20.0 },
            .fill_rgba = .{ 0.0, 1.0, 0.0, 1.0 },
            .kind = @backingInt(instance.Kind.rect),
            .flags = instance.Instance.FLAG_CLIP_ENABLED,
        },
    };
    try std.testing.expect(tryScaleInstanceForFb(&valid_inst, 2.0) != null);
    for (&bad_insts) |*bi| {
        try std.testing.expectEqual(@as(?instance.Instance, null), tryScaleInstanceForFb(bi, 2.0));
    }

    const stream = [_]instance.Instance{ valid_inst, bad_insts[0], bad_insts[1], bad_insts[2] };
    rasterize(&fb, &stream, .{ 0.0, 0.0, 0.0, 1.0 });

    // Inside scaled rect (15, 15) must be red; outside (2, 2) must remain black clear color.
    const in_off: usize = (15 * 64 + 15) * 4;
    try std.testing.expectEqual(@as(u8, 255), pixels[in_off + 0]);
    try std.testing.expectEqual(@as(u8, 0), pixels[in_off + 1]);
    const out_off: usize = (2 * 64 + 2) * 4;
    try std.testing.expectEqual(@as(u8, 0), pixels[out_off + 0]);
    try std.testing.expectEqual(@as(u8, 0), pixels[out_off + 1]);
}

test "encodePngRgb24 emits valid 24-bit sRGB PNG with color type 2 and zero alpha" {
    var pixels: [4 * 2 * 4]u8 = @splat(0);
    // Pixel (0,0) = red, (1,0) = green, (2,0) = blue, (3,0) = white (with varying alpha that must be stripped).
    pixels[0..4].* = .{ 220, 40, 20, 128 };
    pixels[4..8].* = .{ 10, 200, 30, 64 };
    pixels[8..12].* = .{ 15, 25, 240, 255 };
    pixels[12..16].* = .{ 255, 255, 255, 0 };

    const fb = Framebuffer.init(4, 2, &pixels);
    var png_out: [512]u8 = undefined;
    const png = try encodePngRgb24(&fb, &png_out);

    try std.testing.expectEqualSlices(u8, &.{ 137, 80, 78, 71, 13, 10, 26, 10 }, png[0..8]);
    // IHDR chunk starts at byte 8 (len=13, type="IHDR", data at 16..29).
    try std.testing.expectEqualSlices(u8, "IHDR", png[12..16]);
    try std.testing.expectEqual(@as(u32, 4), std.mem.readInt(u32, png[16..20], .big));
    try std.testing.expectEqual(@as(u32, 2), std.mem.readInt(u32, png[20..24], .big));
    try std.testing.expectEqual(@as(u8, 8), png[24]); // bit depth 8
    try std.testing.expectEqual(@as(u8, 2), png[25]); // color type 2 (24-bit RGB, no alpha)
    // sRGB chunk starts at byte 33 (len=1, type="sRGB", data=0 perceptual, crc=4B -> ends at 46).
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, png[33..37], .big));
    try std.testing.expectEqualSlices(u8, "sRGB", png[37..41]);
    try std.testing.expectEqual(@as(u8, 0), png[41]);
    // Decode stored IDAT block (starts at byte 46: 4B len, 4B "IDAT", 2B zlib hdr, 5B deflate stored hdr)
    // and verify both scanlines byte-for-byte including filter byte and exact RGB channel order.
    try std.testing.expectEqualSlices(u8, "IDAT", png[50..54]);
    const block_len = std.mem.readInt(u16, png[57..59], .little);
    const raw_scanlines = png[61 .. 61 + block_len];
    const expected_scanlines = [_]u8{
        0, 220, 40, 20, 10, 200, 30, 15, 25, 240, 255, 255, 255, // row 0: filter=0 + 4 RGB pixels
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, // row 1: filter=0 + 4 zero pixels
    };
    try std.testing.expectEqualSlices(u8, &expected_scanlines, raw_scanlines);

    try std.testing.expectError(error.BufferTooSmall, encodePngRgb24(&fb, png_out[0 .. png.len - 1]));
    try std.testing.expectError(error.InvalidFramebuffer, pngRgb24BufferSize(0xFFFF_FFFF, 0xFFFF_FFFF));
    try std.testing.expectError(error.InvalidFramebuffer, pngRgb24BufferSize(0, 10));
    const empty_fb: Framebuffer = .{ .width = 0, .height = 2, .pixels = &pixels };
    try std.testing.expectError(error.InvalidFramebuffer, encodePngRgb24(&empty_fb, &png_out));
    const short_fb: Framebuffer = .{ .width = 4, .height = 2, .pixels = pixels[0..16] };
    try std.testing.expectError(error.InvalidFramebuffer, encodePngRgb24(&short_fb, &png_out));
}

test "desktop damage redraw and upload agree with a full transparent composite on odd edges" {
    const w = 1603;
    const h = 903;
    const a = std.testing.allocator;
    const pixels = try a.alloc(u8, w * h * 4);
    defer a.free(pixels);
    const expected = try a.alloc(u8, pixels.len);
    defer a.free(expected);
    const uploaded = try a.alloc(u8, pixels.len);
    defer a.free(uploaded);
    var fb = Framebuffer.init(w, h, pixels);
    var full = Framebuffer.init(w, h, expected);
    var history: [6]instance.Instance = undefined;
    var renderer = DamageRenderer{ .history = &history };
    const bg: theme.Color = .{ 0, 0, 0, 0 };
    var list = [_]instance.Instance{
        .{ .rect = .{ 1335.5, 772, 307, 140 }, .radii = @splat(21), .fill_rgba = .{ 0.22, 0.42, 0.82, 0.46 } },
        .{ .rect = .{ 1531.25, 876, 38, 34 }, .flags = instance.Instance.FLAG_CLIP_ENABLED, .clip_rect = .{ 1506, 880.5, 108, 23 }, .fill_rgba = .{ 0.6, 0.5, 0.3, 0.92 }, .shadow_blur = 4, .shadow_offset_x = 3, .shadow_rgba = .{ 0.2, 0.2, 0.2, 0.4 } },
        .{ .kind = @backingInt(instance.Kind.segment), .rect = .{ 1441, 899.5, 1402.5, 872 }, .border_width = 5, .fill_rgba = .{ 1, 0.7, 0.1, 0.7 } },
        .{ .kind = @backingInt(instance.Kind.arc), .rect = .{ 62, 33, 28, 5 }, .radii = .{ 0.5, 2, 3, 0 }, .fill_rgba = .{ 0.6, 0.8, 1, 0.3 } },
    };
    for (0..6) |frame| {
        if (frame == 1) list[1].rect[0] += 51.25;
        if (frame == 2) list[2].rect[0] += 115;
        if (frame == 3) list[3].radii[1] = 4.5;
        const active = list[0..if (frame == 4) @as(usize, 1) else list.len];
        const dirty = renderer.draw(&fb, active, bg, null, null, null);
        try std.testing.expect(dirty.len > 0);
        var written: usize = 0;
        for (dirty) |r| {
            try std.testing.expect(r.x0 < r.x1 and r.x1 <= w and r.y0 < r.y1 and r.y1 <= h);
            written += (r.x1 - r.x0) * (r.y1 - r.y0);
            for (r.y0..r.y1) |y| {
                const start = (y * w + r.x0) * 4;
                const end = (y * w + r.x1) * 4;
                @memcpy(uploaded[start..end], pixels[start..end]);
            }
        }
        if (frame != 0) try std.testing.expect(written < w * h / 16);
        rasterize(&full, active, bg);
        try std.testing.expectEqualSlices(u8, expected, pixels);
        try std.testing.expectEqualSlices(u8, expected, uploaded);
        try std.testing.expectEqual(0, renderer.draw(&fb, active, bg, null, null, null).len);
    }
}

test "damage renderer leaves overlapping history untouched and rebuilds before reuse" {
    var pixels: [64 * 32 * 4]u8 = undefined;
    var expected: [pixels.len]u8 = undefined;
    var fb = Framebuffer.init(64, 32, &pixels);
    var full = Framebuffer.init(64, 32, &expected);
    const all = PixelRect{ .x0 = 0, .y0 = 0, .x1 = 64, .y1 = 32 };
    const bg: theme.Color = @splat(0);
    var storage: [8]instance.Instance = undefined;
    for (&storage, 0..) |*inst, i| {
        inst.* = .{ .rect = .{ @floatFromInt(i * 8), 6, 5, 5 }, .fill_rgba = @splat(1) };
    }
    var renderer = DamageRenderer{ .history = storage[2..6] };
    const valid = storage[6..8];
    try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, valid, bg, null, null, null));
    // Cross each end of history, then alias its prefix exactly. The right
    // overlap only touches spare capacity beyond the two retained records.
    for ([_][]const instance.Instance{ storage[1..3], storage[5..7], storage[2..4] }) |active| {
        const before = storage;
        rasterize(&full, active, bg);
        try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, active, bg, null, null, null));
        try std.testing.expectEqualSlices(u8, &expected, &pixels);
        try std.testing.expectEqualSlices(instance.Instance, &before, &storage);
        try std.testing.expect(renderer.key == null and renderer.len == 0);

        try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, valid, bg, null, null, null));
        rasterize(&full, valid, bg);
        try std.testing.expectEqualSlices(u8, &expected, &pixels);
        try std.testing.expectEqual(0, renderer.draw(&fb, valid, bg, null, null, null).len);
    }
}

test "damage renderer resets on history replacement and capacity changes then resumes sparse draws" {
    var pixels: [64 * 32 * 4]u8 = undefined;
    var expected: [pixels.len]u8 = undefined;
    var fb = Framebuffer.init(64, 32, &pixels);
    var full = Framebuffer.init(64, 32, &expected);
    const all = PixelRect{ .x0 = 0, .y0 = 0, .x1 = 64, .y1 = 32 };
    const bg: theme.Color = @splat(0);
    var list = [_]instance.Instance{
        .{ .rect = .{ 5, 5, 4, 4 }, .fill_rgba = @splat(1) },
        .{ .rect = .{ 48, 5, 4, 4 }, .fill_rgba = @splat(1) },
    };
    var history: [2]instance.Instance = undefined;
    var renderer = DamageRenderer{ .history = &history };
    try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, &list, bg, null, null, null));

    // Same capacity, different allocation containing the new list already.
    list[0].rect[0] += 2;
    var replacement = list;
    renderer.history = &replacement;
    try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, &list, bg, null, null, null));
    rasterize(&full, &list, bg);
    try std.testing.expectEqualSlices(u8, &expected, &pixels);

    // Shrink below the previous retained length, then grow at the same address.
    const active = list[0..1];
    for ([_][]instance.Instance{ replacement[0..1], &replacement }) |storage| {
        renderer.history = storage;
        try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, active, bg, null, null, null));
        try std.testing.expectEqual(0, renderer.draw(&fb, active, bg, null, null, null).len);
        active[0].rect[0] += 1;
        const dirty = renderer.draw(&fb, active, bg, null, null, null);
        try std.testing.expect(dirty.len == 1 and dirty[0].x0 > 0 and dirty[0].x1 < fb.width);
        rasterize(&full, active, bg);
        try std.testing.expectEqualSlices(u8, &expected, &pixels);
    }

    renderer.setHistory(&replacement);
    try std.testing.expect(renderer.key == null and renderer.len == 0);
    try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, active, bg, null, null, null));
    renderer.setHistory(&history);
    try std.testing.expect(renderer.history.ptr == history[0..].ptr);
    try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, active, bg, null, null, null));
    try std.testing.expectEqual(0, renderer.draw(&fb, active, bg, null, null, null).len);
}

test "desktop damage restores glass shadow in a sparse upload and the next frame" {
    const w = 97;
    const h = 61;
    var pixels: [w * h * 4]u8 = undefined;
    var uploaded: [pixels.len]u8 = undefined;
    var expected: [pixels.len]u8 = undefined;
    var fb = Framebuffer.init(w, h, &pixels);
    var full = Framebuffer.init(w, h, &expected);
    const bg: theme.Color = @splat(0);
    var list = [_]instance.Instance{
        .{
            .kind = @backingInt(instance.Kind.backdrop_blur),
            .rect = .{ 50, 10, 33, 40 },
            .radii = @splat(6),
            .fill_rgba = .{ 0.4, 0.6, 1, 0.58 },
            .flags = instance.Instance.FLAG_SPECULAR_RIM,
            .border_width = 1.2,
            .shadow_blur = 12,
            .shadow_rgba = .{ 0, 0, 0, 0.5 },
        },
        .{ .rect = .{ 45, 25, 2, 2 }, .fill_rgba = @splat(1) },
    };

    // Remove a marker entirely inside the shadow. Also exercise a clip cutting
    // through the shadow and a clip excluding the entire card body.
    for ([_]?[4]f32{ null, .{ 46, 0, 50, 60 }, .{ 40, 0, 9, 60 } }) |clip| {
        if (clip) |rect| {
            list[0].flags |= instance.Instance.FLAG_CLIP_ENABLED;
            list[0].clip_rect = rect;
        }
        var history: [2]instance.Instance = undefined;
        var renderer = DamageRenderer{ .history = &history };
        for ([_]usize{ 2, 1, 1 }, 0..) |len, frame| {
            const active = list[0..len];
            const dirty = renderer.draw(&fb, active, bg, null, null, null);
            switch (frame) {
                0 => try std.testing.expectEqualSlices(PixelRect, &.{.{ .x0 = 0, .y0 = 0, .x1 = w, .y1 = h }}, dirty),
                1 => try std.testing.expectEqualSlices(PixelRect, &.{.{ .x0 = 43, .y0 = 23, .x1 = 49, .y1 = 29 }}, dirty),
                else => try std.testing.expectEqual(0, dirty.len),
            }
            for (dirty) |r| {
                for (r.y0..r.y1) |y| {
                    const start = (y * w + r.x0) * 4;
                    const end = (y * w + r.x1) * 4;
                    @memcpy(uploaded[start..end], pixels[start..end]);
                }
            }
            rasterize(&full, active, bg);
            if (frame != 0 and clip == null) {
                try std.testing.expectEqual(64, expected[(25 * w + 45) * 4 + 3]);
            }
            try std.testing.expectEqualSlices(u8, &expected, &pixels);
            try std.testing.expectEqualSlices(u8, &expected, &uploaded);
        }
    }
}

test "desktop damage observes atlas edits, external clears and full redraw transitions" {
    const a = std.testing.allocator;
    const images = try a.create(image_atlas_mod.ImageAtlas);
    defer a.destroy(images);
    images.reset();
    const tex = try images.uploadRgba(1, 1, &.{ 255, 51, 42, 255 });
    const quad = instance.Instance{
        .kind = @backingInt(instance.Kind.image),
        .rect = .{ 57, 24, 12, 18 },
        .radii = .{ @floatFromInt(tex.x), @floatFromInt(tex.y), @floatFromInt(tex.x + 1), @floatFromInt(tex.y + 1) },
        .fill_rgba = @splat(1),
    };
    var history: [1]instance.Instance = undefined;
    var renderer = DamageRenderer{ .history = &history };
    var pixels: [83 * 57 * 4]u8 = undefined;
    var scratch: [pixels.len]u8 = undefined;
    var reference: [pixels.len]u8 = undefined;
    var fb = Framebuffer.init(83, 57, &pixels);
    var full = Framebuffer.init(83, 57, &reference);
    const all = PixelRect{ .x0 = 0, .y0 = 0, .x1 = 83, .y1 = 57 };
    const bg: theme.Color = @splat(0);
    try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, &.{quad}, bg, null, images, null));
    const before = fb.hash64();
    images.reset();
    _ = try images.uploadRgba(1, 1, &.{ 35, 78, 255, 255 });
    const regions = renderer.draw(&fb, &.{quad}, bg, null, images, null);
    try std.testing.expect(regions.len == 1 and regions[0].x0 > 0 and before != fb.hash64());
    rasterizeWithAtlases(&full, &.{quad}, bg, null, images, null);
    try std.testing.expectEqualSlices(u8, &reference, &pixels);

    fb.clear(theme.DARK.bg);
    renderer.invalidate();
    try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, &.{quad}, bg, null, images, null));
    try std.testing.expectEqualSlices(u8, &reference, &pixels);
    const glass = instance.Instance{ .kind = @backingInt(instance.Kind.backdrop_blur), .rect = .{ 10, 10, 50, 25 }, .shadow_blur = 3 };
    // More instances than retained storage, then real backdrop sampling.
    for ([_][]const instance.Instance{ &.{ quad, quad }, &.{glass} }) |list| {
        try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, list, bg, null, images, &scratch));
        rasterizeWithAtlases(&full, list, bg, null, images, &scratch);
        try std.testing.expectEqualSlices(u8, &reference, &pixels);
        try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, &.{quad}, bg, null, images, null));
    }
    fb.scale_factor = 1.25;
    try std.testing.expectEqualSlices(PixelRect, &.{all}, renderer.draw(&fb, &.{quad}, bg, null, images, null));
    fb = Framebuffer.init(57, 83, &pixels);
    const taller = PixelRect{ .x0 = 0, .y0 = 0, .x1 = 57, .y1 = 83 };
    try std.testing.expectEqualSlices(PixelRect, &.{taller}, renderer.draw(&fb, &.{quad}, bg, null, images, null));
    try std.testing.expectEqualSlices(PixelRect, &.{taller}, renderer.draw(&fb, &.{quad}, theme.DARK.bg, null, images, null));
}

test "tile coverage preserves offset shadows and excludes gradient metadata" {
    const gpa = std.testing.allocator;
    const grid = try gpa.create(spatial_grid.SpatialGrid);
    defer gpa.destroy(grid);
    const w = 160;
    const h = 160;
    grid.* = spatial_grid.SpatialGrid.init(w, h);
    const reference = try gpa.alloc(u8, w * h * 4);
    defer gpa.free(reference);
    const actual = try gpa.alloc(u8, w * h * 4);
    defer gpa.free(actual);
    var full = Framebuffer.init(w, h, reference);
    var tiled = Framebuffer.init(w, h, actual);
    var damage: damage_mod.DamageTracker = .{};
    var previous: [1]instance.Instance = .{.{}};
    damage.markFull(w, h);
    _ = rasterizeTiledDamageWithAtlas(&tiled, &.{}, theme.DARK.bg, null, null, grid, &damage);
    for ([_]f32{ 0.25, 1, 5.5, 16, 33 }) |blur| {
        for ([_]f32{ -24.75, 0, 18.5 }) |offset| {
            for ([_]u32{ 0, instance.Instance.FLAG_GRADIENT, instance.Instance.FLAG_SPECULAR_RIM }) |flags| {
                const current = [_]instance.Instance{.{
                    .rect = .{ 65.25, 61.5, 23, 17 },
                    .fill_rgba = .{ 0.3, 0.4, 0.5, 1 },
                    .shadow_rgba = .{ 1, 0, 0, 1 },
                    .shadow_blur = blur,
                    .shadow_offset_x = offset,
                    .shadow_offset_y = -offset,
                    .flags = flags,
                }};
                damage.diffInstances(&previous, &current, w, h);
                _ = rasterizeTiledDamageWithAtlas(&tiled, &current, theme.DARK.bg, null, null, grid, &damage);
                rasterizeWithAtlas(&full, &current, theme.DARK.bg, null, null);
                try std.testing.expectEqualSlices(u8, reference, actual);
                // Both render paths share the pad. Check an actual red shadow
                // sample 24 pixels past the displaced right edge separately.
                if (blur == 33 and offset == 18.5 and flags == 0)
                    try std.testing.expect(actual[(50 * w + 131) * 4] > 32);
                previous = current;
            }
        }
    }
    rasterizeWithAtlas(&tiled, &.{}, theme.DARK.bg, null, null);
    const gradient = [_]instance.Instance{.{
        .rect = .{ 70, 70, 19, 19 },
        .fill_rgba = .{ 1, 0, 0, 1 },
        .border_rgba = .{ 0, 1, 0, 1 },
        .flags = instance.Instance.FLAG_GRADIENT | instance.Instance.FLAG_SPECULAR_RIM,
        .shadow_rgba = .{ 1, 0, 0, 1 },
        .shadow_blur = 1,
        .shadow_offset_x = 6.0,
        .shadow_offset_y = 1.0,
    }};
    damage.diffInstances(&.{}, &gradient, w, h);
    const tiles = rasterizeTiledDamageWithAtlas(&tiled, &gradient, theme.DARK.bg, null, null, grid, &damage);
    rasterizeWithAtlas(&full, &gradient, theme.DARK.bg, null, null);
    try std.testing.expectEqualSlices(u8, reference, actual);
    try std.testing.expectEqual(1, tiles);
    try std.testing.expectEqual(0, grid.queryTile(1, 2).len);
}

test "CPU image multiply matches W3C multiply + source-over reference pixels across alpha, ordering, overlap, and clip" {
    const gpa = std.testing.allocator;
    const ia = try gpa.create(image_atlas_mod.ImageAtlas);
    defer gpa.destroy(ia);
    ia.reset();

    const makeSolid = struct {
        fn upload(atlas: *image_atlas_mod.ImageAtlas, rgba: [4]u8) !image_atlas_mod.ImageEntry {
            var px: [4 * 4 * 4]u8 = undefined;
            for (0..16) |i| px[i * 4 ..][0..4].* = rgba;
            return (try atlas.uploadRgba(4, 4, &px)).*;
        }
    }.upload;

    const e_opaque = try makeSolid(ia, .{ 128, 255, 102, 255 });
    const e_partial = try makeSolid(ia, .{ 153, 51, 255, 102 });
    const e_opaque_src2 = try makeSolid(ia, .{ 153, 51, 255, 255 });
    const e_transparent = try makeSolid(ia, .{ 51, 255, 0, 0 });
    const e_norm1 = try makeSolid(ia, .{ 51, 255, 204, 102 });
    const e_mul_mid = try makeSolid(ia, .{ 153, 102, 204, 255 });
    const e_norm3 = try makeSolid(ia, .{ 255, 0, 51, 102 });
    const e_ov_a = try makeSolid(ia, .{ 153, 51, 255, 153 });
    const e_ov_b = try makeSolid(ia, .{ 102, 204, 51, 102 });

    var pix: [16 * 16 * 4]u8 = undefined;
    var fb = Framebuffer.init(16, 16, &pix);
    const center = (8 * 16 + 8) * 4;

    // 1. Opaque colored destination + opaque colored source: Cs * Cb.
    const q1 = image_atlas_mod.computeFittedImageQuad(.{ 2, 2, 12, 12 }, &e_opaque, .stretch).toInstanceWithBlend(.multiply, 0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0, null, 1, 0);
    rasterizeWithAtlases(&fb, &.{q1}, .{ 200.0 / 255.0, 100.0 / 255.0, 50.0 / 255.0, 1.0 }, null, ia, null);
    try std.testing.expectEqualSlices(u8, &.{ 100, 100, 20, 255 }, pix[center..][0..4]);

    // 2. Partial source alpha (0.4) over opaque destination (0.8, 0.6, 0.4, 1.0).
    const q2 = image_atlas_mod.computeFittedImageQuad(.{ 2, 2, 12, 12 }, &e_partial, .stretch).toInstanceWithBlend(.multiply, 0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0, null, 2, 0);
    rasterizeWithAtlases(&fb, &.{q2}, .{ 204.0 / 255.0, 153.0 / 255.0, 102.0 / 255.0, 1.0 }, null, ia, null);
    try std.testing.expectEqualSlices(u8, &.{ 171, 104, 102, 255 }, pix[center..][0..4]);

    // 3. Opaque source over partial destination alpha (0.6).
    const q3 = image_atlas_mod.computeFittedImageQuad(.{ 2, 2, 12, 12 }, &e_opaque_src2, .stretch).toInstanceWithBlend(.multiply, 0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0, null, 3, 0);
    rasterizeWithAtlases(&fb, &.{q3}, .{ 204.0 / 255.0, 153.0 / 255.0, 102.0 / 255.0, 153.0 / 255.0 }, null, ia, null);
    try std.testing.expectEqualSlices(u8, &.{ 135, 39, 163, 255 }, pix[center..][0..4]);

    // 4. Partial source alpha (0.4) over partial destination alpha (0.8).
    rasterizeWithAtlases(&fb, &.{q2}, .{ 204.0 / 255.0, 153.0 / 255.0, 102.0 / 255.0, 204.0 / 255.0 }, null, ia, null);
    try std.testing.expectEqualSlices(u8, &.{ 170, 99, 116, 224 }, pix[center..][0..4]);

    // 5. Fully transparent source leaves translucent destination byte-for-byte unchanged.
    const q5 = image_atlas_mod.computeFittedImageQuad(.{ 2, 2, 12, 12 }, &e_transparent, .stretch).toInstanceWithBlend(.multiply, 0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0, null, 5, 0);
    rasterizeWithAtlases(&fb, &.{q5}, .{ 204.0 / 255.0, 153.0 / 255.0, 102.0 / 255.0, 153.0 / 255.0 }, null, ia, null);
    try std.testing.expectEqualSlices(u8, &.{ 204, 153, 102, 153 }, pix[center..][0..4]);

    // 6. Colored translucent source over fully transparent destination emits source straight RGBA.
    rasterizeWithAtlases(&fb, &.{q2}, .{ 200.0 / 255.0, 100.0 / 255.0, 50.0 / 255.0, 0.0 }, null, ia, null);
    try std.testing.expectEqualSlices(u8, &.{ 153, 51, 255, 102 }, pix[center..][0..4]);

    // 7. Mixed normal -> multiply -> normal ordering.
    const seq = [_]instance.Instance{
        image_atlas_mod.computeFittedImageQuad(.{ 2, 2, 12, 12 }, &e_norm1, .stretch).toInstanceWithBlend(.normal, 0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0, null, 10, 0),
        image_atlas_mod.computeFittedImageQuad(.{ 2, 2, 12, 12 }, &e_mul_mid, .stretch).toInstanceWithBlend(.multiply, 0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0, null, 11, 1),
        image_atlas_mod.computeFittedImageQuad(.{ 2, 2, 12, 12 }, &e_norm3, .stretch).toInstanceWithBlend(.normal, 0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0, null, 12, 2),
    };
    rasterizeWithAtlases(&fb, &seq, .{ 204.0 / 255.0, 153.0 / 255.0, 102.0 / 255.0, 1.0 }, null, ia, null);
    try std.testing.expectEqualSlices(u8, &.{ 154, 47, 89, 255 }, pix[center..][0..4]);

    // 8. Overlapping multiply images (A-only, overlap A->B, B-only) + clip + corner radius.
    const ov = [_]instance.Instance{
        image_atlas_mod.computeFittedImageQuad(.{ 1, 1, 12, 14 }, &e_ov_a, .stretch).toInstanceWithBlend(.multiply, 6.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0, [4]f32{ 1, 1, 14, 14 }, 20, 0),
        image_atlas_mod.computeFittedImageQuad(.{ 6, 0, 10, 16 }, &e_ov_b, .stretch).toInstanceWithBlend(.multiply, 0.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0, [4]f32{ 1, 1, 14, 14 }, 21, 1),
    };
    const bg: theme.Color = .{ 204.0 / 255.0, 204.0 / 255.0, 204.0 / 255.0, 1.0 };
    rasterizeWithAtlases(&fb, &ov, bg, null, ia, null);
    try std.testing.expectEqualSlices(u8, &.{ 204, 204, 204, 255 }, pix[(0 * 16 + 8) * 4 ..][0..4]); // clipped out of B
    try std.testing.expectEqualSlices(u8, &.{ 204, 204, 204, 255 }, pix[(1 * 16 + 1) * 4 ..][0..4]); // outside radius 6 corner of A
    try std.testing.expectEqualSlices(u8, &.{ 155, 106, 204, 255 }, pix[(8 * 16 + 3) * 4 ..][0..4]); // A-only
    try std.testing.expectEqualSlices(u8, &.{ 118, 98, 139, 255 }, pix[(8 * 16 + 8) * 4 ..][0..4]); // A then B overlap
    try std.testing.expectEqualSlices(u8, &.{ 155, 188, 139, 255 }, pix[(8 * 16 + 13) * 4 ..][0..4]); // B-only

    // 9. DamageRenderer matches full raster when toggling normal <-> multiply.
    var dmg_pix: [16 * 16 * 4]u8 = undefined;
    var dmg_fb = Framebuffer.init(16, 16, &dmg_pix);
    var history: [1]instance.Instance = undefined;
    var renderer = DamageRenderer{ .history = &history };
    const norm_q = image_atlas_mod.computeFittedImageQuad(.{ 2, 2, 12, 12 }, &e_opaque, .stretch).toInstanceWithBlend(.normal, 0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0, null, 1, 0);
    _ = renderer.draw(&dmg_fb, &.{norm_q}, bg, null, ia, null);
    const dmg_to_mul = renderer.draw(&dmg_fb, &.{q1}, bg, null, ia, null);
    try std.testing.expect(dmg_to_mul.len > 0);
    rasterizeWithAtlases(&fb, &.{q1}, bg, null, ia, null);
    try std.testing.expectEqualSlices(u8, &pix, &dmg_pix);
    const dmg_to_norm = renderer.draw(&dmg_fb, &.{norm_q}, bg, null, ia, null);
    try std.testing.expect(dmg_to_norm.len > 0);
    rasterizeWithAtlases(&fb, &.{norm_q}, bg, null, ia, null);
    try std.testing.expectEqualSlices(u8, &pix, &dmg_pix);
}

test "damage pixel rects cover reset, full, fractional, non-finite and capacity cases" {
    var dt: damage_mod.DamageTracker = .{};
    var out: [damage_mod.MAX_DAMAGE_RECTS]PixelRect = undefined;
    const all = PixelRect{ .x0 = 0, .y0 = 0, .x1 = 50, .y1 = 30 };
    try std.testing.expectEqual(0, (try damagePixelRects(&dt, 50, 30, 1, &out)).len);
    try std.testing.expectEqual(0, (try damagePixelRects(&dt, 50, 30, 1, out[0..0])).len);

    dt.addRect(.{ .x = 2.25, .y = 3.75, .w = 4.5, .h = 0.5 }, 50, 30);
    dt.addRect(.{ .x = 40.5, .y = 20, .w = 100, .h = 100 }, 50, 30);
    try std.testing.expectEqualSlices(PixelRect, &.{
        .{ .x0 = 2, .y0 = 3, .x1 = 7, .y1 = 5 },
        .{ .x0 = 40, .y0 = 20, .x1 = 50, .y1 = 30 },
    }, try damagePixelRects(&dt, 50, 30, 1, &out));
    // Density scaling rounds outward and clips to the physical surface.
    try std.testing.expectEqualSlices(PixelRect, &.{
        .{ .x0 = 3, .y0 = 5, .x1 = 11, .y1 = 7 },
        .{ .x0 = 60, .y0 = 30, .x1 = 64, .y1 = 40 },
    }, try damagePixelRects(&dt, 64, 40, 1.5, &out));
    // Excess merges into the last slot instead of being dropped.
    try std.testing.expectEqualSlices(PixelRect, &.{
        .{ .x0 = 2, .y0 = 3, .x1 = 50, .y1 = 30 },
    }, try damagePixelRects(&dt, 50, 30, 1, out[0..1]));
    const before = out;
    try std.testing.expectError(error.BufferTooSmall, damagePixelRects(&dt, 50, 30, 1, out[0..0]));
    try std.testing.expectEqualSlices(PixelRect, &before, &out);
    for ([_]f32{ 0, -1, std.math.nan(f32), std.math.inf(f32) }) |scale| {
        try std.testing.expectEqualSlices(PixelRect, &.{all}, try damagePixelRects(&dt, 50, 30, scale, &out));
    }
    try std.testing.expectEqual(0, (try damagePixelRects(&dt, 0, 30, 1, &out)).len);

    // Overflow to infinity and a NaN viewport both widen to the whole frame.
    try std.testing.expectEqualSlices(PixelRect, &.{all}, try damagePixelRects(&dt, 50, 30, 3e38, &out));
    dt.reset();
    dt.addRect(.{ .x = 1, .y = 1, .w = 2, .h = 2 }, std.math.nan(f32), 30);
    try std.testing.expectEqualSlices(PixelRect, &.{all}, try damagePixelRects(&dt, 50, 30, 1, &out));

    // Degenerate input reports nothing; full damage ignores stored rects.
    dt.reset();
    dt.addRect(.{ .x = 60, .y = 1, .w = 2, .h = 2 }, 50, 30);
    dt.addRect(.{ .x = 1, .y = 1, .w = 0, .h = 2 }, 50, 30);
    try std.testing.expectEqual(0, (try damagePixelRects(&dt, 50, 30, 1, &out)).len);
    dt.markFull(10, 10);
    try std.testing.expectEqualSlices(PixelRect, &.{all}, try damagePixelRects(&dt, 50, 30, 1, &out));
    dt.reset();
    try std.testing.expectEqual(0, (try damagePixelRects(&dt, 50, 30, 1, &out)).len);
}

const PatchOracle = struct {
    const W: u32 = 192;
    const H: u32 = 120;
    const MAX_SCALE: u32 = 2;
    const CAP = MAX_SCALE * W * (MAX_SCALE * H + 5) * 4;

    var reference: [CAP]u8 = undefined;
    var patched: [CAP]u8 = undefined;

    /// Cards with shadows, an image tile, an optional toast overlapping the
    /// last card, and labels; `labels` flips one bit per changed label.
    fn build(buf: []instance.Instance, seed: u64, toast: bool, labels: u32, tex: [4]f32) []const instance.Instance {
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        var n: usize = 0;
        buf[n] = .{ .rect = .{ 0, 0, W, H }, .fill_rgba = .{ 0.05, 0.06, 0.08, 1 } };
        n += 1;
        for (0..3) |c| {
            buf[n] = .{
                .rect = .{ 6 + @as(f32, @floatFromInt(c)) * 62 + random.float(f32), 8.5, 54, 40 },
                .radii = @splat(6),
                .fill_rgba = .{ 0.12, 0.14, 0.2, 0.9 },
                .shadow_rgba = .{ 0, 0, 0, 0.5 },
                .shadow_blur = 6,
                .shadow_offset_y = 3,
            };
            n += 1;
        }
        buf[n] = .{ .kind = @backingInt(instance.Kind.image), .rect = .{ 20.5, 58, 24, 24 }, .radii = tex, .fill_rgba = @splat(1) };
        n += 1;
        if (toast) {
            buf[n] = .{
                .rect = .{ 120 + random.float(f32) * 8, 36.25, 64, 28 },
                .radii = @splat(5),
                .fill_rgba = .{ 0.2, 0.25, 0.35, 0.85 },
                .shadow_rgba = .{ 0, 0, 0, 0.4 },
                .shadow_blur = 5,
                .shadow_offset_y = 2,
            };
            n += 1;
        }
        for (0..20) |g| {
            const on = (labels >> @intCast(g)) & 1 == 1;
            buf[n] = .{
                .rect = .{ 4 + @as(f32, @floatFromInt(g % 10)) * 18.5, 92 + @as(f32, @floatFromInt(g / 10)) * 13, 14, 9 },
                .radii = @splat(2),
                .fill_rgba = .{ if (on) 0.3 else 0.8, 0.8, 0.8, 1 },
            };
            n += 1;
        }
        return buf[0..n];
    }
};

test "only exported damage pixels patch a retained buffer to match a full raster" {
    const a = std.testing.allocator;
    const images = try a.create(image_atlas_mod.ImageAtlas);
    defer a.destroy(images);
    // The renderer keeps its own surface. Sharing `patched` would hide a
    // skipped replay behind the copy the oracle has already made.
    const retained = try a.alloc(u8, PatchOracle.CAP);
    defer a.free(retained);
    var lists: [2][32]instance.Instance = undefined;
    var history: [32]instance.Instance = undefined;
    var out: [damage_mod.MAX_DAMAGE_RECTS]PixelRect = undefined;
    var prng = std.Random.DefaultPrng.init(0x5EED_0211);
    const random = prng.random();
    var full_bytes: u64 = 0;
    var patch_bytes: u64 = 0;
    for (0..12) |round| {
        const seed = random.int(u64);
        const scale: u32 = if (round % 3 == 2) 2 else 1;
        const capacity: usize = switch (round % 4) {
            0 => damage_mod.MAX_DAMAGE_RECTS,
            1 => 1,
            else => 3,
        };
        images.reset();
        const tex = try images.uploadRgba(1, 1, &.{ 255, 51, 42, 255 });
        const uv: [4]f32 = .{ @floatFromInt(tex.x), @floatFromInt(tex.y), @floatFromInt(tex.x + 1), @floatFromInt(tex.y + 1) };
        var dt: damage_mod.DamageTracker = .{};
        var renderer = DamageRenderer{ .history = &history };
        var prev: []const instance.Instance = &.{};
        var w = PatchOracle.W * scale;
        var h = PatchOracle.H * scale;
        @memset(&PatchOracle.patched, 0xA5);
        @memset(retained, 0xC3);
        const labels = random.int(u20);
        // base, insert toast, remove toast, one label, many labels, atlas
        // re-upload, idle, then a size change and an idle frame at that size.
        for (0..9) |frame| {
            const list = PatchOracle.build(&lists[frame % 2], seed, frame == 1, switch (frame) {
                0...2 => labels,
                3 => labels ^ 1,
                else => labels ^ 0xFFFFE,
            }, uv);
            if (frame == 5) {
                images.reset();
                _ = try images.uploadRgba(1, 1, &.{ 35, 78, 255, 255 });
            }
            if (frame == 7) {
                w -= 7;
                h += 5;
            }
            const vw: f32 = @as(f32, @floatFromInt(w)) / @as(f32, @floatFromInt(scale));
            const vh: f32 = @as(f32, @floatFromInt(h)) / @as(f32, @floatFromInt(scale));
            if (frame == 0) dt.markFull(vw, vh) else dt.diffInstancesWithAtlases(prev, list, vw, vh, 0, images.generation);

            var ref_fb = Framebuffer.initScaled(w, h, @floatFromInt(scale), &PatchOracle.reference);
            rasterizeWithAtlases(&ref_fb, list, theme.DARK.bg, null, images, null);
            const n = w * h * 4;
            if (frame == 7) @memset(PatchOracle.patched[0..n], 0x5A);
            const regions = try damagePixelRects(&dt, w, h, @floatFromInt(scale), out[0..capacity]);
            switch (frame) {
                0, 7 => try std.testing.expectEqualSlices(PixelRect, &.{.{ .x0 = 0, .y0 = 0, .x1 = w, .y1 = h }}, regions),
                6, 8 => try std.testing.expectEqual(0, regions.len),
                else => try std.testing.expect(regions.len > 0 and regions.len <= capacity),
            }
            for (regions) |r| {
                try std.testing.expect(r.x0 < r.x1 and r.x1 <= w and r.y0 < r.y1 and r.y1 <= h);
                patch_bytes += @as(u64, r.x1 - r.x0) * (r.y1 - r.y0) * 4;
                for (r.y0..r.y1) |y| {
                    const start = (y * w + r.x0) * 4;
                    const end = (y * w + r.x1) * 4;
                    @memcpy(PatchOracle.patched[start..end], PatchOracle.reference[start..end]);
                }
            }
            full_bytes += n;
            try std.testing.expectEqualSlices(u8, PatchOracle.reference[0..n], PatchOracle.patched[0..n]);

            // The retained renderer reports the same pixels from its own tracker
            // once both have an atlas baseline; markFull alone does not set one.
            if (scale == 1 and capacity == damage_mod.MAX_DAMAGE_RECTS) {
                // Every changed frame starts stale, so only the replay can fix it.
                try std.testing.expectEqual(regions.len == 0, std.mem.eql(u8, PatchOracle.reference[0..n], retained[0..n]));
                var fb = Framebuffer.init(w, h, retained);
                const drawn = renderer.draw(&fb, list, theme.DARK.bg, null, images, null);
                if (frame != 1) try std.testing.expectEqualSlices(PixelRect, regions, drawn);
                try std.testing.expectEqualSlices(u8, PatchOracle.reference[0..n], retained[0..n]);
            }
            prev = list;
        }
    }
    try std.testing.expect(patch_bytes * 3 < full_bytes);
}

test "tiled damage follows framebuffer resizes on one grid" {
    const gpa = std.testing.allocator;
    const grid = try gpa.create(spatial_grid.SpatialGrid);
    defer gpa.destroy(grid);
    grid.* = spatial_grid.SpatialGrid.init(129, 99);
    const max_bytes = 1000 * 600 * 4;
    const reference = try gpa.alloc(u8, max_bytes);
    defer gpa.free(reference);
    const actual = try gpa.alloc(u8, max_bytes);
    defer gpa.free(actual);
    // Content reaches past every size below, so revealed edges must be drawn.
    const scene = [_]instance.Instance{
        .{ .rect = .{ 2, 3, 990, 590 }, .fill_rgba = .{ 0.2, 0.3, 0.4, 1 } },
        .{ .rect = .{ 30, 33, 9, 14 }, .fill_rgba = .{ 1, 0, 0, 1 }, .radii = @splat(3) },
        .{ .rect = .{ 35.5, 41, 120, 7 }, .fill_rgba = .{ 0, 1, 0, 0.7 } },
        .{ .rect = .{ 100, 80, 40, 30 }, .fill_rgba = .{ 1, 1, 0, 1 }, .border_rgba = .{ 0, 0, 1, 1 }, .border_width = 2 },
    };
    var damage: damage_mod.DamageTracker = .{};
    var previous: []const instance.Instance = &.{};
    // Shrink beneath old tile origins, idle, grow within one tile, return,
    // exceed the grid cap and come back.
    const Step = struct { w: u32, h: u32, scene: bool, idle: bool };
    const steps = [_]Step{
        .{ .w = 129, .h = 99, .scene = true, .idle = false },
        .{ .w = 33, .h = 37, .scene = true, .idle = false },
        .{ .w = 33, .h = 37, .scene = true, .idle = true },
        .{ .w = 40, .h = 50, .scene = true, .idle = false },
        .{ .w = 129, .h = 99, .scene = true, .idle = false },
        .{ .w = 129, .h = 99, .scene = true, .idle = true },
        .{ .w = 1000, .h = 600, .scene = true, .idle = false },
        .{ .w = 129, .h = 99, .scene = false, .idle = false },
        .{ .w = 129, .h = 99, .scene = true, .idle = false },
    };
    for (steps) |step| {
        const bytes = step.w * step.h * 4;
        var full = Framebuffer.init(step.w, step.h, reference[0..bytes]);
        var tiled = Framebuffer.init(step.w, step.h, actual[0..bytes]);
        const current: []const instance.Instance = if (step.scene) &scene else &.{};
        const vw: f32 = @floatFromInt(step.w);
        const vh: f32 = @floatFromInt(step.h);
        damage.diffInstances(previous, current, vw, vh);
        const tiles = rasterizeTiledDamageWithAtlas(&tiled, current, theme.DARK.bg, null, null, grid, &damage);
        if (step.idle) try std.testing.expectEqual(@as(u32, 0), tiles) else try std.testing.expect(tiles > 0);
        rasterizeWithAtlas(&full, current, theme.DARK.bg, null, null);
        try std.testing.expectEqualSlices(u8, full.pixels, tiled.pixels);
        previous = current;
    }
    // A size change repaints even when the caller reports no damage.
    var resized = Framebuffer.init(40, 50, actual[0 .. 40 * 50 * 4]);
    @memset(resized.pixels, 0);
    const none: damage_mod.DamageTracker = .{};
    try std.testing.expectEqual(@as(u32, 4), rasterizeTiledDamageWithAtlas(&resized, &scene, theme.DARK.bg, null, null, grid, &none));
    var full = Framebuffer.init(40, 50, reference[0 .. 40 * 50 * 4]);
    rasterizeWithAtlas(&full, &scene, theme.DARK.bg, null, null);
    try std.testing.expectEqualSlices(u8, full.pixels, resized.pixels);
    try std.testing.expectEqual(@as(u32, 0), rasterizeTiledDamageWithAtlas(&resized, &scene, theme.DARK.bg, null, null, grid, &none));
}

test "a logical blur under the raster cutoff keeps its shadow inside damage at every scale" {
    // 0.00075 is under the 0.001 shadow cutoff in logical units but passes it
    // once scaled by 1.5 or more, painting the 20 unit offset shadow.
    const plain = instance.Instance{ .rect = .{ 8, 8, 8, 8 }, .fill_rgba = .{ 0.9, 0.8, 0.7, 1 }, .shadow_rgba = .{ 0, 0, 0, 1 }, .shadow_blur = 0.00075, .shadow_offset_x = 20 };
    // The gradient angle and the rim strength reuse one offset lane each.
    var gradient = plain;
    gradient.flags = instance.Instance.FLAG_GRADIENT;
    gradient.shadow_offset_y = 20;
    var rim = plain;
    rim.flags = instance.Instance.FLAG_SPECULAR_RIM;
    const gpa = std.testing.allocator;
    const grid = try gpa.create(spatial_grid.SpatialGrid);
    defer gpa.destroy(grid);
    const cap = 192 * 192 * 4;
    const host = try gpa.alloc(u8, cap);
    defer gpa.free(host);
    const actual = try gpa.alloc(u8, cap);
    defer gpa.free(actual);
    const reference = try gpa.alloc(u8, cap);
    defer gpa.free(reference);
    var out: [damage_mod.MAX_DAMAGE_RECTS]PixelRect = undefined;
    const bg = theme.DARK.bg;
    for ([_]instance.Instance{ plain, gradient, rim }) |card| {
        var moved = card;
        moved.rect = .{ 16, 18, 8, 8 };
        const frames = [_][]const instance.Instance{ &.{card}, &.{moved}, &.{} };
        for ([_]f32{ 1, 1.5, 2, 3, 4 }) |scale| {
            const px: u32 = @intFromFloat(48 * scale);
            const n = @as(usize, px) * px * 4;
            grid.* = spatial_grid.SpatialGrid.init(px, px);
            var damage: damage_mod.DamageTracker = .{};
            damage.markFull(48, 48);
            @memset(host[0..n], 0x5A);
            var prev: []const instance.Instance = &.{};
            for (frames, 0..) |list, frame| {
                if (frame > 0) damage.diffInstances(prev, list, 48, 48);
                var fb = Framebuffer.initScaled(px, px, scale, actual[0..n]);
                const up = try rasterizeTiledDamageAndUploads(&fb, list, bg, null, null, null, grid, &damage, &out);
                for (up.rects) |r| {
                    for (r.y0..r.y1) |y| {
                        const start = (y * px + r.x0) * 4;
                        const end = (y * px + r.x1) * 4;
                        @memcpy(host[start..end], fb.pixels[start..end]);
                    }
                }
                var full = Framebuffer.initScaled(px, px, scale, reference[0..n]);
                rasterizeWithAtlases(&full, list, bg, null, null, null);
                // The shadow is really drawn where the scaled blur passes.
                if (frame < 2) {
                    const shadow = if (card.flags == instance.Instance.FLAG_GRADIENT) [2]f32{ list[0].rect[0] + 4, list[0].rect[1] + 24 } else [2]f32{ list[0].rect[0] + 24, list[0].rect[1] + 4 };
                    const sx: usize = @intFromFloat(shadow[0] * scale);
                    const sy: usize = @intFromFloat(shadow[1] * scale);
                    const at = (sy * px + sx) * 4;
                    try std.testing.expectEqual(scale >= 1.5, full.pixels[at] != floatToU8(bg[0]));
                }
                try std.testing.expectEqualSlices(u8, full.pixels, fb.pixels);
                try std.testing.expectEqualSlices(u8, full.pixels, host[0..n]);
                prev = list;
            }
        }
    }
}

test "a failed tile build uploads the whole surface and later edits stay partial" {
    const gpa = std.testing.allocator;
    const grid = try gpa.create(spatial_grid.SpatialGrid);
    defer gpa.destroy(grid);
    const px = 96;
    const n = px * px * 4;
    const host = try gpa.alloc(u8, n);
    defer gpa.free(host);
    const actual = try gpa.alloc(u8, n);
    defer gpa.free(actual);
    const reference = try gpa.alloc(u8, n);
    defer gpa.free(reference);
    const base = [_]instance.Instance{
        .{ .rect = .{ 0, 0, px, px }, .fill_rgba = .{ 0.1, 0.2, 0.3, 1 } },
        .{ .rect = .{ 70, 70, 6, 6 }, .fill_rgba = .{ 1, 1, 0, 1 } },
    };
    var moved = base;
    moved[1].rect[0] = 74;
    // Too many instances, then too many tile entries: 3000 copies that each
    // reach six tiles. Both crowds damage well under the whole surface.
    const crowds = [_]struct { count: usize, rect: [4]f32, err: spatial_grid.Error }{
        .{ .count = spatial_grid.MAX_BIN_NODES + 1, .rect = .{ 10, 10, 4, 4 }, .err = error.TooManyInstances },
        .{ .count = 3000, .rect = .{ 20, 20, 50, 20 }, .err = error.BinOverflow },
    };
    var slots: [8]PixelRect = undefined;
    for (crowds) |crowd| {
        const list = try gpa.alloc(instance.Instance, crowd.count);
        defer gpa.free(list);
        @memcpy(list[0..base.len], &base);
        @memset(list[base.len..], .{ .rect = crowd.rect, .fill_rgba = .{ 0.9, 0.3, 0.2, 0.01 } });
        grid.* = spatial_grid.SpatialGrid.init(px, px);
        try std.testing.expectError(crowd.err, grid.build(list));

        var damage: damage_mod.DamageTracker = .{};
        damage.markFull(px, px);
        @memset(host, 0);
        var prev: []const instance.Instance = &.{};
        for ([_][]const instance.Instance{ &base, list, &base, &moved }, 0..) |next, frame| {
            if (frame > 0) damage.diffInstances(prev, next, px, px);
            const declared = try damagePixelRects(&damage, px, px, 1, &slots);
            const declared_area = if (declared.len == 1) (declared[0].x1 - declared[0].x0) * (declared[0].y1 - declared[0].y0) else 0;
            // Old bytes the host still holds from earlier textures.
            if (frame == 1) {
                try std.testing.expect(declared.len == 1 and declared_area * 4 < px * px);
                @memset(host, 0xA5);
            }
            var fb = Framebuffer.init(px, px, actual);
            const up = try rasterizeTiledDamageAndUploads(&fb, next, theme.DARK.bg, null, null, null, grid, &damage, &slots);
            var area: u32 = 0;
            for (up.rects) |r| {
                area += (r.x1 - r.x0) * (r.y1 - r.y0);
                for (r.y0..r.y1) |y| @memcpy(host[(y * px + r.x0) * 4 .. (y * px + r.x1) * 4], fb.pixels[(y * px + r.x0) * 4 .. (y * px + r.x1) * 4]);
            }
            switch (frame) {
                0, 1 => try std.testing.expectEqualSlices(PixelRect, &.{.{ .x0 = 0, .y0 = 0, .x1 = px, .y1 = px }}, up.rects),
                // Back under the limits only the damage is uploaded.
                2 => try std.testing.expect(area == declared_area and area * 4 < px * px),
                else => try std.testing.expect(up.tiles == 1 and area <= 14 * 10),
            }
            var full = Framebuffer.init(px, px, reference);
            rasterizeWithAtlases(&full, next, theme.DARK.bg, null, null, null);
            try std.testing.expectEqualSlices(u8, full.pixels, fb.pixels);
            try std.testing.expectEqualSlices(u8, full.pixels, host);
            prev = next;
        }
    }
}

test "a rim-only card survives tile culling through a failed build and recovery" {
    const gpa = std.testing.allocator;
    const grid = try gpa.create(spatial_grid.SpatialGrid);
    defer gpa.destroy(grid);
    const px = 96;
    const n = px * px * 4;
    const host = try gpa.alloc(u8, n);
    defer gpa.free(host);
    const actual = try gpa.alloc(u8, n);
    defer gpa.free(actual);
    const reference = try gpa.alloc(u8, n);
    defer gpa.free(reference);
    // Every alpha is zero, yet the specular rim still paints. The control
    // paints nothing at all, so it stays out of the bins.
    const rim = instance.Instance{ .rect = .{ 8, 8, 24, 24 }, .radii = @splat(4), .flags = instance.Instance.FLAG_SPECULAR_RIM };
    const noop = instance.Instance{ .rect = .{ 60, 60, 12, 12 }, .fill_rgba = .{ 1, 1, 1, 0.001 } };
    const base = [_]instance.Instance{ rim, noop };
    var moved = base;
    moved[0].rect[0] = 12;
    // More instances than the grid holds, all of them no-ops.
    const crowd = try gpa.alloc(instance.Instance, spatial_grid.MAX_BIN_NODES + 1);
    defer gpa.free(crowd);
    @memcpy(crowd[0..base.len], &base);
    @memset(crowd[base.len..], noop);

    var damage: damage_mod.DamageTracker = .{};
    damage.markFull(px, px);
    grid.* = spatial_grid.SpatialGrid.init(px, px);
    @memset(host, 0);
    var slots: [8]PixelRect = undefined;
    var prev: []const instance.Instance = &.{};
    for ([_][]const instance.Instance{ &base, crowd, &base, &moved }, 0..) |next, frame| {
        if (frame > 0) damage.diffInstances(prev, next, px, px);
        var fb = Framebuffer.init(px, px, actual);
        const up = try rasterizeTiledDamageAndUploads(&fb, next, theme.DARK.bg, null, null, null, grid, &damage, &slots);
        var area: u32 = 0;
        for (up.rects) |r| {
            area += (r.x1 - r.x0) * (r.y1 - r.y0);
            for (r.y0..r.y1) |y| @memcpy(host[(y * px + r.x0) * 4 .. (y * px + r.x1) * 4], fb.pixels[(y * px + r.x0) * 4 .. (y * px + r.x1) * 4]);
        }
        switch (frame) {
            0, 1 => try std.testing.expect(area == px * px),
            else => {
                // Recovered: bins hold the rim and never the control.
                try std.testing.expectEqualSlices(u16, &.{0}, grid.queryTile(0, 0));
                try std.testing.expectEqual(0, grid.queryTile(2, 2).len);
                try std.testing.expect(area * 8 < px * px);
            },
        }
        var full = Framebuffer.init(px, px, reference);
        rasterizeWithAtlases(&full, next, theme.DARK.bg, null, null, null);
        try std.testing.expectEqualSlices(u8, full.pixels, fb.pixels);
        try std.testing.expectEqualSlices(u8, full.pixels, host);
        prev = next;
    }
    // The rim is really on screen and the control left the clear color.
    var clear_px: [4]u8 = undefined;
    var clear_fb = Framebuffer.init(1, 1, &clear_px);
    clear_fb.clear(theme.DARK.bg);
    try std.testing.expect(!std.mem.eql(u8, &clear_px, reference[(10 * px + 14) * 4 ..][0..4]));
    try std.testing.expectEqualSlices(u8, &clear_px, reference[(66 * px + 66) * 4 ..][0..4]);
}

test "tile culling keeps faint layers the full raster still blends" {
    const gpa = std.testing.allocator;
    const glyphs = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(glyphs);
    glyphs.reset();
    _ = try glyphs.uploadGlyphR8('X', 12, .regular, 8, 8, 8, &@as([64]u8, @splat(200)), 8);
    var text: [1]instance.Instance = undefined;
    var count: u32 = 0;
    const faint: theme.Color = .{ 1, 0.5, 0.2, 0.0005 };
    try glyphs.emitText(&text, &count, "X", 10, 10, 12, faint, null);
    const images = try gpa.create(image_atlas_mod.ImageAtlas);
    defer gpa.destroy(images);
    images.reset();
    const e = try images.uploadRgba(1, 1, &.{ 255, 255, 255, 255 });
    const uv: [4]f32 = .{ @floatFromInt(e.x), @floatFromInt(e.y), @floatFromInt(e.x + 1), @floatFromInt(e.y + 1) };
    const K = instance.Kind;
    // Over a transparent clear any positive fill alpha moves the color
    // bytes of these kinds. Rect and image layers at this alpha are skipped
    // by the raster itself, so they remain culled.
    const cases = [_]struct { inst: instance.Instance, paints: bool }{
        .{ .inst = text[0], .paints = true },
        .{ .inst = .{ .kind = @backingInt(K.glow), .rect = .{ 10, 10, 20, 20 }, .fill_rgba = faint }, .paints = true },
        .{ .inst = .{ .kind = @backingInt(K.segment), .rect = .{ 10, 10, 40, 30 }, .border_width = 3, .fill_rgba = faint }, .paints = true },
        .{ .inst = .{ .kind = @backingInt(K.arc), .rect = .{ 30, 30, 12, 3 }, .radii = .{ 0, 3, 0, 0 }, .fill_rgba = faint }, .paints = true },
        .{ .inst = .{ .kind = @backingInt(K.shard), .rect = .{ 10, 10, 40, 12 }, .radii = .{ 20, 40, 0, 0 }, .fill_rgba = faint }, .paints = true },
        .{ .inst = .{ .rect = .{ 10, 10, 20, 20 }, .flags = instance.Instance.FLAG_GRADIENT, .fill_rgba = faint, .border_rgba = faint }, .paints = false },
        .{ .inst = .{ .kind = @backingInt(K.image), .rect = .{ 10, 10, 20, 20 }, .radii = uv, .fill_rgba = faint, .flags = instance.Instance.FLAG_BLEND_MULTIPLY }, .paints = false },
        .{ .inst = .{ .kind = @backingInt(K.glow), .rect = .{ 10, 10, 20, 20 } }, .paints = false },
    };
    const clear: theme.Color = @splat(0);
    var grid = spatial_grid.SpatialGrid.init(64, 64);
    var tiled_px: [64 * 64 * 4]u8 = undefined;
    var full_px: [64 * 64 * 4]u8 = undefined;
    var empty: [64 * 64 * 4]u8 = @splat(0);
    for (cases) |c| {
        const list = [_]instance.Instance{c.inst};
        var damage: damage_mod.DamageTracker = .{};
        damage.markFull(64, 64);
        var tiled = Framebuffer.init(64, 64, &tiled_px);
        var full = Framebuffer.init(64, 64, &full_px);
        _ = rasterizeTiledDamageWithAtlases(&tiled, &list, clear, glyphs, images, null, &grid, &damage);
        rasterizeWithAtlases(&full, &list, clear, glyphs, images, null);
        try std.testing.expectEqual(c.paints, !std.mem.eql(u8, &empty, &full_px));
        try std.testing.expectEqual(c.paints, grid.entry_count > 0);
        try std.testing.expectEqualSlices(u8, &full_px, &tiled_px);
    }
}

const RetainedHost = struct {
    const S = 64;
    const N = S * S * 4;

    host: [N]u8 = @splat(0),
    actual: [N]u8 = undefined,
    reference: [N]u8 = undefined,
    grid: spatial_grid.SpatialGrid = spatial_grid.SpatialGrid.init(S, S),
    slots: [4]PixelRect = undefined,

    /// Renders through the tiled path, copies only the reported rects to the
    /// host and checks both copies against a full raster.
    fn frame(self: *RetainedHost, list: []const instance.Instance, scale: f32, clear: theme.Color, scratch: ?[]u8, damage: *const damage_mod.DamageTracker) !TiledUploads {
        var fb = Framebuffer.initScaled(S, S, scale, &self.actual);
        const up = try rasterizeTiledDamageAndUploads(&fb, list, clear, null, null, scratch, &self.grid, damage, &self.slots);
        for (up.rects) |r| {
            for (r.y0..r.y1) |y| @memcpy(self.host[(y * S + r.x0) * 4 .. (y * S + r.x1) * 4], fb.pixels[(y * S + r.x0) * 4 .. (y * S + r.x1) * 4]);
        }
        var full = Framebuffer.initScaled(S, S, scale, &self.reference);
        rasterizeWithAtlases(&full, list, clear, null, null, scratch);
        try std.testing.expectEqualSlices(u8, &self.reference, &self.actual);
        try std.testing.expectEqualSlices(u8, &self.reference, &self.host);
        return up;
    }

    fn isWhole(up: TiledUploads) bool {
        return up.rects.len == 1 and std.meta.eql(up.rects[0], PixelRect{ .x0 = 0, .y0 = 0, .x1 = S, .y1 = S });
    }
};

test "switching backdrop scratch repaints glass once and leaves other frames idle" {
    const gpa = std.testing.allocator;
    const h = try gpa.create(RetainedHost);
    defer gpa.destroy(h);
    h.* = .{};
    const scratch = try gpa.alloc(u8, 2 * RetainedHost.N);
    defer gpa.free(scratch);
    const one = scratch[0..RetainedHost.N];
    const two = scratch[RetainedHost.N..];
    var retained: [RetainedHost.N]u8 = undefined;
    var history: [4]instance.Instance = undefined;
    var renderer = DamageRenderer{ .history = &history };
    // Stripes under the glass make real blur differ from the plain pane.
    const glass = [_]instance.Instance{
        .{ .rect = .{ 0, 0, 64, 32 }, .fill_rgba = .{ 0.9, 0.2, 0.1, 1 } },
        .{ .rect = .{ 0, 32, 64, 32 }, .fill_rgba = .{ 0.1, 0.3, 0.9, 1 } },
        .{ .kind = @backingInt(instance.Kind.backdrop_blur), .rect = .{ 12, 20, 40, 24 }, .radii = @splat(4), .shadow_blur = 6, .fill_rgba = .{ 1, 1, 1, 0.1 } },
    };
    const plain = glass[0..2];
    const Step = struct { list: []const instance.Instance, scratch: ?[]u8, upload: enum { whole, partial, none } };
    const steps = [_]Step{
        .{ .list = &glass, .scratch = null, .upload = .whole },
        .{ .list = &glass, .scratch = one, .upload = .whole }, // real blur on
        .{ .list = &glass, .scratch = one, .upload = .none },
        .{ .list = &glass, .scratch = two, .upload = .none }, // same mode, other storage
        .{ .list = &glass, .scratch = null, .upload = .whole }, // real blur off
        .{ .list = &glass, .scratch = null, .upload = .none },
        .{ .list = plain, .scratch = null, .upload = .partial },
        .{ .list = plain, .scratch = one, .upload = .none }, // no glass to change
        .{ .list = plain, .scratch = null, .upload = .none },
    };
    var damage: damage_mod.DamageTracker = .{};
    damage.markFull(64, 64);
    var prev: []const instance.Instance = &.{};
    for (steps, 0..) |step, i| {
        if (i > 0) damage.diffInstances(prev, step.list, 64, 64);
        const up = try h.frame(step.list, 1, theme.DARK.bg, step.scratch, &damage);
        switch (step.upload) {
            .whole => try std.testing.expect(RetainedHost.isWhole(up)),
            .partial => try std.testing.expect(up.rects.len > 0 and !RetainedHost.isWhole(up)),
            .none => try std.testing.expect(up.tiles == 0 and up.rects.len == 0),
        }
        // The retained renderer redraws real blur in full and must leave it
        // behind once storage goes away.
        var fb = Framebuffer.init(64, 64, &retained);
        const drawn = renderer.draw(&fb, step.list, theme.DARK.bg, null, null, step.scratch);
        try std.testing.expectEqualSlices(u8, &h.reference, &retained);
        if (i == 5 or i >= 7) try std.testing.expectEqual(0, drawn.len);
        prev = step.list;
    }
}

test "full damage without rects still uploads the whole surface" {
    const all = PixelRect{ .x0 = 0, .y0 = 0, .x1 = 50, .y1 = 30 };
    var out: [2]PixelRect = undefined;
    const full: damage_mod.DamageTracker = .{ .full_damage = true };
    try std.testing.expectEqualSlices(PixelRect, &.{all}, try damagePixelRects(&full, 50, 30, 2, &out));
    try std.testing.expectError(error.BufferTooSmall, damagePixelRects(&full, 50, 30, 1, out[0..0]));

    const gpa = std.testing.allocator;
    const h = try gpa.create(RetainedHost);
    defer gpa.destroy(h);
    h.* = .{};
    const first = [_]instance.Instance{.{ .rect = .{ 4, 4, 10, 10 }, .fill_rgba = .{ 1, 0, 0, 1 } }};
    const second = [_]instance.Instance{.{ .rect = .{ 40, 30, 10, 10 }, .fill_rgba = .{ 0, 1, 0, 1 } }};
    try std.testing.expect(RetainedHost.isWhole(try h.frame(&first, 1, theme.DARK.bg, null, &full)));
    try std.testing.expect(RetainedHost.isWhole(try h.frame(&second, 1, theme.DARK.bg, null, &full)));
}

test "tiled uploads follow scale and clear color changes at one physical size" {
    const gpa = std.testing.allocator;
    const h = try gpa.create(RetainedHost);
    defer gpa.destroy(h);
    h.* = .{};
    const scene = [_]instance.Instance{.{ .rect = .{ 6, 6, 20, 12 }, .radii = @splat(3), .fill_rgba = .{ 0.2, 0.8, 0.4, 1 } }};
    const none: damage_mod.DamageTracker = .{};
    var full: damage_mod.DamageTracker = .{};
    full.markFull(64, 64);
    const dark = theme.DARK.bg;
    const light: theme.Color = .{ 0.9, 0.9, 0.95, 1 };
    try std.testing.expect(RetainedHost.isWhole(try h.frame(&scene, 1, dark, null, &full)));
    // The draw list is unchanged, so the instance diff is empty each time.
    for ([_]struct { scale: f32, clear: theme.Color }{
        .{ .scale = 2, .clear = dark },
        .{ .scale = 1, .clear = dark },
        .{ .scale = 1, .clear = light },
        .{ .scale = 2, .clear = dark },
    }) |step| {
        try std.testing.expect(RetainedHost.isWhole(try h.frame(&scene, step.scale, step.clear, null, &none)));
        try std.testing.expectEqual(0, (try h.frame(&scene, step.scale, step.clear, null, &none)).rects.len);
    }
}

test "an identical frame after a full mark stays idle on the tiled path at every scale" {
    const gpa = std.testing.allocator;
    const S = 64;
    const N = S * S * 4;
    const bufs = try gpa.alloc(u8, 3 * N);
    defer gpa.free(bufs);
    const atlases = try gpa.alloc(image_atlas_mod.ImageAtlas, 2);
    defer gpa.free(atlases);
    const grids = try gpa.alloc(spatial_grid.SpatialGrid, 2);
    defer gpa.free(grids);
    var uvs: [2][4]f32 = undefined;
    for (atlases, &uvs, [2][4]u8{ .{ 255, 20, 40, 255 }, .{ 20, 80, 255, 255 } }) |*atlas, *uv, rgba| {
        atlas.reset();
        var tex: [4 * 4 * 4]u8 = undefined;
        for (0..16) |i| @memcpy(tex[i * 4 ..][0..4], &rgba);
        const e = try atlas.uploadRgba(4, 4, &tex);
        uv.* = .{ @floatFromInt(e.x), @floatFromInt(e.y), @floatFromInt(e.x + e.w), @floatFromInt(e.y + e.h) };
    }
    try std.testing.expectEqualDeep(uvs[0], uvs[1]);
    // Only identity tells the atlases apart.
    atlases[1].generation = atlases[0].generation;
    const image = instance.Instance{ .kind = @backingInt(instance.Kind.image), .rect = .{ 4, 4, 8, 8 }, .radii = uvs[0], .fill_rgba = @splat(1) };
    const dot = instance.Instance{ .rect = .{ 14, 14, 4, 4 }, .fill_rgba = .{ 1, 1, 0, 1 } };
    var moved = dot;
    moved.rect[0] = 16;
    const list = [_]instance.Instance{ image, dot };
    const other = [_]instance.Instance{ image, moved };

    const Host = struct {
        bufs: []u8,
        grid: *spatial_grid.SpatialGrid,
        scale: f32,
        gen: u32,
        damage: damage_mod.DamageTracker = .{},
        slots: [8]PixelRect = undefined,

        fn logical(self: *const @This()) f32 {
            return S / self.scale;
        }
        fn diff(self: *@This(), prev: []const instance.Instance, next: []const instance.Instance) void {
            self.damage.diffInstancesWithAtlases(prev, next, self.logical(), self.logical(), 0, self.gen);
        }
        // Copies only the reported rects to the host and checks both copies
        // against a full raster.
        fn frame(self: *@This(), next: []const instance.Instance, atlas: *const image_atlas_mod.ImageAtlas) !TiledUploads {
            var fb = Framebuffer.initScaled(S, S, self.scale, self.bufs[N .. 2 * N]);
            const up = try rasterizeTiledDamageAndUploads(&fb, next, theme.DARK.bg, null, atlas, null, self.grid, &self.damage, &self.slots);
            for (up.rects) |r| {
                for (r.y0..r.y1) |y| @memcpy(self.bufs[(y * S + r.x0) * 4 .. (y * S + r.x1) * 4], fb.pixels[(y * S + r.x0) * 4 .. (y * S + r.x1) * 4]);
            }
            var full = Framebuffer.initScaled(S, S, self.scale, self.bufs[2 * N ..]);
            rasterizeWithAtlases(&full, next, theme.DARK.bg, null, atlas, null);
            try std.testing.expectEqualSlices(u8, full.pixels, fb.pixels);
            try std.testing.expectEqualSlices(u8, full.pixels, self.bufs[0..N]);
            return up;
        }
        fn fullFrame(self: *@This(), prev: []const instance.Instance, next: []const instance.Instance, atlas: *const image_atlas_mod.ImageAtlas) !void {
            self.diff(prev, next);
            self.damage.markFull(self.logical(), self.logical());
            const up = try self.frame(next, atlas);
            try std.testing.expect(up.rects.len == 1 and std.meta.eql(up.rects[0], PixelRect{ .x0 = 0, .y0 = 0, .x1 = S, .y1 = S }));
        }
        // The tracker still reports the image for direct conversion.
        fn declared(self: *@This()) !usize {
            return (try damagePixelRects(&self.damage, S, S, self.scale, &self.slots)).len;
        }
    };

    for ([_]f32{ 1, 1.25, 1.5, 2, 3 }) |scale| {
        @memset(bufs[0..N], 0);
        grids[0] = spatial_grid.SpatialGrid.init(S, S);
        grids[1] = spatial_grid.SpatialGrid.init(S, S);
        var h: Host = .{ .bufs = bufs, .grid = &grids[0], .scale = scale, .gen = atlases[0].generation };

        // First frame, then the same list, atlas, clear and scale.
        try h.fullFrame(&list, &list, &atlases[0]);
        h.diff(&list, &list);
        try std.testing.expect(h.damage.unknown_atlas_only);
        try std.testing.expect(try h.declared() > 0);
        const idle = try h.frame(&list, &atlases[0]);
        try std.testing.expectEqual(@as(u32, 0), idle.tiles);
        try std.testing.expectEqual(@as(usize, 0), idle.rects.len);
        h.diff(&list, &list);
        try std.testing.expect(!h.damage.unknown_atlas_only);
        try std.testing.expectEqual(@as(usize, 0), (try h.frame(&list, &atlases[0])).rects.len);

        // Explicit damage on top is uploaded with the image.
        try h.fullFrame(&list, &list, &atlases[0]);
        h.diff(&list, &list);
        h.damage.addRect(.{ .x = 0, .y = 16, .w = 2, .h = 2 }, h.logical(), h.logical());
        try std.testing.expect(!h.damage.unknown_atlas_only);
        const extra = try h.frame(&list, &atlases[0]);
        try std.testing.expectEqual(@as(usize, 2), extra.rects.len);
        const row: u32 = @intFromFloat(@floor(16 * scale));
        for (extra.rects) |r| {
            if (r.x0 == 0 and r.y0 <= row and row < r.y1) break;
        } else return error.TestExpectedEqual;

        // A raw full mark still repaints everything.
        h.diff(&list, &list);
        h.damage.full_damage = true;
        try std.testing.expect(RetainedHost.isWhole(try h.frame(&list, &atlases[0])));

        // List A, a full frame of B, then A again.
        try h.fullFrame(&list, &other, &atlases[0]);
        h.diff(&other, &list);
        try std.testing.expect(!h.damage.unknown_atlas_only);
        try std.testing.expect((try h.frame(&list, &atlases[0])).rects.len > 0);

        // Atlas A, a full frame from atlas B with the same generation, then A again.
        try h.fullFrame(&list, &list, &atlases[1]);
        h.diff(&list, &list);
        try std.testing.expect(h.damage.unknown_atlas_only);
        try std.testing.expect((try h.frame(&list, &atlases[0])).tiles > 0);
        try std.testing.expect(try h.declared() > 0);

        // A grid without its own atlas baseline cannot skip the image.
        try h.fullFrame(&list, &list, &atlases[0]);
        h.grid = &grids[1];
        h.diff(&list, &list);
        try std.testing.expect(h.damage.unknown_atlas_only);
        try std.testing.expect((try h.frame(&list, &atlases[0])).rects.len > 0);
    }
}
