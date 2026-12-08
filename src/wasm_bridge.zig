//! Reusable WebAssembly / Browser Host Bridge (`wasm_bridge.zig`)
//!
//! Provides a parameterized, zero-allocation bridge that downstream Zig applications targeting
//! `wasm32-freestanding` can embed to drive WebGL2 / WebGPU canvases and HTML ARIA DOM mirrors
//! without writing custom pointer-offset glue or duplicating shader strings:
//!
//!   1. **Compact 128-byte `Instance[]` Stream**: Exposes direct pointer + byte length accessors
//!      for zero-copy upload to WebGL2 `gl.bufferSubData` or WebGPU `queue.writeBuffer`.
//!   2. **Zero-Copy Atlas Descriptors**: `AtlasTextureDescriptor` with pointer, dimensions, channels,
//!      and `generation` counter so JS hosts only call `gl.texSubImage2D` / `queue.writeTexture`
//!      when glyph or image atlases mutate.
//!   3. **Canonical WebGL2 & WebGPU Uber-Shaders**: `WEBGL2_UBER_VERTEX_GLSL`,
//!      `WEBGL2_UBER_FRAGMENT_GLSL`, and `WEBGPU_UBER_WGSL` matching the 128-byte `Instance` ABI.
//!   4. **Browser Ergonomics (Clipboard, IME, Keyboard Shortcuts, Smooth Wheel, DPI, Cursors)**:
//!      `setViewport(width, height, devicePixelRatio)`, `onPointerMove`, `onPointerButton`,
//!      `onWheelSmooth` (feeding `scroll.zig` momentum/rubber-band physics), `onKeyShortcut`
//!      (routing `Ctrl/Cmd+A/C/V/X/Z` and navigation keys into `input.zig` `TextEdit`),
//!      `onClipboardPaste`, `onClipboardCopy`, `onClipboardCut`, `onImeCommit`, and semantic
//!      CSS cursor resolution (`default`, `pointer`, `text`, `grab`, `ew-resize`, `ns-resize`, `crosshair`).
//!   5. **Tiled CPU Software Fallback**: `rasterizeTileRgba` renders arbitrary viewport regions
//!      in bounded tile memory (e.g. `256x256x4 = 256 KiB`) when WebGL2/WebGPU is unavailable,
//!      avoiding multi-megabyte full-screen static buffers at 4K/HiDPI resolutions.

const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const theme = @import("theme.zig");
const kit = @import("kit.zig");
const hit_test = @import("hit_test.zig");
const cpu_raster = @import("cpu_raster.zig");
const a11y_mod = @import("a11y.zig");
const input_mod = @import("input.zig");
const scroll_mod = @import("scroll.zig");
const layout_mod = @import("layout.zig");
const dom_patch = @import("etch_dom_patch.zig");
const shader_gen = @import("shader_gen.zig");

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
pub const KEY_C: u32 = 67;
pub const KEY_V: u32 = 86;
pub const KEY_X: u32 = 88;
pub const KEY_Z: u32 = 90;

/// Maximum UTF-8 byte length carried inline inside a 128-byte `protocol.Command.upsert_node` frame.
pub const MAX_COMMAND_INLINE_LABEL: usize = 7;

/// Maximum UTF-8 byte length carried inside a 128-byte `etch_dom_patch.DomPatch` record (`text[92]`).
/// When labels, routes, or text inputs exceed 7 bytes, push or update via `WasmDomBridge` / `DomPatch`.
pub const MAX_DOM_PATCH_TEXT: usize = dom_patch.MAX_PATCH_TEXT;

/// Outcome of `WasmDomBridge.pushRoute` / `replaceRoute`, distinguishing invalid route paths
/// from routes retained across ring overflow compaction (`queued_with_resync`).
pub const RouteEnqueueStatus = enum(u8) {
    invalid_route = 0,
    queued = 1,
    queued_with_resync = 2,

    pub fn isQueued(self: RouteEnqueueStatus) bool {
        return self != .invalid_route;
    }
};

fn trimIncompleteUtf8Tail(src: []const u8) []const u8 {
    var end: usize = src.len;
    while (end > 0) {
        var lead: usize = end - 1;
        while (lead > 0 and (src[lead] & 0xC0) == 0x80) : (lead -= 1) {}
        const b = src[lead];
        if ((b & 0x80) == 0) {
            if (lead + 1 < end) {
                end = lead + 1;
                continue;
            }
            return src[0..end];
        }
        const expected_len = std.unicode.utf8ByteSequenceLength(b) catch {
            end = lead;
            continue;
        };
        const actual_len = end - lead;
        if (actual_len < expected_len) {
            end = lead;
            continue;
        }
        if (std.unicode.utf8Decode(src[lead .. lead + expected_len])) |_| {
            if (actual_len > expected_len) {
                end = lead + expected_len;
                continue;
            }
            return src[0..end];
        } else |_| {
            end = lead;
            continue;
        }
    }
    return src[0..0];
}

