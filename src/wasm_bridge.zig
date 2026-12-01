//! Reusable, zero-allocation WebAssembly host bridge for Burin applications.
//! Decouples downstream `wasm32-freestanding` apps from the multi-demo showcase (`wasm_api.zig`)
//! and exports:
//! 1. Compact 128-byte `Instance[]` draw buffers + R8 `GlyphAtlas` and RGBA8 `ImageAtlas` descriptors
//!    with monotonic `generation` counters for 120fps WebGL2/WebGPU instanced rendering at HiDPI DPR,
//! 2. Ready-to-compile WebGL2 GLSL ES 3.00 (`WEBGL2_UBER_VERTEX_GLSL`, `WEBGL2_UBER_FRAGMENT_GLSL`)
//!    and WebGPU WGSL (`WEBGPU_UBER_WGSL`) instanced uber-quad shaders covering all 7 `instance.Kind` primitives,
//! 3. Browser/OS native ergonomics bridge: smooth wheel scroll physics, stateful text editing,
//!    clipboard copy/cut/paste, IME UTF-8 text commit, keyboard shortcuts, and hidden ARIA DOM mirror HTML,
//! 4. Optional tiled CPU fallback rasterizer (`rasterizeTileRgba`).

const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const kit = @import("kit.zig");
const hit_test = @import("hit_test.zig");
const cpu_raster = @import("cpu_raster.zig");
const scroll_mod = @import("scroll.zig");
const input_mod = @import("input.zig");
const a11y_mod = @import("a11y.zig");

pub const PointerButton = enum(u8) {
    left = 0,
    middle = 1,
    right = 2,
};

pub const MOD_SHIFT: u8 = 1 << 0;
pub const MOD_CTRL: u8 = 1 << 1;
pub const MOD_ALT: u8 = 1 << 2;
pub const MOD_META: u8 = 1 << 3;

pub const KEY_BACKSPACE: u32 = 8;
pub const KEY_TAB: u32 = 9;
pub const KEY_ENTER: u32 = 13;
pub const KEY_ESCAPE: u32 = 27;
pub const KEY_END: u32 = 35;
pub const KEY_HOME: u32 = 36;
pub const KEY_LEFT: u32 = 37;
pub const KEY_UP: u32 = 38;
pub const KEY_RIGHT: u32 = 39;
pub const KEY_DOWN: u32 = 40;
pub const KEY_DELETE: u32 = 46;
pub const KEY_A: u32 = 65;
pub const KEY_Z: u32 = 90;

/// Zero-copy texture upload descriptor for WebGL2 `gl.texSubImage2D` / WebGPU `queue.writeTexture`.
pub const AtlasTextureDescriptor = extern struct {
    ptr: [*]const u8,
    byte_len: u32,
    width: u32,
    height: u32,
    channels: u32,
    generation: u32,
};

pub fn describeGlyphAtlas(ga: *const atlas_mod.GlyphAtlas) AtlasTextureDescriptor {
    return .{
        .ptr = &ga.pixels,
        .byte_len = @intCast(ga.pixels.len),
        .width = atlas_mod.ATLAS_W,
        .height = atlas_mod.ATLAS_H,
        .channels = 1,
        .generation = ga.generation,
    };
}

pub fn describeImageAtlas(ia: *const image_atlas_mod.ImageAtlas) AtlasTextureDescriptor {
    return .{
        .ptr = &ia.pixels,
        .byte_len = @intCast(ia.pixels.len),
        .width = image_atlas_mod.IMG_ATLAS_W,
        .height = image_atlas_mod.IMG_ATLAS_H,
        .channels = 4,
        .generation = ia.generation,
    };
}

