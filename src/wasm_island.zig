//! Self-contained WASM Island Surface (`wasm_island.zig`)
//!
//! Owns the statically-allocated instance stream, `ImageAtlas` + slot table,
//! upload scratch buffer, `WasmHostBridge`, and tiled/full CPU software
//! fallback rasterization for the browser island canvas.
//! `wasm_api.zig` delegates its `burin_wasm_*island*` C-ABI exports here.

const std = @import("std");
const instance = @import("instance.zig");
const cpu_raster = @import("cpu_raster.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const theme = @import("theme.zig");
const wasm_bridge = @import("wasm_bridge.zig");

pub const MAX_INSTANCES: usize = 256;
pub const MAX_IMAGES: usize = 16;
pub const MAX_TILE_DIM: u32 = 256;
pub const MAX_UPLOAD_DIM: u32 = 64;

pub const IslandSurface = struct {
    instances: [MAX_INSTANCES]instance.Instance = undefined,
    instance_count: u32 = 0,
    phase: f32 = 0.0,
    image_atlas: image_atlas_mod.ImageAtlas = undefined,
    image_atlas_ready: bool = false,
    image_entries: [MAX_IMAGES]image_atlas_mod.ImageEntry = undefined,
    image_slot_count: u32 = 0,
    tile_rgba: [MAX_TILE_DIM * MAX_TILE_DIM * 4]u8 = undefined,
    image_upload_scratch: [MAX_UPLOAD_DIM * MAX_UPLOAD_DIM * 4]u8 = @splat(0),
    bridge: wasm_bridge.WasmHostBridge(MAX_INSTANCES) = .{},
    scaled_scratch: [MAX_INSTANCES]instance.Instance = undefined,

    pub fn assertInvariants(self: *const IslandSurface) void {
        std.debug.assert(self.instance_count <= MAX_INSTANCES);
        std.debug.assert(self.image_slot_count <= MAX_IMAGES);
        std.debug.assert(std.math.isFinite(self.phase));
        if (!self.image_atlas_ready) {
            std.debug.assert(self.image_slot_count == 0);
        }
        for (self.image_entries[0..self.image_slot_count]) |entry| {
            std.debug.assert(entry.occupied);
            std.debug.assert(entry.w > 0);
            std.debug.assert(entry.h > 0);
        }
    }

    pub fn instancesPtr(self: *const IslandSurface) [*]const u8 {
        return @ptrCast(&self.instances);
    }

    pub fn uploadBufPtr(self: *IslandSurface) [*]u8 {
        return &self.image_upload_scratch;
    }

    pub fn uploadBufCap() u32 {
        return MAX_UPLOAD_DIM * MAX_UPLOAD_DIM * 4;
    }

    pub fn tileBufPtr(self: *const IslandSurface) [*]const u8 {
        return &self.tile_rgba;
    }

    pub fn tileBufCap() u32 {
        return MAX_TILE_DIM * MAX_TILE_DIM * 4;
    }

    pub fn resetImageAtlas(self: *IslandSurface) void {
        self.image_atlas.reset();
        self.image_atlas_ready = true;
        self.image_slot_count = 0;
        self.assertInvariants();
    }

    pub fn imageAtlasPtr(self: *IslandSurface) [*]const u8 {
        if (!self.image_atlas_ready) {
            self.image_atlas.reset();
            self.image_atlas_ready = true;
            self.image_slot_count = 0;
        }
        self.assertInvariants();
        return &self.image_atlas.pixels;
    }

    pub fn uploadImageRgba(self: *IslandSurface, width: u32, height: u32, rgba: []const u8) i32 {
        if (width == 0 or height == 0 or width > image_atlas_mod.IMG_ATLAS_W or height > image_atlas_mod.IMG_ATLAS_H) return -1;
        if (self.image_slot_count >= MAX_IMAGES) return -2;
        const px_count = std.math.mul(usize, @as(usize, width), @as(usize, height)) catch return -1;
        const needed = std.math.mul(usize, px_count, 4) catch return -1;
        if (rgba.len < needed) return -3;
        if (!self.image_atlas_ready) {
            self.image_atlas.reset();
            self.image_atlas_ready = true;
            self.image_slot_count = 0;
        }
        const entry = self.image_atlas.uploadRgba(@intCast(width), @intCast(height), rgba[0..needed]) catch return -4;
        const slot = self.image_slot_count;
        self.image_entries[slot] = entry.*;
        self.image_slot_count += 1;
        self.assertInvariants();
        return @intCast(slot);
    }

    pub fn clearInstances(self: *IslandSurface) void {
        self.instance_count = 0;
        self.assertInvariants();
    }

    pub fn addImageQuad(self: *IslandSurface, slot: u32, x: f32, y: f32, w: f32, h: f32, radius: f32) i32 {
        if (!self.image_atlas_ready or slot >= self.image_slot_count) return -1;
        if (self.instance_count >= MAX_INSTANCES) return -2;
        if (!std.math.isFinite(x) or !std.math.isFinite(y) or !std.math.isFinite(w) or !std.math.isFinite(h) or !std.math.isFinite(radius)) return -3;
        if (w <= 0.0 or h <= 0.0) return -3;
        const quad = image_atlas_mod.computeFittedImageQuad(.{ x, y, w, h }, &self.image_entries[slot], .stretch);
        const idx = self.instance_count;
        self.instances[idx] = quad.toInstance(
            @max(0.0, radius),
            .{ 1.0, 1.0, 1.0, 1.0 },
            .{ 0.0, 0.0, 0.0, 0.0 },
            0.0,
            null,
            3000 + idx,
            idx,
        );
        self.instance_count += 1;
        self.assertInvariants();
        return @intCast(self.instance_count);
    }

    pub fn stepDemo(self: *IslandSurface, width: f32, height: f32, dt_ns: u64, full_route: []const u8, hash_bits: u64) u32 {
        const w = if (std.math.isFinite(width) and width > 16.0) width else 640.0;
        const h = if (std.math.isFinite(height) and height > 16.0) height else 360.0;
        const dt_s: f32 = @floatCast(@min(@as(f64, @floatFromInt(dt_ns)) / 1_000_000_000.0, 0.05));
        self.phase = @mod(self.phase + dt_s * 1.8, std.math.pi * 2048.0);

        const route_end = std.mem.indexOfAny(u8, full_route, "?#") orelse full_route.len;
        const route = full_route[0..route_end];
        const is_telemetry = std.mem.eql(u8, route, "/telemetry");
        const is_canvas = std.mem.eql(u8, route, "/canvas");

        var count: u32 = 0;
        const bars: u32 = 24;
        const pad: f32 = 24.0;
        const gap: f32 = 6.0;
        const bar_w = @max(6.0, (w - pad * 2.0 - gap * @as(f32, @floatFromInt(bars - 1))) / @as(f32, @floatFromInt(bars)));

        var i: u32 = 0;
        while (i < bars) : (i += 1) {
            const fi: f32 = @floatFromInt(i);
            const seed_shift: f32 = @floatFromInt((hash_bits >> @intCast(i % 48)) & 0x7);
            const wave = 0.5 + 0.45 * @sin(self.phase + fi * (if (is_telemetry) @as(f32, 0.45) else @as(f32, 0.28)) + seed_shift * 0.25);
            const bar_h = @max(14.0, (h - 96.0) * wave);
            const x = pad + fi * (bar_w + gap);
            const y = h - pad - bar_h;
            const fill: [4]f32 = if (is_canvas)
                .{ 0.20, 0.83, 0.60, 0.92 }
            else if (is_telemetry)
                .{ 0.98, 0.65, 0.24, 0.92 }
            else
                .{ 0.22, 0.74, 0.97, 0.92 };

            self.instances[count] = .{
                .rect = .{ x, y, bar_w, bar_h },
                .radii = .{ 5, 5, 2, 2 },
                .fill_rgba = fill,
                .border_rgba = .{ 1.0, 1.0, 1.0, 0.14 },
                .border_width = 1.0,
                .node_id = 1000 + i,
                .z_order = count,
            };
            count += 1;
        }

        const cx = w * 0.5;
        const cy = h * 0.34;
        var orb: u32 = 0;
        while (orb < 8) : (orb += 1) {
            const ang = self.phase * 0.9 + @as(f32, @floatFromInt(orb)) * (std.math.pi * 2.0 / 8.0);
            const rx = cx + @cos(ang) * (w * 0.26) - 9.0;
            const ry = cy + @sin(ang) * (h * 0.20) - 9.0;
            self.instances[count] = .{
                .rect = .{ rx, ry, 18.0, 18.0 },
                .radii = .{ 9, 9, 9, 9 },
                .fill_rgba = .{ 0.96, 0.98, 1.0, 0.85 },
                .border_rgba = .{ 0.22, 0.74, 0.97, 0.95 },
                .border_width = 2.0,
                .node_id = 2000 + orb,
                .z_order = count,
            };
            count += 1;
        }
        if (self.image_atlas_ready and self.image_slot_count > 0 and count < MAX_INSTANCES) {
            const badge_w: f32 = @min(96.0, w * 0.25);
            const badge_h: f32 = @min(64.0, h * 0.28);
            const badge_x: f32 = (w - badge_w) * 0.5;
            const badge_y: f32 = 20.0;
            const quad = image_atlas_mod.computeFittedImageQuad(.{ badge_x, badge_y, badge_w, badge_h }, &self.image_entries[0], .stretch);
            self.instances[count] = quad.toInstance(
                6.0,
                .{ 1.0, 1.0, 1.0, 1.0 },
                .{ 1.0, 1.0, 1.0, 0.25 },
                1.0,
                null,
                3000,
                count,
            );
            count += 1;
        }
        self.instance_count = count;
        self.assertInvariants();
        return count;
    }

    pub fn rasterizeTileRgba(
        self: *IslandSurface,
        glyph_atlas: *const atlas_mod.GlyphAtlas,
        scale_factor: f32,
        clear_r: f32,
        clear_g: f32,
        clear_b: f32,
        clear_a: f32,
        tile_x: u32,
        tile_y: u32,
        tile_w: u32,
        tile_h: u32,
    ) u32 {
        if (tile_w == 0 or tile_h == 0 or tile_w > MAX_TILE_DIM or tile_h > MAX_TILE_DIM) return 0;
        const needed = @as(usize, tile_w) * @as(usize, tile_h) * 4;
        if (needed > self.tile_rgba.len) return 0;

        const sf = sanitizeScale(scale_factor);
        self.bridge.scale_factor = sf;
        self.bridge.instance_count = self.instance_count;
        if (self.instance_count > 0) {
            @memcpy(self.bridge.instances[0..self.instance_count], self.instances[0..self.instance_count]);
        }
        const clear_color = sanitizeColor(clear_r, clear_g, clear_b, clear_a);
        const ia_ptr: ?*const image_atlas_mod.ImageAtlas = if (self.image_atlas_ready) &self.image_atlas else null;
        self.bridge.rasterizeTileRgbaWithAtlases(glyph_atlas, ia_ptr, clear_color, tile_x, tile_y, tile_w, tile_h, self.tile_rgba[0..needed]) catch return 0;
        self.assertInvariants();
        return @intCast(needed);
    }

    pub fn rasterizeFullRgba(
        self: *IslandSurface,
        glyph_atlas: *const atlas_mod.GlyphAtlas,
        dst_rgba: []u8,
        max_w: u32,
        max_h: u32,
        scale_factor: f32,
        clear_r: f32,
        clear_g: f32,
        clear_b: f32,
        clear_a: f32,
        width: u32,
        height: u32,
    ) u32 {
        if (width == 0 or height == 0 or width > max_w or height > max_h) return 0;
        const needed = @as(usize, width) * @as(usize, height) * 4;
        if (needed > dst_rgba.len) return 0;

        const sf = sanitizeScale(scale_factor);
        var scaled_len: usize = 0;
        for (self.instances[0..self.instance_count]) |inst| {
            if (cpu_raster.tryScaleInstanceForFb(&inst, sf)) |sc| {
                self.scaled_scratch[scaled_len] = sc;
                scaled_len += 1;
            }
        }
        const clear_color = sanitizeColor(clear_r, clear_g, clear_b, clear_a);
        const ia_ptr: ?*const image_atlas_mod.ImageAtlas = if (self.image_atlas_ready) &self.image_atlas else null;
        var fb = cpu_raster.Framebuffer.init(width, height, dst_rgba[0..needed]);
        cpu_raster.rasterizeWithAtlases(&fb, self.scaled_scratch[0..scaled_len], clear_color, glyph_atlas, ia_ptr, null);
        self.assertInvariants();
        return @intCast(needed);
    }
};

fn sanitizeScale(scale_factor: f32) f32 {
    return if (std.math.isFinite(scale_factor) and scale_factor >= 0.5 and scale_factor <= 4.0) scale_factor else 1.0;
}

fn sanitizeColor(r: f32, g: f32, b: f32, a: f32) theme.Color {
    return .{
        if (std.math.isFinite(r)) std.math.clamp(r, 0.0, 1.0) else 0.0,
        if (std.math.isFinite(g)) std.math.clamp(g, 0.0, 1.0) else 0.0,
        if (std.math.isFinite(b)) std.math.clamp(b, 0.0, 1.0) else 0.0,
        if (std.math.isFinite(a)) std.math.clamp(a, 0.0, 1.0) else 1.0,
    };
}

test "wasm_island tiled raster matches full-frame raster for multicolor textured quad" {
    const alloc = std.testing.allocator;
    const surf = try alloc.create(IslandSurface);
    defer alloc.destroy(surf);
    surf.* = .{};

    const glyph_atlas = try alloc.create(atlas_mod.GlyphAtlas);
    defer alloc.destroy(glyph_atlas);
    glyph_atlas.reset();

    var tex: [16 * 16 * 4]u8 = undefined;
    for (0..16) |y| {
        for (0..16) |x| {
            const p = (y * 16 + x) * 4;
            const left = x < 8;
            const top = y < 8;
            if (left and top) {
                tex[p..][0..4].* = .{ 235, 50, 50, 255 };
            } else if (!left and top) {
                tex[p..][0..4].* = .{ 50, 220, 80, 255 };
            } else if (left and !top) {
                tex[p..][0..4].* = .{ 60, 110, 240, 255 };
            } else {
                tex[p..][0..4].* = .{ 240, 210, 45, 255 };
            }
        }
    }

    surf.resetImageAtlas();
    const slot = surf.uploadImageRgba(16, 16, &tex);
    try std.testing.expectEqual(@as(i32, 0), slot);
    surf.clearInstances();
    try std.testing.expectEqual(@as(i32, 1), surf.addImageQuad(0, 32.0, 32.0, 64.0, 64.0, 0.0));

    const full_buf = try alloc.alloc(u8, 128 * 128 * 4);
    defer alloc.free(full_buf);
    const full_bytes = surf.rasterizeFullRgba(glyph_atlas, full_buf, 128, 128, 1.0, 0.04, 0.06, 0.11, 1.0, 128, 128);
    try std.testing.expectEqual(@as(u32, 128 * 128 * 4), full_bytes);

    var ty: u32 = 0;
    while (ty < 128) : (ty += 64) {
        var tx: u32 = 0;
        while (tx < 128) : (tx += 64) {
            const tbytes = surf.rasterizeTileRgba(glyph_atlas, 1.0, 0.04, 0.06, 0.11, 1.0, tx, ty, 64, 64);
            try std.testing.expectEqual(@as(u32, 64 * 64 * 4), tbytes);
            var row: u32 = 0;
            while (row < 64) : (row += 1) {
                const tile_row = surf.tile_rgba[@as(usize, row) * 64 * 4 ..][0 .. 64 * 4];
                const full_off = (@as(usize, ty + row) * 128 + @as(usize, tx)) * 4;
                try std.testing.expectEqualSlices(u8, full_buf[full_off .. full_off + 64 * 4], tile_row);
            }
        }
    }
}

test "wasm_island adversarial state transitions preserve invariants and reject poison inputs" {
    const alloc = std.testing.allocator;
    const surf = try alloc.create(IslandSurface);
    defer alloc.destroy(surf);
    surf.* = .{};

    const glyph_atlas = try alloc.create(atlas_mod.GlyphAtlas);
    defer alloc.destroy(glyph_atlas);
    glyph_atlas.reset();

    // Hostile calls before atlas init
    const zero32: [32]u8 = @splat(0);
    const zero12: [12]u8 = @splat(0);
    try std.testing.expectEqual(@as(i32, -1), surf.addImageQuad(0, 0, 0, 16, 16, 0));
    try std.testing.expectEqual(@as(i32, -1), surf.uploadImageRgba(0, 8, &zero32));
    try std.testing.expectEqual(@as(i32, -3), surf.uploadImageRgba(4, 4, &zero12));
    try std.testing.expectEqual(@as(u32, 0), surf.rasterizeTileRgba(glyph_atlas, 1.0, 0, 0, 0, 1, 0, 0, 0, 16));
    try std.testing.expectEqual(@as(u32, 0), surf.rasterizeTileRgba(glyph_atlas, 1.0, 0, 0, 0, 1, 0, 0, MAX_TILE_DIM + 1, 16));

    // Seeded adversarial fuzz loop over lifecycle, poison floats, and tile raster
    var prng = std.Random.DefaultPrng.init(0xB071_151A_AD01);
    const rng = prng.random();
    var px: [4 * 4 * 4]u8 = @splat(200);
    const full_buf = try alloc.alloc(u8, 64 * 64 * 4);
    defer alloc.free(full_buf);

    for (0..120) |step| {
        switch (rng.uintLessThan(u8, 7)) {
            0 => surf.resetImageAtlas(),
            1 => {
                const rc = surf.uploadImageRgba(4, 4, &px);
                if (surf.image_slot_count > MAX_IMAGES) return error.TestUnexpectedResult;
                _ = rc;
            },
            2 => surf.clearInstances(),
            3 => {
                const poison = (step % 5 == 0);
                const w: f32 = if (poison) std.math.nan(f32) else 24.0;
                const rc = surf.addImageQuad(rng.uintLessThan(u32, MAX_IMAGES + 2), 4.0, 4.0, w, 24.0, -3.0);
                if (poison) try std.testing.expect(rc < 0);
            },
            4 => {
                const routes = [_][]const u8{ "/overview", "/telemetry?x=1", "/canvas#top" };
                const n = surf.stepDemo(if (step % 3 == 0) std.math.inf(f32) else 320.0, 200.0, 16_666_667, routes[step % routes.len], step);
                try std.testing.expect(n >= 32 and n <= MAX_INSTANCES);
            },
            5 => {
                const bytes = surf.rasterizeTileRgba(glyph_atlas, if (step % 4 == 0) std.math.nan(f32) else 1.5, 0.1, 0.2, 0.3, 1.0, 0, 0, 32, 32);
                try std.testing.expectEqual(@as(u32, 32 * 32 * 4), bytes);
            },
            6 => {
                const bytes = surf.rasterizeFullRgba(glyph_atlas, full_buf, 64, 64, 1.0, 0.1, 0.2, 0.3, 1.0, 64, 64);
                try std.testing.expectEqual(@as(u32, 64 * 64 * 4), bytes);
            },
            else => unreachable,
        }
        surf.assertInvariants();
    }
}