fn isBareResyncPatch(p: *const dom_patch.DomPatch) bool {
    return p.op == @backingInt(dom_patch.PatchOp.resync) and
        (p.flags & (dom_patch.DomPatch.FLAG_RESYNC_BEGIN | dom_patch.DomPatch.FLAG_RESYNC_END)) == 0;
}

fn isRoutePatch(p: *const dom_patch.DomPatch) bool {
    return p.op == @backingInt(dom_patch.PatchOp.push_route) or
        p.op == @backingInt(dom_patch.PatchOp.replace_route);
}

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
pub const WEBGL2_UBER_VERTEX_GLSL: []const u8 = shader_gen.comptimeEmit(.webgl2_vertex);

/// WebGL2 GLSL ES 3.00 fragment shader generated from `src/shader_gen.zig`.
pub const WEBGL2_UBER_FRAGMENT_GLSL: []const u8 = shader_gen.comptimeEmit(.webgl2_fragment);

/// WebGPU WGSL instanced shader generated from `src/shader_gen.zig`.
pub const WEBGPU_UBER_WGSL: []const u8 = shader_gen.comptimeEmit(.webgpu_wgsl);

/// Reusable zero-heap DOM patch bridge for downstream `wasm32-freestanding` applications
/// driving `BurinDomHost` (`hosts/web/burin_dom.mjs`).
///
/// ### Wire text capacity guide (`protocol.Command` vs `DomPatch`)
/// - `protocol.Command.upsert_node` packs layout geometry, colors, and style flags into 112 payload bytes,
///   leaving a 7-byte inline `label` field (`MAX_COMMAND_INLINE_LABEL = 7`) for short tags/IDs.
/// - `etch_dom_patch.DomPatch` dedicates 92 bytes (`MAX_DOM_PATCH_TEXT = 92`) to UTF-8 text payloads
///   (truncating safely on UTF-8 code-point boundaries via `etch_dom_patch.utf8SafePrefix`).
/// - Downstream WASM apps with longer button/heading/tab labels, input values, or routes can push
///   92-byte UTF-8 `DomPatch` records directly through `WasmDomBridge` (or drain an `EtchCompositor`'s
///   `dom_patches` ring via `drainFromRing` and follow up with `setText` for full labels).
pub fn WasmDomBridge(comptime patch_capacity: usize) type {
    comptime {
        assert(patch_capacity >= 8 and patch_capacity <= 4096);
    }

    return struct {
        const Self = @This();

        patches: dom_patch.DomPatchRing(patch_capacity) = .{},
        wire_buf: [patch_capacity * @sizeOf(dom_patch.DomPatch)]u8 align(128) = @splat(0),
        last_drained_bytes: u32 = 0,
        last_drain_needs_resync: bool = false,
        resume_local_first: bool = false,
        input_scratch: [dom_patch.MAX_PATCH_TEXT]u8 = @splat(0),

        pub fn reset(self: *Self) void {
            self.patches.clear();
            self.last_drained_bytes = 0;
            self.last_drain_needs_resync = false;
            self.resume_local_first = false;
        }

        /// Pointer to the contiguous 128-byte-aligned patch buffer in WASM linear memory.
        pub fn patchBufPtr(self: *const Self) [*]align(128) const u8 {
            return &self.wire_buf;
        }

        /// Capacity in bytes of the contiguous patch buffer (`patch_capacity * 128`).
        pub fn patchBufCap(self: *const Self) u32 {
            return @intCast(self.wire_buf.len);
        }

        /// Byte length written by the most recent `drain()` or `drainFromRing()` call.
        pub fn lastDrainedByteLen(self: *const Self) u32 {
            return self.last_drained_bytes;
        }

        /// Returns `true` if the most recent `drain()` or `drainFromRing()` batch ended on a bare
        /// `OP_RESYNC` marker or encountered an overflowed ring requiring host resynchronization.
        pub fn lastDrainNeedsResync(self: *const Self) bool {
            return self.last_drain_needs_resync;
        }

        /// Returns `true` when additional local patches remain queued in `self.patches`.
        pub fn hasLocalPending(self: *const Self) bool {
            return self.patches.len() > 0;
        }

        /// Returns `true` when either `external_ring` or `self.patches` still has queued patches.
        pub fn hasPendingPatches(self: *const Self, external_ring: anytype) bool {
            return external_ring.len() > 0 or self.patches.len() > 0;
        }

        /// Slice of the wire buffer populated by the most recent `drain()` or `drainFromRing()` call.
        pub fn drainedSlice(self: *const Self) []const u8 {
            return self.wire_buf[0..self.last_drained_bytes];
        }

        /// Mutable 92-byte scratch buffer pointer in WASM linear memory so JS hosts can copy
        /// input values or route strings before invoking a WASM handler.
        pub fn inputScratchPtr(self: *Self) [*]u8 {
            return &self.input_scratch;
        }

        pub fn inputScratchCap(self: *const Self) u32 {
            return @intCast(self.input_scratch.len);
        }

        /// Returns the valid UTF-8 prefix of `self.input_scratch[0..@min(byte_len, 92)]`,
        /// trimming any incomplete trailing multi-byte UTF-8 sequence while keeping a complete
        /// 92-byte UTF-8 string intact.
        pub fn inputScratchSlice(self: *const Self, byte_len: u32) []const u8 {
            const n: usize = @min(@as(usize, byte_len), self.input_scratch.len);
            const prefix = dom_patch.utf8SafePrefix(self.input_scratch[0..n], self.input_scratch.len);
            return trimIncompleteUtf8Tail(prefix);
        }

        pub fn push(self: *Self, patch: dom_patch.DomPatch) bool {
            return self.patches.push(patch);
        }

        pub fn insertNode(
            self: *Self,
            node_id: u32,
            parent_id: u32,
            surface_id: u32,
            role: layout_mod.Role,
            flags: u8,
            rect: [4]f32,
            text: []const u8,
        ) bool {
            return self.patches.push(dom_patch.DomPatch.initText(
                .insert_node,
                node_id,
                parent_id,
                surface_id,
                @backingInt(role),
                flags,
                rect,
                text,
            ));
        }

        pub fn setText(
            self: *Self,
            node_id: u32,
            surface_id: u32,
            role: layout_mod.Role,
            text: []const u8,
        ) bool {
            return self.patches.push(dom_patch.DomPatch.initText(
                .set_text,
                node_id,
                0,
                surface_id,
                @backingInt(role),
                0,
                .{ 0, 0, 0, 0 },
                text,
            ));
        }

        pub fn setChecked(
            self: *Self,
            node_id: u32,
            surface_id: u32,
            role: layout_mod.Role,
            checked: bool,
        ) bool {
            const flags: u8 = if (checked) dom_patch.DomPatch.FLAG_CHECKED else 0;
            return self.patches.push(dom_patch.DomPatch.initText(
                .set_checked,
                node_id,
                0,
                surface_id,
                @backingInt(role),
                flags,
                .{ 0, 0, 0, 0 },
                "",
            ));
        }

        pub fn setFocus(
            self: *Self,
            node_id: u32,
            surface_id: u32,
            role: layout_mod.Role,
        ) bool {
            const flags: u8 = if (node_id != 0) dom_patch.DomPatch.FLAG_FOCUSED else 0;
            return self.patches.push(dom_patch.DomPatch.initText(
                .set_focus,
                node_id,
                0,
                surface_id,
                @backingInt(role),
                flags,
                .{ 0, 0, 0, 0 },
                "",
            ));
        }

        pub fn setRect(
            self: *Self,
            node_id: u32,
            surface_id: u32,
            role: layout_mod.Role,
            rect: [4]f32,
        ) bool {
            return self.patches.push(dom_patch.DomPatch.initText(
                .set_rect,
                node_id,
                0,
                surface_id,
                @backingInt(role),
                0,
                rect,
                "",
            ));
        }

        pub fn setHref(
            self: *Self,
            node_id: u32,
            surface_id: u32,
            href: []const u8,
        ) bool {
            if (!dom_patch.isSafeUrl(href)) return false;
            return self.patches.push(dom_patch.DomPatch.initText(
                .set_href,
                node_id,
                0,
                surface_id,
                @backingInt(layout_mod.Role.link),
                0,
                .{ 0, 0, 0, 0 },
                href,
            ));
        }

        pub fn pushRoute(self: *Self, surface_id: u32, route_path: []const u8) RouteEnqueueStatus {
            if (!dom_patch.isSafeUrl(route_path) or route_path[0] != '/') return .invalid_route;
            const ok = self.patches.push(dom_patch.DomPatch.initText(
                .push_route,
                0,
                0,
                surface_id,
                0,
                0,
                .{ 0, 0, 0, 0 },
                route_path,
            ));
            return if (ok) .queued else .queued_with_resync;
        }

        pub fn replaceRoute(self: *Self, surface_id: u32, route_path: []const u8) RouteEnqueueStatus {
            if (!dom_patch.isSafeUrl(route_path) or route_path[0] != '/') return .invalid_route;
            const ok = self.patches.push(dom_patch.DomPatch.initText(
                .replace_route,
                0,
                0,
                surface_id,
                0,
                0,
                .{ 0, 0, 0, 0 },
                route_path,
            ));
            return if (ok) .queued else .queued_with_resync;
        }

        /// Emits `OP_MOUNT_ISLAND` to register an existing `<canvas>` DOM element (already inserted
        /// or server-rendered for `node_id`) with `BurinDomHost`'s island `ResizeObserver`.
        pub fn mountIsland(self: *Self, node_id: u32, surface_id: u32) bool {
            return self.patches.push(dom_patch.DomPatch.initText(
                .mount_island,
                node_id,
                0,
                surface_id,
                @backingInt(layout_mod.Role.canvas_island),
                0,
                .{ 0, 0, 0, 0 },
                "",
            ));
        }

        pub fn removeNode(self: *Self, node_id: u32, surface_id: u32) bool {
            return self.patches.push(dom_patch.DomPatch.initText(
                .remove_node,
                node_id,
                0,
                surface_id,
                0,
                0,
                .{ 0, 0, 0, 0 },
                "",
            ));
        }

        pub fn removeSurface(self: *Self, surface_id: u32, root_node_id: u32) bool {
            return self.patches.push(dom_patch.DomPatch.initText(
                .remove_surface,
                root_node_id,
                0,
                surface_id,
                0,
                0,
                .{ 0, 0, 0, 0 },
                "",
            ));
        }

        fn drainRingStopAtBareResync(ring: anytype, out_buf: []u8, preserve_overflow: bool) struct {
            written: usize,
            hit_bare_resync: bool,
        } {
            const was_overflowed = ring.overflowed;
            var written: usize = 0;
            var hit_bare_resync = false;
            while (written + 128 <= out_buf.len) {
                if (hit_bare_resync) {
                    if (ring.count == 0) break;
                    const next_p = &ring.items[ring.head];
                    if (!isRoutePatch(next_p)) break;
                }
                const p = ring.pop() orelse break;
                @memcpy(out_buf[written .. written + 128], p.asBytes());
                written += 128;
                if (isBareResyncPatch(&p)) {
                    hit_bare_resync = true;
                }
            }
            if (preserve_overflow and was_overflowed) {
                ring.overflowed = true;
            } else if (!hit_bare_resync and ring.len() == 0) {
                ring.overflowed = false;
            }
            return .{
                .written = written,
                .hit_bare_resync = hit_bare_resync,
            };
        }

        /// Drains queued patches into `self.wire_buf` and returns the byte count (a multiple of 128).
        /// Stops the batch after a bare `OP_RESYNC` marker (plus any preserved route patches immediately
        /// following it) so subsequent DOM mutations wait for the next `drain()` call after resync.
        pub fn drain(self: *Self) u32 {
            const res = drainRingStopAtBareResync(&self.patches, &self.wire_buf, false);
            self.last_drained_bytes = @intCast(res.written);
            self.last_drain_needs_resync = res.hit_bare_resync;
            self.resume_local_first = self.patches.len() > 0;
            return self.last_drained_bytes;
        }

        /// Drains an external `DomPatchRing` (such as `comp.dom_patches`) followed by any locally
        /// queued patches in `self.patches` into `self.wire_buf`, returning the total byte count.
        ///
        /// - Preserves `external_ring.overflowed` and stops the batch when `external_ring` emits a bare
        ///   `OP_RESYNC` marker (leaving queued local patches intact for delivery after resync).
        /// - If a prior `drainFromRing` left older local patches pending in `self.patches` after filling
        ///   `self.wire_buf`, drains those older local patches before newer patches from `external_ring`.
        pub fn drainFromRing(self: *Self, external_ring: anytype) u32 {
            comptime {
                assert(patch_capacity * 128 >= @sizeOf(@TypeOf(external_ring.items)));
            }
            var written: usize = 0;
            var hit_bare_resync = false;
            const ext_was_overflowed = external_ring.overflowed;

            if (self.resume_local_first and self.patches.len() > 0) {
                const local_first = drainRingStopAtBareResync(&self.patches, &self.wire_buf, false);
                written += local_first.written;
                hit_bare_resync = local_first.hit_bare_resync;
                self.resume_local_first = self.patches.len() > 0;
            }

            if (!hit_bare_resync and written < self.wire_buf.len and external_ring.len() > 0) {
                const ext_res = drainRingStopAtBareResync(external_ring, self.wire_buf[written..], true);
                written += ext_res.written;
                if (ext_res.hit_bare_resync or ext_was_overflowed) {
                    hit_bare_resync = true;
                }
            }

            if (!hit_bare_resync and written < self.wire_buf.len and self.patches.len() > 0) {
                const local_tail = drainRingStopAtBareResync(&self.patches, self.wire_buf[written..], false);
                written += local_tail.written;
                if (local_tail.hit_bare_resync) {
                    hit_bare_resync = true;
                }
                self.resume_local_first = self.patches.len() > 0;
            }

            self.last_drained_bytes = @intCast(written);
            self.last_drain_needs_resync = hit_bare_resync or ext_was_overflowed;
            return self.last_drained_bytes;
        }
    };
}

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
            const scaled = @round(@as(f64, @floatFromInt(self.width)) * @as(f64, self.scale_factor));
            const clamped = std.math.clamp(scaled, 1.0, @as(f64, @floatFromInt(std.math.maxInt(u32))));
            return @intFromFloat(clamped);
        }

        pub fn physicalHeight(self: *const Self) u32 {
            const scaled = @round(@as(f64, @floatFromInt(self.height)) * @as(f64, self.scale_factor));
            const clamped = std.math.clamp(scaled, 1.0, @as(f64, @floatFromInt(std.math.maxInt(u32))));
            return @intFromFloat(clamped);
        }

        pub fn onPointerMove(self: *Self, x: f32, y: f32) void {
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) return;
            self.pointer_x = x;
            self.pointer_y = y;
            self.hovered_node_id = hit_test.hitTestWidgetId(self.instanceSlice(), x, y) orelse 0;
        }

        pub fn onPointerButton(self: *Self, x: f32, y: f32, button: u8, down: bool) u32 {
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) return 0;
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
            const cdx = std.math.clamp(dx, -1e6, 1e6);
            const cdy = std.math.clamp(dy, -1e6, 1e6);
            self.scroll_dx = std.math.clamp(self.scroll_dx + cdx, -1e7, 1e7);
            self.scroll_dy = std.math.clamp(self.scroll_dy + cdy, -1e7, 1e7);
        }

        /// Feeds browser/OS wheel deltas directly into `self.scroll` physics with rubber-band bounds.
        pub fn onWheelSmooth(self: *Self, dx: f32, dy: f32, max_scroll_y: f32) void {
            if (!std.math.isFinite(dx) or !std.math.isFinite(dy) or !std.math.isFinite(max_scroll_y)) return;
            const cdx = std.math.clamp(dx, -1e6, 1e6);
            const cdy = std.math.clamp(dy, -1e6, 1e6);
            const cmax = std.math.clamp(max_scroll_y, 0.0, 1e7);
            self.onWheel(cdx, cdy);
            self.scroll.content_h = self.scroll.viewport_h + cmax;
            self.scroll.applyImpulse(cdx, cdy, 0.0, cdy * 6.0);
        }

        pub fn tickScroll(self: *Self, dt_sec: f32, max_scroll_y: f32) f32 {
            if (!std.math.isFinite(dt_sec) or !std.math.isFinite(max_scroll_y)) return self.scroll.offset_y;
            const cmax = std.math.clamp(max_scroll_y, 0.0, 1e7);
            self.scroll.content_h = self.scroll.viewport_h + cmax;
            const clamped_dt = std.math.clamp(dt_sec, 0.0, 0.25);
            const dt_ns: u64 = @intFromFloat(clamped_dt * 1_000_000_000.0);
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
        }

        /// Handles standard desktop/browser editing shortcuts (Ctrl/Cmd+A, Ctrl/Cmd+Z, Backspace,
        /// Delete, Enter, Arrow keys, Home/End) on `self.editor`. Returns `true` if handled.
        pub fn onKeyShortcut(self: *Self, key_code: u32, modifiers: u8) bool {
            const shift = (modifiers & MOD_SHIFT) != 0;
            const cmd_or_ctrl = (modifiers & (MOD_CTRL | MOD_META)) != 0;

            if (cmd_or_ctrl) {
                if (key_code == KEY_A) {
                    self.editor.selectAll();
                    return true;
                }
                if (key_code == KEY_Z) {
                    if (shift) {
                        _ = self.editor.redo();
                    } else {
                        _ = self.editor.undo();
                    }
                    return true;
                }
            }

            switch (key_code) {
                KEY_BACKSPACE => {
                    self.editor.backspace();
                    return true;
                },
                KEY_DELETE => {
                    self.editor.deleteForward();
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
        pub fn onClipboardCopy(self: *const Self, out_buf: []u8) error{BufferTooSmall}![]const u8 {
            const src = self.editor.copySlice();
            if (src.len > out_buf.len) return error.BufferTooSmall;
            if (src.len > 0) @memcpy(out_buf[0..src.len], src);
            return out_buf[0..src.len];
        }

        /// Cuts only the active selection in `self.editor` into `out_buf` (no-op if no selection).
        pub fn onClipboardCut(self: *Self, out_buf: []u8) error{BufferTooSmall}![]const u8 {
            if (!self.editor.hasSelection()) return out_buf[0..0];
            const src = self.editor.copySlice();
            if (src.len > out_buf.len) return error.BufferTooSmall;
            if (src.len > 0) @memcpy(out_buf[0..src.len], src);
            self.editor.deleteSelection();
            return out_buf[0..src.len];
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
            return self.rasterizeTileRgbaWithAtlases(ga, null, clear_color, tile_x, tile_y, tile_w, tile_h, out_rgba);
        }

        pub fn rasterizeTileRgbaWithAtlases(
            self: *const Self,
            ga: *const atlas_mod.GlyphAtlas,
            ia: ?*const image_atlas_mod.ImageAtlas,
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
                var shifted = cpu_raster.tryScaleInstanceForFb(&inst, self.scale_factor) orelse continue;
                const k = std.enums.fromInt(instance.Kind, shifted.kind) orelse continue;
                switch (k) {
                    .rect, .glyph, .backdrop_blur, .glow, .image, .bezier_glyph => {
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
                    .shard => {
                        shifted.rect[0] -= tx_f;
                        shifted.rect[1] -= ty_f;
                        shifted.rect[2] -= tx_f;
                        shifted.rect[3] -= ty_f;
                        shifted.radii[0] -= tx_f;
                        shifted.radii[1] -= ty_f;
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
                    cpu_raster.rasterizeOverlayWithAtlases(&fb, local_batch[0..batch_len], ga, ia, null);
                    batch_len = 0;
                }
            }
            if (batch_len > 0) {
                cpu_raster.rasterizeOverlayWithAtlases(&fb, local_batch[0..batch_len], ga, ia, null);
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
    try std.testing.expect(std.mem.indexOf(u8, WEBGL2_UBER_FRAGMENT_GLSL, "is_grad") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "struct Instance") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "is_grad") != null);
    const ga_desc = describeGlyphAtlas(ga);
    try std.testing.expectEqual(@as(u32, 1024), ga_desc.width);
    try std.testing.expect(ga_desc.generation >= 1);

    // Verify clipboard paste, Ctrl+A selection, clipboard copy, cut, and smooth scroll physics.
    try bridge.onClipboardPaste("Burin 120fps");
    try std.testing.expectEqualStrings("Burin 120fps", bridge.editor.slice());
    try std.testing.expect(bridge.onKeyShortcut(KEY_A, MOD_CTRL));
    var clip_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Burin 120fps", try bridge.onClipboardCopy(&clip_buf));
    try std.testing.expectEqualStrings("Burin 120fps", try bridge.onClipboardCut(&clip_buf));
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

test "wasm_bridge rejects non-finite scroll inputs, keeps onKey state-only, supports forward Delete and lossless clipboard, and ships full WGSL stages" {
    const gpa = std.testing.allocator;
    const bridge = try gpa.create(WasmHostBridge(64));
    defer gpa.destroy(bridge);
    bridge.* = .{};
    bridge.setViewport(null, 800, 600, 1.0);

    bridge.onWheelSmooth(0.0, std.math.nan(f32), 100.0);
    bridge.onWheelSmooth(std.math.inf(f32), 10.0, 100.0);
    bridge.onWheelSmooth(0.0, 1e38, 100.0);
    bridge.onWheelSmooth(1e38, -1e38, 1e38);
    _ = bridge.tickScroll(std.math.inf(f32), 100.0);
    _ = bridge.tickScroll(1e20, 100.0);

    try bridge.onClipboardPaste("draft");
    bridge.onKey(KEY_BACKSPACE, true, 0);
    try std.testing.expectEqualStrings("draft", bridge.editor.slice());

    bridge.editor.moveDocHome(false);
    try std.testing.expect(bridge.onKeyShortcut(KEY_DELETE, 0));
    try std.testing.expectEqualStrings("raft", bridge.editor.slice());

    var small: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), (try bridge.onClipboardCut(&small)).len);
    try std.testing.expectEqualStrings("raft", bridge.editor.slice());
    bridge.editor.selectAll();
    try std.testing.expectError(error.BufferTooSmall, bridge.onClipboardCut(&small));
    try std.testing.expectEqualStrings("raft", bridge.editor.slice());

    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "@vertex") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "@fragment") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "KIND_IMAGE: u32 = 6u") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "textureSample(") == null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "textureSampleLevel(") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGL2_UBER_VERTEX_GLSL, "flat out vec4 v_shadow_rgba;") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGL2_UBER_FRAGMENT_GLSL, "flat in vec4 v_shadow_rgba;") != null);
}