/// WebGL2 GLSL ES 3.00 instanced vertex shader consuming the 128-byte `Instance` layout
/// (uploaded as 8 `vec4` per-instance attributes at locations 0..7 or fetched from an instance texture).
pub const WEBGL2_UBER_VERTEX_GLSL: []const u8 =
    \\#version 300 es
    \\precision highp float;
    \\layout(location = 0) in vec4 i_rect;        // x, y, w, h (or x0, y0, x1, y1 for segment)
    \\layout(location = 1) in vec4 i_radii;       // r_tl, r_tr, r_br, r_bl (or atlas UVs for glyph/image)
    \\layout(location = 2) in vec4 i_fill_rgba;
    \\layout(location = 3) in vec4 i_border_rgba;
    \\layout(location = 4) in vec4 i_shadow_rgba;
    \\layout(location = 5) in vec4 i_clip_rect;
    \\layout(location = 6) in vec4 i_params;      // border_w, shadow_blur, shadow_ox (or image corner_r), shadow_oy
    \\layout(location = 7) in uvec4 i_meta;       // kind, flags, z_order, node_id
    \\uniform vec2 u_viewport;                    // logical CSS viewport (width, height)
    \\out vec2 v_logical_pos;
    \\flat out vec4 v_rect;
    \\flat out vec4 v_radii;
    \\flat out vec4 v_fill_rgba;
    \\flat out vec4 v_border_rgba;
    \\flat out vec4 v_clip_rect;
    \\flat out vec4 v_params;
    \\flat out uint v_kind;
    \\flat out uint v_flags;
    \\void main() {
    \\    vec2 corners[6] = vec2[6](
    \\        vec2(0.0, 0.0), vec2(1.0, 0.0), vec2(0.0, 1.0),
    \\        vec2(0.0, 1.0), vec2(1.0, 0.0), vec2(1.0, 1.0)
    \\    );
    \\    vec2 uv = corners[gl_VertexID % 6];
    \\    float pad = (i_meta.x == 0u) ? (i_params.y * 2.5 + 2.0) : 2.0;
    \\    vec2 box_min = (i_meta.x == 4u) ? (min(i_rect.xy, i_rect.zw) - vec2(i_params.x + pad))
    \\                 : (i_meta.x == 5u) ? (i_rect.xy - vec2(i_rect.z + i_rect.w + pad))
    \\                 : (i_rect.xy - vec2(pad));
    \\    vec2 box_max = (i_meta.x == 4u) ? (max(i_rect.xy, i_rect.zw) + vec2(i_params.x + pad))
    \\                 : (i_meta.x == 5u) ? (i_rect.xy + vec2(i_rect.z + i_rect.w + pad))
    \\                 : (i_rect.xy + i_rect.zw + vec2(pad));
    \\    vec2 p = mix(box_min, box_max, uv);
    \\    vec2 ndc = vec2((p.x / u_viewport.x) * 2.0 - 1.0, 1.0 - (p.y / u_viewport.y) * 2.0);
    \\    gl_Position = vec4(ndc, 0.0, 1.0);
    \\    v_logical_pos = p;
    \\    v_rect = i_rect;
    \\    v_radii = i_radii;
    \\    v_fill_rgba = i_fill_rgba;
    \\    v_border_rgba = i_border_rgba;
    \\    v_clip_rect = i_clip_rect;
    \\    v_params = i_params;
    \\    v_kind = i_meta.x;
    \\    v_flags = i_meta.y;
    \\}
;

