//! Reusable, zero-allocation WebAssembly host bridge for Burin applications.
//! Decouples downstream `wasm32-freestanding` apps from the multi-demo showcase (`wasm_api.zig`)
//! and exports compact 128-byte `Instance[]` draw buffers (plus an R8 glyph atlas pointer)
//! for direct WebGL2/WebGPU instanced rendering at HiDPI/4K without a 3.6+ MiB full-screen RGBA buffer,
//! alongside an optional tiled CPU fallback rasterizer.

const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");
const hit_test = @import("hit_test.zig");
const cpu_raster = @import("cpu_raster.zig");

pub const PointerButton = enum(u8) {
    left = 0,
    middle = 1,
    right = 2,
};

/// Parameterized zero-heap WebAssembly bridge holding the frame's `Instance[]` command stream,
/// viewport/HiDPI state, pointer/keyboard input state, hit-tested widget ID, and resolved cursor.
pub fn WasmHostBridge(comptime max_instances: usize) type {
    comptime {
        assert(max_instances >= 16);
    }

    return struct {
        const Self = @This();

        width: u32 = 1280,
        height: u32 = 720,
        scale_factor: f32 = 1.0,
        frame_index: u64 = 0,

        pointer_x: f32 = 0.0,
        pointer_y: f32 = 0.0,
        pointer_down: bool = false,
        pointer_button: u8 = 0,
        scroll_dx: f32 = 0.0,
        scroll_dy: f32 = 0.0,

        last_key_code: u32 = 0,
        key_down: bool = false,
        modifiers: u8 = 0,

        active_cursor: kit.CursorKind = .default,
        hovered_node_id: u32 = 0,
        pressed_node_id: u32 = 0,

        instances: [max_instances]instance.Instance = @splat(.{}),
        instance_count: u32 = 0,

        pub fn reset(self: *Self, width: u32, height: u32, scale_factor: f32) void {
            self.width = @max(1, width);
            self.height = @max(1, height);
            self.scale_factor = if (std.math.isFinite(scale_factor) and scale_factor >= 0.5 and scale_factor <= 4.0) scale_factor else 1.0;
            self.frame_index = 0;
            self.pointer_x = 0.0;
            self.pointer_y = 0.0;
            self.pointer_down = false;
            self.pointer_button = 0;
            self.scroll_dx = 0.0;
            self.scroll_dy = 0.0;
            self.last_key_code = 0;
            self.key_down = false;
            self.modifiers = 0;
            self.active_cursor = .default;
            self.hovered_node_id = 0;
            self.pressed_node_id = 0;
            self.instance_count = 0;
        }

        pub fn setViewport(self: *Self, ga: ?*atlas_mod.GlyphAtlas, width: u32, height: u32, scale_factor: f32) void {
            self.width = @max(1, width);
            self.height = @max(1, height);
            if (std.math.isFinite(scale_factor) and scale_factor >= 0.5 and scale_factor <= 4.0) {
                self.scale_factor = scale_factor;
                if (ga) |a| {
                    a.setScaleFactor(scale_factor) catch {};
                }
            }
        }

        pub fn onPointerMove(self: *Self, x: f32, y: f32) void {
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) return;
            self.pointer_x = x;
            self.pointer_y = y;
            self.hovered_node_id = hit_test.hitTestWidgetId(self.instanceSlice(), x, y) orelse 0;
        }

        pub fn onPointerButton(self: *Self, x: f32, y: f32, button: u8, down: bool) u32 {
            self.onPointerMove(x, y);
            self.pointer_button = button;
            self.pointer_down = down;
            if (down) {
                self.pressed_node_id = self.hovered_node_id;
            }
            return self.hovered_node_id;
        }

        pub fn onWheel(self: *Self, dx: f32, dy: f32) void {
            if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return;
            self.scroll_dx += dx;
            self.scroll_dy += dy;
        }

        pub fn consumeWheel(self: *Self) [2]f32 {
            const out = [2]f32{ self.scroll_dx, self.scroll_dy };
            self.scroll_dx = 0.0;
            self.scroll_dy = 0.0;
            return out;
        }

        pub fn onKey(self: *Self, key_code: u32, down: bool, modifiers: u8) void {
            self.last_key_code = key_code;
            self.key_down = down;
            self.modifiers = modifiers;
        }

        /// Starts a new frame and returns a `kit.DrawBuilder` writing directly into `self.instances`.
        pub fn beginFrame(self: *Self, tokens: *const theme.ThemeTokens, ga: *atlas_mod.GlyphAtlas) kit.DrawBuilder {
            self.instance_count = 0;
            return kit.DrawBuilder.init(&self.instances, tokens, ga);
        }

        /// Finalizes the frame, updates cursor & hit-test state at `(pointer_x, pointer_y)`,
        /// and increments `frame_index`.
        pub fn endFrame(self: *Self, ui: *const kit.DrawBuilder) void {
            self.instance_count = ui.len;
            self.active_cursor = ui.resolveCursor(self.pointer_x, self.pointer_y);
            self.hovered_node_id = hit_test.hitTestWidgetId(self.instanceSlice(), self.pointer_x, self.pointer_y) orelse 0;
            self.frame_index += 1;
        }

        pub fn instanceSlice(self: *const Self) []const instance.Instance {
            return self.instances[0..self.instance_count];
        }

        /// Pointer to the packed 128-byte `Instance[]` array in WASM linear memory for WebGL2/WebGPU upload.
        pub fn instancePtr(self: *const Self) [*]const instance.Instance {
            return &self.instances;
        }

        /// Raw byte pointer to the `Instance[]` command stream (`instanceByteLen()` bytes).
        pub fn instanceBytesPtr(self: *const Self) [*]const u8 {
            return @ptrCast(&self.instances);
        }

        pub fn instanceCount(self: *const Self) u32 {
            return self.instance_count;
        }

        pub fn instanceByteLen(self: *const Self) usize {
            return @as(usize, self.instance_count) * @sizeOf(instance.Instance);
        }

        /// Rasterizes a small `(tile_w x tile_h)` viewport tile on the CPU into `out_rgba`
        /// so software fallback hosts can render arbitrary 4K/HiDPI viewports in bounded tile memory
        /// (e.g., `256x256x4 = 256 KiB`) instead of allocating a 3.6+ MiB full-screen static buffer.
        pub fn rasterizeTileRgba(
            self: *const Self,
            ga: *const atlas_mod.GlyphAtlas,
            clear_color: theme.Color,
            tile_x: u32,
            tile_y: u32,
            tile_w: u32,
            tile_h: u32,
            out_rgba: []u8,
        ) error{TileBufferTooSmall}!void {
            if (tile_w == 0 or tile_h == 0) return;
            if (tile_w > cpu_raster.MAX_FB_DIM or tile_h > cpu_raster.MAX_FB_DIM) return error.TileBufferTooSmall;
            const px_count = std.math.mul(usize, @as(usize, tile_w), @as(usize, tile_h)) catch return error.TileBufferTooSmall;
            const needed = std.math.mul(usize, px_count, 4) catch return error.TileBufferTooSmall;
            if (out_rgba.len < needed) return error.TileBufferTooSmall;

            // Translate instances into tile-local coordinates on the stack in chunks of 64.
            var fb = cpu_raster.Framebuffer.init(tile_w, tile_h, out_rgba[0..needed]);
            fb.clear(clear_color);

            const tx_f: f32 = @floatFromInt(tile_x);
            const ty_f: f32 = @floatFromInt(tile_y);
            const tw_f: f32 = @floatFromInt(tile_w);
            const th_f: f32 = @floatFromInt(tile_h);

            var local_batch: [64]instance.Instance = undefined;
            var batch_len: usize = 0;

            for (self.instanceSlice()) |inst| {
                var shifted = cpu_raster.scaleInstanceForFb(&inst, self.scale_factor);
                const k = std.enums.fromInt(instance.Kind, shifted.kind) orelse continue;
                switch (k) {
                    .rect, .glyph, .backdrop_blur, .glow => {
                        shifted.rect[0] -= tx_f;
                        shifted.rect[1] -= ty_f;
                        const pad = shifted.shadow_blur * 2.5 + @max(@abs(shifted.shadow_offset_x), @abs(shifted.shadow_offset_y)) + shifted.border_width + 4.0;
                        if (shifted.rect[0] + shifted.rect[2] + pad < 0.0 or
                            shifted.rect[1] + shifted.rect[3] + pad < 0.0 or
                            shifted.rect[0] - pad > tw_f or
                            shifted.rect[1] - pad > th_f)
                        {
                            continue;
                        }
                    },
                    .segment => {
                        shifted.rect[0] -= tx_f;
                        shifted.rect[1] -= ty_f;
                        shifted.rect[2] -= tx_f;
                        shifted.rect[3] -= ty_f;
                    },
                    .arc => {
                        shifted.rect[0] -= tx_f;
                        shifted.rect[1] -= ty_f;
                    },
                }
                if (shifted.clipEnabled()) {
                    shifted.clip_rect[0] -= tx_f;
                    shifted.clip_rect[1] -= ty_f;
                }
                local_batch[batch_len] = shifted;
                batch_len += 1;
                if (batch_len == local_batch.len) {
                    cpu_raster.rasterizeOverlayWithAtlas(&fb, local_batch[0..batch_len], ga, null);
                    batch_len = 0;
                }
            }
            if (batch_len > 0) {
                cpu_raster.rasterizeOverlayWithAtlas(&fb, local_batch[0..batch_len], ga, null);
            }
        }
    };
}