test "WasmDomBridge encodes 92-byte UTF-8 DomPatch records, aligns wire_buf to 128 bytes, trims incomplete UTF-8 tails, and preserves updates across resync" {
    var dom_bridge: WasmDomBridge(16) = .{};
    dom_bridge.reset();
    try std.testing.expectEqual(@as(usize, 7), MAX_COMMAND_INLINE_LABEL);
    try std.testing.expectEqual(@as(usize, 92), MAX_DOM_PATCH_TEXT);
    try std.testing.expectEqual(@as(usize, 0), @intFromPtr(dom_bridge.patchBufPtr()) % 128);

    const long_label = "Telemetry & Waveform Studio — 120fps WebGL2 Island";
    try std.testing.expect(long_label.len > MAX_COMMAND_INLINE_LABEL);
    try std.testing.expect(dom_bridge.insertNode(
        10,
        0,
        1,
        .heading,
        0,
        .{ 16.0, 16.0, 480.0, 36.0 },
        long_label,
    ));
    try std.testing.expect(dom_bridge.setChecked(11, 1, .switch_ctrl, true));
    try std.testing.expect(dom_bridge.setHref(12, 1, "/telemetry"));
    try std.testing.expectEqual(RouteEnqueueStatus.queued, dom_bridge.pushRoute(1, "/telemetry"));
    try std.testing.expectEqual(RouteEnqueueStatus.invalid_route, dom_bridge.pushRoute(1, "javascript:alert(1)"));
    try std.testing.expect(!dom_bridge.setHref(12, 1, "javascript:alert(1)"));

    const drained_bytes = dom_bridge.drain();
    try std.testing.expectEqual(@as(u32, 4 * 128), drained_bytes);
    try std.testing.expectEqual(@as(usize, 4 * 128), dom_bridge.drainedSlice().len);
    try std.testing.expect(!dom_bridge.lastDrainNeedsResync());

    const first_patch: *const dom_patch.DomPatch = @ptrCast(dom_bridge.patchBufPtr());
    try std.testing.expectEqual(dom_patch.DOM_PATCH_WIRE_MAGIC, first_patch.magic);
    try std.testing.expectEqualStrings(long_label, first_patch.textSlice());

    // Complete 92-byte UTF-8 input ending with 3-byte '€' (0xE2 0x82 0xAC) at bytes 89..92 remains 92 bytes.
    @memset(dom_bridge.inputScratchPtr()[0..89], 'a');
    dom_bridge.inputScratchPtr()[89] = 0xE2;
    dom_bridge.inputScratchPtr()[90] = 0x82;
    dom_bridge.inputScratchPtr()[91] = 0xAC;
    try std.testing.expectEqual(@as(usize, 92), dom_bridge.inputScratchSlice(92).len);

    // Truncated 3-byte '€' lead byte (0xE2) at byte 91 is trimmed to 91 valid UTF-8 bytes.
    @memset(dom_bridge.inputScratchPtr()[0..91], 'b');
    dom_bridge.inputScratchPtr()[91] = 0xE2;
    try std.testing.expectEqual(@as(usize, 91), dom_bridge.inputScratchSlice(92).len);

    // Stray trailing continuation bytes after ASCII ('a' + 0x80), 3-byte ('€' + 0x80), or 4-byte ('😀' + 0x80) are trimmed.
    dom_bridge.inputScratchPtr()[0] = 'a';
    dom_bridge.inputScratchPtr()[1] = 0x80;
    try std.testing.expectEqualStrings("a", dom_bridge.inputScratchSlice(2));
    dom_bridge.inputScratchPtr()[0] = 0xE2;
    dom_bridge.inputScratchPtr()[1] = 0x82;
    dom_bridge.inputScratchPtr()[2] = 0xAC;
    dom_bridge.inputScratchPtr()[3] = 0x80;
    try std.testing.expectEqualStrings("€", dom_bridge.inputScratchSlice(4));
    dom_bridge.inputScratchPtr()[0] = 0xF0;
    dom_bridge.inputScratchPtr()[1] = 0x9F;
    dom_bridge.inputScratchPtr()[2] = 0x98;
    dom_bridge.inputScratchPtr()[3] = 0x80;
    dom_bridge.inputScratchPtr()[4] = 0x80;
    try std.testing.expectEqualStrings("😀", dom_bridge.inputScratchSlice(5));

    // Overflow & bare OP_RESYNC handling: route enqueued on full ring returns .queued_with_resync,
    // and drain() stops after the resync + retained route so a subsequent setText waits for the following drain().
    var small_bridge: WasmDomBridge(8) = .{};
    small_bridge.reset();
    var idx: u32 = 0;
    while (idx < 8) : (idx += 1) {
        try std.testing.expect(small_bridge.setText(100 + idx, 1, .text, "fill"));
    }
    try std.testing.expectEqual(RouteEnqueueStatus.queued_with_resync, small_bridge.pushRoute(1, "/overflow-route"));
    try std.testing.expect(small_bridge.setText(42, 1, .heading, "Post-Resync Heading"));
    const first_batch = small_bridge.drain();
    // Batch contains bare OP_RESYNC + preserved /overflow-route patch (2 * 128 bytes) and stops before setText.
    try std.testing.expectEqual(@as(u32, 2 * 128), first_batch);
    try std.testing.expect(small_bridge.lastDrainNeedsResync());
    try std.testing.expect(small_bridge.hasLocalPending());
    const second_batch = small_bridge.drain();
    try std.testing.expectEqual(@as(u32, 128), second_batch);
    try std.testing.expect(!small_bridge.lastDrainNeedsResync());
    try std.testing.expect(!small_bridge.hasLocalPending());

    // drainFromRing preserves local patches when external ring has a bare OP_RESYNC (e.g. after seekToCommand).
    var ext_ring: dom_patch.DomPatchRing(16) = .{};
    ext_ring.markResync();
    try std.testing.expect(dom_bridge.setText(77, 1, .heading, "Preserved Across External Resync"));
    const ext_resync_bytes = dom_bridge.drainFromRing(&ext_ring);
    try std.testing.expectEqual(@as(u32, 128), ext_resync_bytes);
    try std.testing.expect(dom_bridge.lastDrainNeedsResync());
    try std.testing.expect(ext_ring.overflowed);
    try std.testing.expect(dom_bridge.hasLocalPending());
    ext_ring.overflowed = false;
    const post_resync_bytes = dom_bridge.drainFromRing(&ext_ring);
    try std.testing.expectEqual(@as(u32, 128), post_resync_bytes);
    try std.testing.expect(!dom_bridge.lastDrainNeedsResync());
    try std.testing.expect(!dom_bridge.hasLocalPending());
}