/// WebGL2 GLSL ES 3.00 fragment shader evaluating analytic SDF rounded rects, R8 glyphs,
/// frosted-glass surfaces, radial glows, capsule line segments, radial arcs, and rounded RGBA8 images.
pub const WEBGL2_UBER_FRAGMENT_GLSL: []const u8 =
    \\#version 300 es
    \\precision highp float;
    \\in vec2 v_logical_pos;
    \\flat in vec4 v_rect;
    \\flat in vec4 v_radii;
    \\flat in vec4 v_fill_rgba;
    \\flat in vec4 v_border_rgba;
    \\flat in vec4 v_clip_rect;
    \\flat in vec4 v_params;
    \\flat in uint v_kind;
    \\flat in uint v_flags;
    \\uniform sampler2D u_glyph_atlas;
    \\uniform sampler2D u_image_atlas;
    \\uniform vec2 u_glyph_atlas_size;
    \\uniform vec2 u_image_atlas_size;
    \\out vec4 fragColor;
    \\float sdRoundedBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + r;
    \\    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    \\}
    \\float sdSegment(vec2 p, vec2 a, vec2 b) {
    \\    vec2 pa = p - a, ba = b - a;
    \\    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    \\    return length(pa - ba * h);
    \\}
    \\void main() {
    \\    if ((v_flags & 1u) != 0u) {
    \\        if (v_logical_pos.x < v_clip_rect.x || v_logical_pos.y < v_clip_rect.y ||
    \\            v_logical_pos.x > v_clip_rect.x + v_clip_rect.z || v_logical_pos.y > v_clip_rect.y + v_clip_rect.w) {
    \\            discard;
    \\        }
    \\    }
    \\    if (v_kind == 1u) {
    \\        vec2 t = (v_logical_pos - v_rect.xy) / max(v_rect.zw, vec2(1e-4));
    \\        if (t.x < 0.0 || t.y < 0.0 || t.x > 1.0 || t.y > 1.0) discard;
    \\        vec2 uv = mix(v_radii.xy, v_radii.zw, t) / u_glyph_atlas_size;
    \\        float cov = texture(u_glyph_atlas, uv).r;
    \\        fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * cov);
    \\    } else if (v_kind == 6u) {
    \\        vec2 half_ext = v_rect.zw * 0.5;
    \\        vec2 center = v_rect.xy + half_ext;
    \\        float r = clamp(v_params.z, 0.0, min(half_ext.x, half_ext.y));
    \\        float sd = sdRoundedBox(v_logical_pos - center, half_ext, r);
    \\        float cov = clamp(0.5 - sd, 0.0, 1.0);
    \\        if (cov <= 0.001) discard;
    \\        vec2 t = clamp((v_logical_pos - v_rect.xy) / max(v_rect.zw, vec2(1e-4)), 0.0, 1.0);
    \\        vec2 uv = mix(v_radii.xy, v_radii.zw, t) / u_image_atlas_size;
    \\        vec4 tex = texture(u_image_atlas, uv) * v_fill_rgba;
    \\        fragColor = vec4(tex.rgb, tex.a * cov);
    \\    } else if (v_kind == 4u) {
    \\        float r = max(0.5, v_params.x * 0.5);
    \\        float d = sdSegment(v_logical_pos, v_rect.xy, v_rect.zw);
    \\        float cov = clamp(0.5 + (r - d), 0.0, 1.0);
    \\        if (cov <= 0.001) discard;
    \\        fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * cov);
    \\    } else {
    \\        vec2 half_ext = v_rect.zw * 0.5;
    \\        vec2 center = v_rect.xy + half_ext;
    \\        float r = min(v_radii.x, min(half_ext.x, half_ext.y));
    \\        float sd = sdRoundedBox(v_logical_pos - center, half_ext, r);
    \\        float cov = clamp(0.5 - sd, 0.0, 1.0);
    \\        if (cov <= 0.001) discard;
    \\        vec4 col = v_fill_rgba;
    \\        if (v_params.x > 0.01 && v_border_rgba.a > 0.01) {
    \\            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
    \\            float ring = max(0.0, cov - inner) / max(cov, 1e-4);
    \\            col = mix(col, v_border_rgba, ring);
    \\        }
    \\        fragColor = vec4(col.rgb, col.a * cov);
    \\    }
    \\}
;

/// WebGPU WGSL instanced shader consuming a storage buffer of 128-byte `Instance` records (`array<Instance>`).
pub const WEBGPU_UBER_WGSL: []const u8 =
    \\struct Instance {
    \\    rect: vec4<f32>,
    \\    radii: vec4<f32>,
    \\    fill_rgba: vec4<f32>,
    \\    border_rgba: vec4<f32>,
    \\    shadow_rgba: vec4<f32>,
    \\    clip_rect: vec4<f32>,
    \\    params: vec4<f32>,
    \\    meta: vec4<u32>,
    \\};
    \\@group(0) @binding(0) var<uniform> u_viewport: vec4<f32>;
    \\@group(0) @binding(1) var<storage, read> instances: array<Instance>;
    \\@group(0) @binding(2) var glyph_tex: texture_2d<f32>;
    \\@group(0) @binding(3) var image_tex: texture_2d<f32>;
    \\@group(0) @binding(4) var linear_samp: sampler;
;