test "wasm_bridge exports compact Instance[] stream, resolves hit-testing/cursors, and rasterizes tiles without full-screen RGBA buffer" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var bridge: WasmHostBridge(128) = .{};
    bridge.reset(3840, 2160, 2.0);
    bridge.setViewport(ga, 3840, 2160, 2.0);
    try std.testing.expectEqual(@as(f32, 2.0), ga.scale_factor);

    const dark = theme.resolve(true);
    var ui = bridge.beginFrame(dark, ga);
    try ui.card(20, 20, 320, 120, 12, false);
    try ui.button(40, 50, 120, 36, "Deploy", 14, dark.accent, dark.border, dark.text_primary, 8.0, 505);
    bridge.onPointerMove(75.0, 65.0);
    bridge.endFrame(&ui);

    try std.testing.expect(bridge.instanceCount() >= 2);
    try std.testing.expectEqual(@as(usize, bridge.instanceCount()) * 128, bridge.instanceByteLen());
    try std.testing.expectEqual(kit.CursorKind.pointer, bridge.active_cursor);
    try std.testing.expectEqual(@as(u32, 505), bridge.hovered_node_id);
    try std.testing.expectEqual(@as(u32, 505), bridge.onPointerButton(75.0, 65.0, 0, true));

    // At scale_factor = 2.0, logical button (40, 50, 120, 36) maps to physical (80, 100, 240, 72).
    // Render a 64x64 physical tile at (80, 96) using only 16 KiB of pixel memory.
    var tile_rgba: [64 * 64 * 4]u8 = @splat(0);
    try bridge.rasterizeTileRgba(ga, dark.bg, 80, 96, 64, 64, &tile_rgba);
    var non_bg_pixels: u32 = 0;
    const bg_r: u8 = @intFromFloat(@round(dark.bg[0] * 255.0));
    var px: usize = 0;
    while (px < tile_rgba.len) : (px += 4) {
        if (tile_rgba[px] != bg_r) non_bg_pixels += 1;
    }
    try std.testing.expect(non_bg_pixels > 100);
}