test "arc stroke and halo glow pixel parity at (50,32) and (54,32)" {
    var pixels: [64 * 64 * 4]u8 = @splat(0);
    var fb = cpu_raster.Framebuffer.init(64, 64, &pixels);
    const arc_inst = instance.Instance{
        .rect = .{ 32.0, 32.0, 18.0, 4.0 },
        .radii = .{ 0.0, std.math.pi * 2.0, 6.0, 0.0 },
        .fill_rgba = .{ 1.0, 0.0, 0.0, 1.0 },
        .shadow_rgba = .{ 1.0, 0.0, 0.0, 0.45 },
        .kind = @backingInt(instance.Kind.arc),
    };
    cpu_raster.rasterize(&fb, &.{arc_inst}, .{ 0.0, 0.0, 0.0, 1.0 });

    const stroke_off: usize = (32 * 64 + 50) * 4;
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, pixels[stroke_off..][0..4]);

    const halo_off: usize = (32 * 64 + 54) * 4;
    try std.testing.expectEqualSlices(u8, &.{ 39, 0, 0, 255 }, pixels[halo_off..][0..4]);

    const bg_off: usize = (2 * 64 + 2) * 4;
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, pixels[bg_off..][0..4]);
}

test "wasm_bridge rasterizeTileRgbaWithAtlases matches full-frame CPU raster for multicolor image spanning tiles" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const ia = try gpa.create(image_atlas_mod.ImageAtlas);
    defer gpa.destroy(ia);
    ia.reset();

    // 16x16 synthetic 4-quadrant multicolor image: red, green, blue, yellow.
    var img_rgba: [16 * 16 * 4]u8 = undefined;
    for (0..16) |y| {
        for (0..16) |x| {
            const off = (y * 16 + x) * 4;
            if (y < 8 and x < 8) {
                img_rgba[off..][0..4].* = .{ 235, 45, 55, 255 };
            } else if (y < 8 and x >= 8) {
                img_rgba[off..][0..4].* = .{ 45, 215, 95, 255 };
            } else if (y >= 8 and x < 8) {
                img_rgba[off..][0..4].* = .{ 40, 115, 240, 255 };
            } else {
                img_rgba[off..][0..4].* = .{ 245, 210, 40, 255 };
            }
        }
    }
    const entry = try ia.uploadRgba(16, 16, &img_rgba);

    const scales = [_]f32{ 1.0, 2.0 };
    for (scales) |scale| {
        const logical_w: u32 = 64;
        const logical_h: u32 = 64;
        const phys_w: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(logical_w)) * scale));
        const phys_h: u32 = @intFromFloat(@round(@as(f32, @floatFromInt(logical_h)) * scale));

        const bridge = try gpa.create(WasmHostBridge(32));
        defer gpa.destroy(bridge);
        bridge.reset(logical_w, logical_h, scale);

        const quad = image_atlas_mod.computeFittedImageQuad(.{ 16.0, 16.0, 32.0, 32.0 }, entry, .stretch);
        const img_inst = quad.toInstance(0.0, .{ 1.0, 1.0, 1.0, 1.0 }, .{ 0.0, 0.0, 0.0, 0.0 }, 0.0, null, 77, 1);
        bridge.instances[0] = img_inst;
        bridge.instance_count = 1;

        const clear_col: theme.Color = .{ 0.05, 0.07, 0.10, 1.0 };

        // Full-frame CPU reference at physical scale.
        const full_pixels = try gpa.alloc(u8, @as(usize, phys_w) * @as(usize, phys_h) * 4);
        defer gpa.free(full_pixels);
        var fb_full = cpu_raster.Framebuffer.init(phys_w, phys_h, full_pixels);
        const scaled_inst = cpu_raster.tryScaleInstanceForFb(&img_inst, scale).?;
        cpu_raster.rasterizeWithAtlases(&fb_full, &.{scaled_inst}, clear_col, ga, ia, null);

        // Stitched tiled output across 32x32 physical tiles (image spans 4+ tiles).
        const tile_dim: u32 = 32;
        var tile_buf: [32 * 32 * 4]u8 = undefined;
        var non_bg_quadrant_hits: u32 = 0;

        var ty: u32 = 0;
        while (ty < phys_h) : (ty += tile_dim) {
            const th = @min(tile_dim, phys_h - ty);
            var tx: u32 = 0;
            while (tx < phys_w) : (tx += tile_dim) {
                const tw = @min(tile_dim, phys_w - tx);
                try bridge.rasterizeTileRgbaWithAtlases(ga, ia, clear_col, tx, ty, tw, th, &tile_buf);
                for (0..th) |ry| {
                    const dst_row = ((@as(usize, ty) + ry) * @as(usize, phys_w) + @as(usize, tx)) * 4;
                    const src_row = ry * @as(usize, tw) * 4;
                    const row_bytes = @as(usize, tw) * 4;
                    try std.testing.expectEqualSlices(u8, full_pixels[dst_row .. dst_row + row_bytes], tile_buf[src_row .. src_row + row_bytes]);
                    if (tile_buf[src_row] > 180 or tile_buf[src_row + 1] > 180 or tile_buf[src_row + 2] > 180) {
                        non_bg_quadrant_hits += 1;
                    }
                }
            }
        }
        try std.testing.expect(non_bg_quadrant_hits > 0);
    }
}