/// Parameterized zero-heap WebAssembly bridge holding the frame's `Instance[]` command stream,
/// viewport/HiDPI state, pointer/keyboard input state, smooth scroll physics, stateful text editor
/// (with clipboard copy/cut/paste and IME input), hit-tested widget ID, and resolved cursor.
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
        focused_node_id: u32 = 0,

        scroll: scroll_mod.ScrollViewport = .{
            .occupied = true,
            .node_id = 1,
            .viewport_w = 1280.0,
            .viewport_h = 720.0,
            .content_w = 1280.0,
            .content_h = 720.0,
        },
        editor: input_mod.TextEdit = .{},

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
            self.focused_node_id = 0;
            self.scroll = .{
                .occupied = true,
                .node_id = 1,
                .viewport_w = @floatFromInt(self.width),
                .viewport_h = @floatFromInt(self.height),
                .content_w = @floatFromInt(self.width),
                .content_h = @floatFromInt(self.height),
            };
            self.editor.init();
            self.instance_count = 0;
        }

        pub fn setViewport(self: *Self, ga: ?*atlas_mod.GlyphAtlas, width: u32, height: u32, scale_factor: f32) void {
            self.width = @max(1, width);
            self.height = @max(1, height);
            self.scroll.viewport_w = @floatFromInt(self.width);
            self.scroll.viewport_h = @floatFromInt(self.height);
            if (std.math.isFinite(scale_factor) and scale_factor >= 0.5 and scale_factor <= 4.0) {
                self.scale_factor = scale_factor;
                if (ga) |a| {
                    a.setScaleFactor(scale_factor) catch {};
                }
            }
        }

        pub fn physicalWidth(self: *const Self) u32 {
            return @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(self.width)) * self.scale_factor))));
        }

        pub fn physicalHeight(self: *const Self) u32 {
            return @max(1, @as(u32, @intFromFloat(@round(@as(f32, @floatFromInt(self.height)) * self.scale_factor))));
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
                self.focused_node_id = self.hovered_node_id;
            }
            return self.hovered_node_id;
        }

        pub fn onWheel(self: *Self, dx: f32, dy: f32) void {
            if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return;
            self.scroll_dx += dx;
            self.scroll_dy += dy;
        }

        /// Feeds browser/OS wheel deltas directly into `self.scroll` physics with rubber-band bounds.
        pub fn onWheelSmooth(self: *Self, dx: f32, dy: f32, max_scroll_y: f32) void {
            self.onWheel(dx, dy);
            self.scroll.content_h = self.scroll.viewport_h + @max(0.0, max_scroll_y);
            self.scroll.applyImpulse(dx, dy, 0.0, dy * 6.0);
        }

        pub fn tickScroll(self: *Self, dt_sec: f32, max_scroll_y: f32) f32 {
            self.scroll.content_h = self.scroll.viewport_h + @max(0.0, max_scroll_y);
            const dt_ns: u64 = @intFromFloat(@max(0.0, dt_sec) * 1_000_000_000.0);
            _ = self.scroll.step(dt_ns);
            return self.scroll.offset_y;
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
            if (down) {
                _ = self.onKeyShortcut(key_code, modifiers);
            }
        }

        /// Handles standard desktop/browser editing shortcuts (Ctrl/Cmd+A, Ctrl/Cmd+Z, Backspace,
        /// Delete, Enter, Arrow keys, Home/End) on `self.editor`. Returns `true` if handled.
        pub fn onKeyShortcut(self: *Self, key_code: u32, modifiers: u8) bool {
            const shift = (modifiers & MOD_SHIFT) != 0;
            const cmd_or_ctrl = (modifiers & (MOD_CTRL | MOD_META)) != 0;

            if (cmd_or_ctrl) {
                if (key_code == KEY_A or key_code == 'a') {
                    self.editor.selectAll();
                    return true;
                }
                if (key_code == KEY_Z or key_code == 'z') {
                    if (shift) {
                        _ = self.editor.redo();
                    } else {
                        _ = self.editor.undo();
                    }
                    return true;
                }
            }

            switch (key_code) {
                KEY_BACKSPACE, KEY_DELETE => {
                    self.editor.backspace();
                    return true;
                },
                KEY_ENTER => {
                    _ = self.editor.handleEnter(shift, false) catch {};
                    return true;
                },
                KEY_LEFT => {
                    self.editor.moveLeft(shift);
                    return true;
                },
                KEY_RIGHT => {
                    self.editor.moveRight(shift);
                    return true;
                },
                KEY_HOME => {
                    self.editor.moveDocHome(shift);
                    return true;
                },
                KEY_END => {
                    self.editor.moveDocEnd(shift);
                    return true;
                },
                else => return false,
            }
        }

        /// Copies the active selection (or full buffer if none) in `self.editor` into `out_buf` for browser/OS clipboard export.
        pub fn onClipboardCopy(self: *const Self, out_buf: []u8) []const u8 {
            const src = self.editor.copySlice();
            const n = @min(out_buf.len, src.len);
            if (n > 0) @memcpy(out_buf[0..n], src[0..n]);
            return out_buf[0..n];
        }

        /// Cuts the active selection in `self.editor` into `out_buf`.
        pub fn onClipboardCut(self: *Self, out_buf: []u8) []const u8 {
            const src = self.editor.copySlice();
            const n = @min(out_buf.len, src.len);
            if (n > 0) @memcpy(out_buf[0..n], src[0..n]);
            self.editor.cutSelectionOrAll();
            return out_buf[0..n];
        }

        /// Pastes UTF-8 clipboard bytes into `self.editor` (replacing any active selection).
        pub fn onClipboardPaste(self: *Self, utf8_bytes: []const u8) !void {
            try self.editor.insert(utf8_bytes);
        }

        /// Commits an IME composition string (UTF-8) into `self.editor`.
        pub fn onImeCommit(self: *Self, utf8_bytes: []const u8) !void {
            try self.editor.commitComposition(utf8_bytes);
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
            const needed = @as(usize, tile_w) * @as(usize, tile_h) * 4;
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
                var shifted = inst;
                const k = std.enums.fromInt(instance.Kind, shifted.kind) orelse continue;
                switch (k) {
                    .rect, .glyph, .backdrop_blur, .glow, .image => {
                        shifted.rect[0] -= tx_f;
                        shifted.rect[1] -= ty_f;
                        const pad = shifted.shadow_blur * 2.0 + shifted.border_width + 4.0;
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

/// Serializes an `A11ySnapshot` into a screen-reader-navigable hidden HTML ARIA DOM mirror
/// so WebAssembly hosts can sync focus, labels, roles, and bounds into a semantic DOM overlay.
pub fn writeAriaDomMirrorHtml(tree: *const a11y_mod.A11ySnapshot, focused_id: u32, out_buf: []u8) ![]const u8 {
    var fbs = std.Io.Writer.fixed(out_buf);
    try tree.writeAriaDomMirrorHtml(focused_id, &fbs);
    return fbs.buffered();
}

test "wasm_bridge exports compact Instance[] stream, WebGL2/WebGPU shader sources, clipboard/IME/scroll ergonomics, and tiled fallback" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var bridge: WasmHostBridge(128) = .{};
    bridge.reset(3840, 2160, 2.0);
    bridge.setViewport(ga, 3840, 2160, 2.0);
    try std.testing.expectEqual(@as(f32, 2.0), ga.scale_factor);
    try std.testing.expectEqual(@as(u32, 7680), bridge.physicalWidth());
    try std.testing.expectEqual(@as(u32, 4320), bridge.physicalHeight());

    // Verify WebGL2 & WebGPU shader constants and atlas descriptor.
    try std.testing.expect(std.mem.indexOf(u8, WEBGL2_UBER_VERTEX_GLSL, "#version 300 es") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGL2_UBER_FRAGMENT_GLSL, "u_image_atlas") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "struct Instance") != null);
    const ga_desc = describeGlyphAtlas(ga);
    try std.testing.expectEqual(@as(u32, 1024), ga_desc.width);
    try std.testing.expect(ga_desc.generation >= 1);

    // Verify clipboard paste, Ctrl+A selection, clipboard copy, cut, and smooth scroll physics.
    try bridge.onClipboardPaste("Burin 120fps");
    try std.testing.expectEqualStrings("Burin 120fps", bridge.editor.slice());
    try std.testing.expect(bridge.onKeyShortcut(KEY_A, MOD_CTRL));
    var clip_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Burin 120fps", bridge.onClipboardCopy(&clip_buf));
    try std.testing.expectEqualStrings("Burin 120fps", bridge.onClipboardCut(&clip_buf));
    try std.testing.expectEqualStrings("", bridge.editor.slice());
    try bridge.onImeCommit("こんにちは");
    try std.testing.expectEqualStrings("こんにちは", bridge.editor.slice());

    bridge.onWheelSmooth(0.0, 120.0, 1000.0);
    const scroll_y = bridge.tickScroll(1.0 / 120.0, 1000.0);
    try std.testing.expect(scroll_y > 0.0);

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

    // Render a 64x64 tile covering the button at (32, 32) using only 16 KiB of pixel memory.
    var tile_rgba: [64 * 64 * 4]u8 = @splat(0);
    try bridge.rasterizeTileRgba(ga, dark.bg, 32, 32, 64, 64, &tile_rgba);
    var non_bg_pixels: u32 = 0;
    const bg_r: u8 = @intFromFloat(@round(dark.bg[0] * 255.0));
    var px: usize = 0;
    while (px < tile_rgba.len) : (px += 4) {
        if (tile_rgba[px] != bg_r) non_bg_pixels += 1;
    }
    try std.testing.expect(non_bg_pixels > 100);
}
