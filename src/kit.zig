const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const hit_test = @import("hit_test.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const viewport = @import("viewport.zig");
const contracts = @import("contracts.zig");

pub const MAX_CLIP_DEPTH: usize = 16;
pub const MAX_LAYOUT_DEPTH: usize = 16;
pub const MAX_CURSOR_REGIONS: usize = 256;

pub const WidgetState = contracts.WidgetState;

/// Engine-level text/content overflow modes.
pub const Overflow = enum(u8) {
    visible = 0,
    clip = 1,
    ellipsis = 2,
    fit = 3,
    scroll = 4,
};

/// Behavior when `DrawBuilder`'s caller-provided `Instance` slice reaches capacity.
pub const OverflowPolicy = enum(u8) {
    /// Return `error.BufferFull` for both shape and glyph capacity overflows (default).
    error_on_full = 0,
    /// Drop excess shapes/glyphs cleanly without returning an error and record `truncated = true`.
    truncate = 1,
};

/// Unified capacity error surface for `DrawBuilder` shape and glyph emission.
/// Runtime capacity overflows map to `error.BufferFull`; `InstanceBufferFull` is retained
/// in the error set for source compatibility with exhaustive caller `switch` arms.
pub const CapacityError = error{
    BufferFull,
    InstanceBufferFull,
    AtlasEntriesFull,
    AtlasPixelsFull,
};

/// Engine-driven semantic browser/OS cursor kinds.
pub const CursorKind = enum(u8) {
    default = 0,
    pointer = 1,
    text = 2,
    ew_resize = 3,
    ns_resize = 4,
    grab = 5,
    grabbing = 6,
    crosshair = 7,
    not_allowed = 8,
};

pub const CursorRegion = struct {
    rect: [4]f32 = .{ 0, 0, 0, 0 },
    cursor: CursorKind = .default,
};

pub const LayoutKind = enum(u8) {
    vstack = 0,
    hstack = 1,
    grid = 2,
};

pub const LayoutFrame = struct {
    kind: LayoutKind = .vstack,
    x: f32 = 0.0,
    y: f32 = 0.0,
    w: f32 = 0.0,
    h: f32 = 0.0,
    padding: f32 = 0.0,
    gap: f32 = 0.0,
    cursor_x: f32 = 0.0,
    cursor_y: f32 = 0.0,
    cols: u16 = 1,
    col_idx: u16 = 0,
    cell_w: f32 = 0.0,
    row_h: f32 = 0.0,
};

pub fn intersectRects(a: [4]f32, b: [4]f32) [4]f32 {
    const x0 = @max(a[0], b[0]);
    const y0 = @max(a[1], b[1]);
    const x1 = @min(a[0] + a[2], b[0] + b[2]);
    const y1 = @min(a[1] + a[3], b[1] + b[3]);
    return .{ x0, y0, @max(0.0, x1 - x0), @max(0.0, y1 - y0) };
}

/// Zero-allocation hit test over a `DrawBuilder` instance slice, returning the topmost `node_id` at `(x, y)`.
pub fn hitTest(instances: []const instance.Instance, x: f32, y: f32) ?u32 {
    return hit_test.hitTest(instances, x, y);
}

/// Zero-allocation composable UI drawing builder emitting 128-byte `Instance` records,
/// with a 16-deep scissor clip stack, 16-deep declarative VStack/HStack/Grid layout stack,
/// 5 overflow modes, multi-line word wrapping, textured `Kind.image` quads, and cursor picking.
/// Opinionated higher-level widgets live in copyable, `ui_verifier`-checked `blueprints/`.
/// Composable UI drawing builder parameterized by its backing atlas type:
/// - `DrawBuilder` (`*GlyphAtlas`): full rasterizing builder preserving direct `*GlyphAtlas` field access.
/// - `HeadlessDrawBuilder` (`MetricGlyphAtlas`): stack-safe metric-only builder for 1 MiB stack
///   verification and mobile shims with zero `GlyphAtlas` allocation.
pub fn DrawBuilderFor(comptime AtlasField: type) type {
    comptime {
        if (AtlasField != *atlas_mod.GlyphAtlas and AtlasField != atlas_mod.MetricGlyphAtlas) {
            @compileError("DrawBuilderFor requires *GlyphAtlas or MetricGlyphAtlas");
        }
    }
    const is_full = AtlasField == *atlas_mod.GlyphAtlas;
    return struct {
        const Self = @This();

        buf: []instance.Instance,
        len: u32 = 0,
        tokens: *const theme.ThemeTokens,
        atlas: AtlasField,
        clip_stack: [MAX_CLIP_DEPTH][4]f32 = @splat(.{ 0, 0, 0, 0 }),
        clip_depth: u8 = 0,
        layout_stack: [MAX_LAYOUT_DEPTH]LayoutFrame = @splat(.{}),
        layout_depth: u8 = 0,
        layout_overflow_depth: u16 = 0,
        cursor_regions: [MAX_CURSOR_REGIONS]CursorRegion = @splat(.{}),
        cursor_count: u16 = 0,
        overflow_policy: OverflowPolicy = .error_on_full,
        truncated: bool = false,
        dropped_instances: u32 = 0,

        pub const init = if (is_full) initFull else initDefaultMetric;
        pub const initTruncating = if (is_full) initFullTruncating else initDefaultMetricTruncating;

        fn initFull(buf: []instance.Instance, tokens: *const theme.ThemeTokens, ga: *atlas_mod.GlyphAtlas) DrawBuilder {
            return .{
                .buf = buf,
                .len = 0,
                .tokens = tokens,
                .atlas = ga,
            };
        }

        fn initFullTruncating(buf: []instance.Instance, tokens: *const theme.ThemeTokens, ga: *atlas_mod.GlyphAtlas) DrawBuilder {
            var db = initFull(buf, tokens, ga);
            db.overflow_policy = .truncate;
            return db;
        }

        fn initDefaultMetric(buf: []instance.Instance, tokens: *const theme.ThemeTokens) HeadlessDrawBuilder {
            return initMetric(buf, tokens, atlas_mod.MetricGlyphAtlas.init());
        }

        fn initDefaultMetricTruncating(buf: []instance.Instance, tokens: *const theme.ThemeTokens) HeadlessDrawBuilder {
            return initMetricTruncating(buf, tokens, atlas_mod.MetricGlyphAtlas.init());
        }

        /// Initializes a stack-safe, headless `HeadlessDrawBuilder` backed by a caller-configured
        /// `MetricGlyphAtlas` with zero `GlyphAtlas` allocation.
        pub fn initMetric(buf: []instance.Instance, tokens: *const theme.ThemeTokens, ma: atlas_mod.MetricGlyphAtlas) HeadlessDrawBuilder {
            return .{
                .buf = buf,
                .len = 0,
                .tokens = tokens,
                .atlas = ma,
            };
        }

        /// Initializes a truncating headless `HeadlessDrawBuilder` backed by `MetricGlyphAtlas`.
        pub fn initMetricTruncating(buf: []instance.Instance, tokens: *const theme.ThemeTokens, ma: atlas_mod.MetricGlyphAtlas) HeadlessDrawBuilder {
            var db = initMetric(buf, tokens, ma);
            db.overflow_policy = .truncate;
            return db;
        }

        /// Initializes a stack-safe headless `HeadlessDrawBuilder` using a default `MetricGlyphAtlas`.
        pub fn initHeadless(buf: []instance.Instance, tokens: *const theme.ThemeTokens) HeadlessDrawBuilder {
            return initMetric(buf, tokens, atlas_mod.MetricGlyphAtlas.init());
        }

        /// Initializes a truncating headless `HeadlessDrawBuilder` using a default `MetricGlyphAtlas`.
        pub fn initHeadlessTruncating(buf: []instance.Instance, tokens: *const theme.ThemeTokens) HeadlessDrawBuilder {
            return initMetricTruncating(buf, tokens, atlas_mod.MetricGlyphAtlas.init());
        }

        pub fn setOverflowPolicy(self: *Self, policy: OverflowPolicy) void {
            self.overflow_policy = policy;
        }

        pub fn slice(self: *const Self) []const instance.Instance {
            return self.buf[0..self.len];
        }

        /// Zero-allocation hit test against instances emitted so far, returning the topmost `node_id` at `(x, y)`.
        pub fn hitTest(self: *const Self, x: f32, y: f32) ?u32 {
            return hit_test.hitTest(self.slice(), x, y);
        }

        pub fn pushClip(self: *Self, clip_rect: [4]f32) void {
            assert(self.clip_depth < MAX_CLIP_DEPTH);
            assert(clip_rect[2] >= 0.0 and clip_rect[3] >= 0.0);
            const eff = if (self.clip_depth > 0)
                intersectRects(self.clip_stack[self.clip_depth - 1], clip_rect)
            else
                clip_rect;
            self.clip_stack[self.clip_depth] = eff;
            self.clip_depth += 1;
        }

        pub fn popClip(self: *Self) void {
            assert(self.clip_depth > 0);
            self.clip_depth -= 1;
        }

        pub fn currentClip(self: *const Self) ?[4]f32 {
            if (self.clip_depth == 0) return null;
            return self.clip_stack[self.clip_depth - 1];
        }

        // -------------------------------------------------------------------------
        // Declarative Flex / Grid / Stack Layout Engine
        // -------------------------------------------------------------------------

        /// Inner width of the active stack, or one grid cell. No implicit
        /// fallback to window width when the stack is empty or overflowing.
        pub fn containerWidth(self: *const Self) ?f32 {
            if (self.layout_depth == 0 or self.layout_overflow_depth != 0) return null;
            const f = &self.layout_stack[self.layout_depth - 1];
            const w = if (f.kind == .hstack) f.w - 2 * f.padding else f.cell_w;
            return if (std.math.isFinite(w) and w > 0) w else null;
        }

        pub fn containerWidthClass(self: *const Self) ?viewport.SizeClass {
            return viewport.SizeClass.fromWidth(self.containerWidth() orelse return null);
        }

        /// Begin a vertical stack inside the usable viewport. Pass null for an
        /// unsplit screen, 0 or 1 for a fold pane. Pair each success with endStack.
        pub fn beginSafeFrame(self: *Self, vp: viewport.ViewportMetrics, pane: ?u1) !void {
            if (self.layout_depth >= MAX_LAYOUT_DEPTH or self.layout_overflow_depth != 0) return error.LayoutStackFull;
            const r = if (try vp.foldPanes()) |panes|
                panes[pane orelse return error.PaneRequired]
            else if (pane != null)
                return error.NoFold
            else
                vp.clampedRect();
            if (r[2] < 1 or r[3] < 1) return error.NoLayoutSpace;
            self.beginVStack(r[0], r[1], r[2], r[3], 0, 0);
        }

        fn remainingColumn(self: *const Self, padding: f32, gap: f32) ![4]f32 {
            if (self.layout_depth >= MAX_LAYOUT_DEPTH or self.layout_overflow_depth != 0) return error.LayoutStackFull;
            if (self.layout_depth == 0) return error.ExpectedColumn;
            const f = &self.layout_stack[self.layout_depth - 1];
            if (f.kind != .vstack) return error.ExpectedColumn;
            inline for (.{ f.x, f.y, f.cursor_x, f.cursor_y }) |v| {
                if (!(@abs(v) <= viewport.max_dimension)) return error.InvalidLayout;
            }
            inline for (.{ f.w, f.h, f.padding, f.gap, f.cell_w, padding, gap }) |v| {
                if (!(v >= 0 and v <= viewport.max_dimension)) return error.InvalidLayout;
            }
            const h = @as(f64, f.y) + f.h - f.padding - f.cursor_y;
            const inset = 2 * @as(f64, padding);
            if (@as(f64, f.cell_w) - inset < 1 or h - inset < 1) return error.NoLayoutSpace;
            return .{ f.cursor_x, f.cursor_y, f.cell_w, @floatCast(h) };
        }

        /// Consume the remaining height of a VStack. max_width includes padding.
        pub fn beginCenteredColumn(self: *Self, max_width: f32, padding: f32, gap: f32) !void {
            if (!(max_width >= 1 and max_width <= viewport.max_dimension)) return error.InvalidLayout;
            const r = try self.remainingColumn(padding, gap);
            const w = @min(max_width, r[2]);
            if (@as(f64, w) - 2 * @as(f64, padding) < 1) return error.NoLayoutSpace;
            _ = self.nextSlot(0, r[3]);
            self.beginVStack(r[0] + (r[2] - w) * 0.5, r[1], w, r[3], padding, gap);
        }

        /// Consume the rest of a VStack, falling back to one narrower cell when
        /// needed. As with beginGrid, callers choose row heights with nextSlot.
        pub fn beginAutoGrid(self: *Self, min_width: f32, max_cols: u16, padding: f32, gap: f32) !u16 {
            if (!(min_width >= 1 and min_width <= viewport.max_dimension) or max_cols == 0) return error.InvalidLayout;
            const r = try self.remainingColumn(padding, gap);
            const inner = @as(f64, r[2]) - 2 * @as(f64, padding);
            const fit = @floor((inner + gap) / (@as(f64, min_width) + gap));
            const cols: u16 = @intFromFloat(std.math.clamp(fit, 1, @as(f64, @floatFromInt(max_cols))));
            _ = self.nextSlot(0, r[3]);
            self.beginGrid(r[0], r[1], r[2], r[3], cols, padding, gap);
            return cols;
        }

        pub fn beginVStack(self: *Self, x: f32, y: f32, w: f32, h: f32, padding: f32, gap: f32) void {
            if (self.layout_depth >= MAX_LAYOUT_DEPTH) {
                self.layout_overflow_depth +|= 1;
                return;
            }
            self.layout_stack[self.layout_depth] = .{
                .kind = .vstack,
                .x = x,
                .y = y,
                .w = w,
                .h = h,
                .padding = padding,
                .gap = gap,
                .cursor_x = x + padding,
                .cursor_y = y + padding,
                .cell_w = @max(0.0, w - padding * 2.0),
            };
            self.layout_depth += 1;
        }

        pub fn beginHStack(self: *Self, x: f32, y: f32, w: f32, h: f32, padding: f32, gap: f32) void {
            if (self.layout_depth >= MAX_LAYOUT_DEPTH) {
                self.layout_overflow_depth +|= 1;
                return;
            }
            self.layout_stack[self.layout_depth] = .{
                .kind = .hstack,
                .x = x,
                .y = y,
                .w = w,
                .h = h,
                .padding = padding,
                .gap = gap,
                .cursor_x = x + padding,
                .cursor_y = y + padding,
                .row_h = @max(0.0, h - padding * 2.0),
            };
            self.layout_depth += 1;
        }

        pub fn beginGrid(self: *Self, x: f32, y: f32, w: f32, h: f32, cols: u16, padding: f32, gap: f32) void {
            if (self.layout_depth >= MAX_LAYOUT_DEPTH) {
                self.layout_overflow_depth +|= 1;
                return;
            }
            const eff_cols: u16 = @max(1, cols);
            // Keep the same precision as beginAutoGrid until the final cell width.
            const inner_w = @as(f64, w) - 2 * @as(f64, padding);
            const total_gaps = @as(f64, @floatFromInt(eff_cols - 1)) * gap;
            const cell_w: f32 = @floatCast(@max(1.0, (inner_w - total_gaps) / @as(f64, @floatFromInt(eff_cols))));
            self.layout_stack[self.layout_depth] = .{
                .kind = .grid,
                .x = x,
                .y = y,
                .w = w,
                .h = h,
                .padding = padding,
                .gap = gap,
                .cursor_x = x + padding,
                .cursor_y = y + padding,
                .cols = eff_cols,
                .col_idx = 0,
                .cell_w = cell_w,
                .row_h = 0.0,
            };
            self.layout_depth += 1;
        }

        pub fn endStack(self: *Self) void {
            if (self.layout_overflow_depth > 0) {
                self.layout_overflow_depth -= 1;
                return;
            }
            if (self.layout_depth == 0) return;
            self.layout_depth -= 1;
        }

        /// Allocates the next `[x, y, w, h]` slot from the active VStack, HStack, or Grid frame.
        /// Passing `item_w == 0` in a VStack or Grid uses the full column width; passing `item_h == 0`
        /// in an HStack uses the full row height.
        pub fn nextSlot(self: *Self, item_w: f32, item_h: f32) [4]f32 {
            if (self.layout_depth == 0) return .{ 0.0, 0.0, 0.0, 0.0 };
            const f = &self.layout_stack[self.layout_depth - 1];
            switch (f.kind) {
                .vstack => {
                    const w = if (item_w > 0.0) @min(item_w, f.cell_w) else f.cell_w;
                    const h = @max(1.0, item_h);
                    const out: [4]f32 = .{ f.cursor_x, f.cursor_y, w, h };
                    f.cursor_y += h + f.gap;
                    return out;
                },
                .hstack => {
                    const w = @max(1.0, item_w);
                    const h = if (item_h > 0.0) @min(item_h, f.row_h) else f.row_h;
                    const out: [4]f32 = .{ f.cursor_x, f.cursor_y, w, h };
                    f.cursor_x += w + f.gap;
                    return out;
                },
                .grid => {
                    const w = if (item_w > 0.0) @min(item_w, f.cell_w) else f.cell_w;
                    const h = @max(1.0, item_h);
                    const cx = f.x + f.padding + @as(f32, @floatFromInt(f.col_idx)) * (f.cell_w + f.gap);
                    const cy = f.cursor_y;
                    if (h > f.row_h) f.row_h = h;
                    f.col_idx += 1;
                    if (f.col_idx >= f.cols) {
                        f.col_idx = 0;
                        f.cursor_y += f.row_h + f.gap;
                        f.row_h = 0.0;
                    }
                    return .{ cx, cy, w, h };
                },
            }
        }

        /// Advances the active layout stack cursor by `size` pixels.
        pub fn spacer(self: *Self, size: f32) void {
            if (self.layout_depth == 0 or size <= 0.0) return;
            const f = &self.layout_stack[self.layout_depth - 1];
            switch (f.kind) {
                .vstack, .grid => f.cursor_y += size,
                .hstack => f.cursor_x += size,
            }
        }

        pub fn registerCursor(self: *Self, x: f32, y: f32, w: f32, h: f32, cursor: CursorKind) void {
            if (self.cursor_count >= MAX_CURSOR_REGIONS) return;
            const r = if (self.currentClip()) |cr| intersectRects(cr, .{ x, y, w, h }) else [4]f32{ x, y, w, h };
            if (r[2] <= 0.0 or r[3] <= 0.0) return;
            self.cursor_regions[self.cursor_count] = .{ .rect = r, .cursor = cursor };
            self.cursor_count += 1;
        }

        /// Resolves the topmost semantic cursor under pointer (px, py) in reverse-painter order.
        pub fn resolveCursor(self: *const Self, px: f32, py: f32) CursorKind {
            var i: usize = self.cursor_count;
            while (i > 0) {
                i -= 1;
                const reg = self.cursor_regions[i];
                if (px >= reg.rect[0] and px <= reg.rect[0] + reg.rect[2] and
                    py >= reg.rect[1] and py <= reg.rect[1] + reg.rect[3])
                {
                    return reg.cursor;
                }
            }
            return .default;
        }

        pub fn push(self: *Self, inst: instance.Instance) error{BufferFull}!void {
            if (self.len >= self.buf.len) {
                self.truncated = true;
                self.dropped_instances +|= 1;
                if (self.overflow_policy == .truncate) return;
                return error.BufferFull;
            }
            var copy = inst;
            if (self.currentClip()) |cr| {
                if (copy.clipEnabled()) {
                    copy.clip_rect = intersectRects(copy.clip_rect, cr);
                } else {
                    copy.flags |= instance.Instance.FLAG_CLIP_ENABLED;
                    copy.clip_rect = cr;
                }
            }
            copy.z_order = self.len;
            copy.assertValid();
            self.buf[self.len] = copy;
            self.len += 1;
        }

        /// Emits regular-weight text through `self.atlas` respecting `self.overflow_policy` and
        /// `self.currentClip()`, mapping instance-buffer overflows to `error.BufferFull` (or
        /// recording exact omitted visible glyph counts in `.truncate` mode).
        pub fn emitText(
            self: *Self,
            text: []const u8,
            x: f32,
            y: f32,
            px_height: u16,
            color: theme.Color,
            clip_rect: ?[4]f32,
        ) CapacityError!void {
            const eff_clip: ?[4]f32 = if (clip_rect) |cr|
                (if (self.currentClip()) |cc| intersectRects(cc, cr) else cr)
            else
                self.currentClip();
            return self.emitTextChecked(text, x, y, px_height, color, eff_clip);
        }

        /// Emits styled text through `self.atlas` respecting `self.overflow_policy` and
        /// `self.currentClip()`, mapping instance-buffer overflows to `error.BufferFull` (or
        /// recording exact omitted visible glyph counts in `.truncate` mode).
        pub fn emitTextStyled(
            self: *Self,
            text: []const u8,
            x: f32,
            y: f32,
            style: atlas_mod.TextStyle,
            clip_rect: ?[4]f32,
        ) CapacityError!void {
            const eff_clip: ?[4]f32 = if (clip_rect) |cr|
                (if (self.currentClip()) |cc| intersectRects(cc, cr) else cr)
            else
                self.currentClip();
            return self.emitTextStyledChecked(text, x, y, style, eff_clip);
        }

        fn emitTextChecked(
            self: *Self,
            text: []const u8,
            x: f32,
            y: f32,
            px_height: u16,
            color: theme.Color,
            clip_rect: ?[4]f32,
        ) CapacityError!void {
            var omitted: u32 = 0;
            if (is_full) {
                self.atlas.emitTextCountingDropped(self.buf, &self.len, text, x, y, px_height, color, clip_rect, &omitted) catch |err| switch (err) {
                    error.InstanceBufferFull => {
                        self.truncated = true;
                        self.dropped_instances +|= omitted;
                        if (self.overflow_policy == .truncate) return;
                        return error.BufferFull;
                    },
                    error.AtlasEntriesFull => return error.AtlasEntriesFull,
                    error.AtlasPixelsFull => return error.AtlasPixelsFull,
                };
            } else {
                self.atlas.emitTextCountingDropped(self.buf, &self.len, text, x, y, px_height, color, clip_rect, &omitted) catch |err| switch (err) {
                    error.InstanceBufferFull => {
                        self.truncated = true;
                        self.dropped_instances +|= omitted;
                        if (self.overflow_policy == .truncate) return;
                        return error.BufferFull;
                    },
                };
            }
        }

        fn emitTextStyledChecked(
            self: *Self,
            text: []const u8,
            x: f32,
            y: f32,
            style: atlas_mod.TextStyle,
            clip_rect: ?[4]f32,
        ) CapacityError!void {
            var omitted: u32 = 0;
            if (is_full) {
                self.atlas.emitTextStyledCountingDropped(self.buf, &self.len, text, x, y, style, clip_rect, &omitted) catch |err| switch (err) {
                    error.InstanceBufferFull => {
                        self.truncated = true;
                        self.dropped_instances +|= omitted;
                        if (self.overflow_policy == .truncate) return;
                        return error.BufferFull;
                    },
                    error.AtlasEntriesFull => return error.AtlasEntriesFull,
                    error.AtlasPixelsFull => return error.AtlasPixelsFull,
                };
            } else {
                self.atlas.emitTextStyledCountingDropped(self.buf, &self.len, text, x, y, style, clip_rect, &omitted) catch |err| switch (err) {
                    error.InstanceBufferFull => {
                        self.truncated = true;
                        self.dropped_instances +|= omitted;
                        if (self.overflow_policy == .truncate) return;
                        return error.BufferFull;
                    },
                };
            }
        }

        /// Emits text inside box `(x, y, w, h)` using any of the 5 engine-level `Overflow` modes.
        pub fn textBox(
            self: *Self,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            text: []const u8,
            px_height: u16,
            color: theme.Color,
            overflow: Overflow,
            scroll_x: f32,
        ) !void {
            if (text.len == 0) return;
            if (!std.math.isFinite(x) or !std.math.isFinite(y) or !std.math.isFinite(w) or !std.math.isFinite(h)) return;
            if (overflow == .ellipsis and (w <= 0 or h <= 0)) return;
            assert(w >= 0.0 and h >= 0.0);

            const base_clip: ?[4]f32 = switch (overflow) {
                .visible => self.currentClip(),
                .clip, .ellipsis, .fit, .scroll => if (self.currentClip()) |cr|
                    intersectRects(cr, .{ x, y, w, h })
                else
                    [4]f32{ x, y, w, h },
            };

            switch (overflow) {
                .visible, .clip => {
                    try self.emitTextChecked(text, x, y, px_height, color, base_clip);
                },
                .scroll => {
                    const full_w = self.atlas.measureWidthWeighted(text, px_height, .regular);
                    const max_scroll = @max(0.0, full_w - w);
                    const clamped_scroll = std.math.clamp(scroll_x, 0.0, max_scroll);
                    try self.emitTextChecked(text, x - clamped_scroll, y, px_height, color, base_clip);
                },
                .fit => {
                    var fitted_px: u16 = atlas_mod.clampFontPxHeight(px_height);
                    const min_h_f: f32 = @floatFromInt(atlas_mod.MIN_FONT_PX_HEIGHT);
                    const max_h_f: f32 = @floatFromInt(atlas_mod.MAX_FONT_PX_HEIGHT);
                    const h_cap_f: f32 = if (std.math.isFinite(h))
                        std.math.clamp(@floor(h), min_h_f, max_h_f)
                    else
                        max_h_f;
                    const h_cap: u16 = @intFromFloat(h_cap_f);
                    if (fitted_px > h_cap) fitted_px = h_cap;
                    const full_w = self.atlas.measureWidthWeighted(text, fitted_px, .regular);
                    if (full_w > w and w > 4.0) {
                        const ratio = w / full_w;
                        const est: u16 = @max(atlas_mod.MIN_FONT_PX_HEIGHT, @as(u16, @intFromFloat(@floor(@as(f32, @floatFromInt(fitted_px)) * ratio))));
                        fitted_px = est;
                        while (fitted_px > atlas_mod.MIN_FONT_PX_HEIGHT and self.atlas.measureWidthWeighted(text, fitted_px, .regular) > w) {
                            fitted_px -= 1;
                        }
                    }
                    const y_off = if (std.math.isFinite(h)) @max(0.0, (h - @as(f32, @floatFromInt(fitted_px))) * 0.5) else 0.0;
                    try self.emitTextChecked(text, x, y + y_off, fitted_px, color, base_clip);
                },
                .ellipsis => {
                    if (base_clip) |clip| {
                        if (clip[2] <= 0 or clip[3] <= 0) return;
                    }
                    const full_w = self.atlas.measureWidthWeighted(text, px_height, .regular);
                    if (full_w <= w) {
                        try self.emitTextChecked(text, x, y, px_height, color, base_clip);
                        return;
                    }
                    const dots = "...";
                    const dots_w = self.atlas.measureWidthWeighted(dots, px_height, .regular);
                    if (dots_w >= w) {
                        // Narrow pills can still show one or two whole dots.
                        var marker: []const u8 = dots;
                        var marker_w = dots_w;
                        while (marker_w > w) {
                            if (marker.len == 1) return;
                            marker = marker[0 .. marker.len - 1];
                            marker_w = self.atlas.measureWidthWeighted(marker, px_height, .regular);
                        }
                        try self.emitTextChecked(marker, x, y, px_height, color, base_clip);
                        return;
                    }
                    var acc: f32 = 0.0;
                    var keep: usize = 0;
                    var prev_cp: ?u21 = null;
                    while (keep < text.len) {
                        const step = atlas_mod.decodeOneUtf8(text[keep..]);
                        const cw = self.atlas.measurePairAdvanceWeighted(prev_cp, step.cp, px_height, .regular);
                        if (acc + cw + dots_w > w) break;
                        acc += cw;
                        prev_cp = step.cp;
                        keep += step.len;
                    }
                    try self.emitTextChecked(text[0..keep], x, y, px_height, color, base_clip);
                    try self.emitTextChecked(dots, x + acc, y, px_height, color, base_clip);
                },
            }
        }

        /// Emits styled single-line text at `(x, y)` using `style` (`FontFamily`, `FontWeight`, `px_height`, `tracking_px`).
        pub fn textStyled(
            self: *Self,
            x: f32,
            y: f32,
            text: []const u8,
            style: atlas_mod.TextStyle,
        ) !f32 {
            try self.emitTextStyledChecked(text, x, y, style, self.currentClip());
            return self.atlas.measureTextStyled(text, style);
        }

        /// Word-wraps `text` across multiple lines within `(max_w, max_h)` using `style`,
        /// guaranteeing zero vertical glyph overlap and returning `[measured_w, measured_h]`.
        pub fn paragraph(
            self: *Self,
            x: f32,
            y: f32,
            max_w: f32,
            max_h: f32,
            text: []const u8,
            style: atlas_mod.TextStyle,
            max_lines: u16,
        ) ![2]f32 {
            if (text.len == 0 or max_w <= 4.0 or max_h <= 4.0 or max_lines == 0) return .{ 0.0, 0.0 };
            var eff_style = style;
            eff_style.px_height = atlas_mod.clampFontPxHeight(style.px_height);
            const line_h = @max(@as(f32, @floatFromInt(eff_style.px_height)) + 4.0, eff_style.lineHeightPx());
            const clip = if (self.currentClip()) |cr|
                intersectRects(cr, .{ x, y, max_w, max_h })
            else
                [4]f32{ x, y, max_w, max_h };

            var pos: usize = 0;
            var line_idx: u16 = 0;
            var cur_y: f32 = y;
            var widest: f32 = 0.0;

            while (pos < text.len and line_idx < max_lines) {
                if (cur_y + @as(f32, @floatFromInt(eff_style.px_height)) > y + max_h + 0.5) break;
                while (pos < text.len and text[pos] == ' ') pos += 1;
                if (pos >= text.len) break;

                var best_end: usize = pos;
                var scan: usize = pos;
                var last_word_end: usize = pos;
                var run_w: f32 = 0.0;
                var prev_cp: ?u21 = null;
                while (scan < text.len) {
                    if (text[scan] == '\n') {
                        best_end = scan;
                        break;
                    }
                    const step = atlas_mod.decodeOneUtf8(text[scan..]);
                    const next_scan = scan + step.len;
                    run_w += self.atlas.measureCodepointStep(prev_cp, step.cp, eff_style);
                    if (run_w > max_w and next_scan > pos + step.len) {
                        best_end = if (last_word_end > pos) last_word_end else scan;
                        break;
                    }
                    best_end = next_scan;
                    if (text[scan] == ' ') last_word_end = scan;
                    prev_cp = step.cp;
                    scan = next_scan;
                }
                const line_slice = std.mem.trimEnd(u8, text[pos..best_end], " ");
                if (line_slice.len > 0) {
                    try self.emitTextStyledChecked(line_slice, x, cur_y, eff_style, clip);
                    const lw = self.atlas.measureTextStyled(line_slice, eff_style);
                    if (lw > widest) widest = lw;
                }
                pos = best_end;
                if (pos < text.len and text[pos] == '\n') {
                    pos += 1;
                } else if (pos < text.len and text[pos] == ' ') {
                    while (pos < text.len and text[pos] == ' ') pos += 1;
                    if (pos < text.len and text[pos] == '\n') pos += 1;
                }
                cur_y += line_h;
                line_idx += 1;
            }
            return .{ widest, cur_y - y };
        }

        /// Emits a `Kind.image` textured quad with aspect-correct `fit` (`.stretch`, `.cover`, `.contain`),
        /// rounded-corner SDF clipping (`corner_radius`), tint color, and optional border ring.
        pub fn imageQuad(
            self: *Self,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            entry: *const image_atlas_mod.ImageEntry,
            fit: image_atlas_mod.ImageFit,
            corner_radius: f32,
            tint: theme.Color,
            border_color: theme.Color,
            border_width: f32,
            node_id: u32,
        ) !void {
            return self.imageQuadBlended(x, y, w, h, entry, fit, .normal, corner_radius, tint, border_color, border_width, node_id);
        }

        /// Emits a `Kind.image` textured quad with explicit compositing `blend` (`.normal` or `.multiply`).
        pub fn imageQuadBlended(
            self: *Self,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            entry: *const image_atlas_mod.ImageEntry,
            fit: image_atlas_mod.ImageFit,
            blend: image_atlas_mod.ImageBlend,
            corner_radius: f32,
            tint: theme.Color,
            border_color: theme.Color,
            border_width: f32,
            node_id: u32,
        ) !void {
            const fitted = image_atlas_mod.computeFittedImageQuad(.{ x, y, w, h }, entry, fit);
            if (fitted.rect[2] <= 0.0 or fitted.rect[3] <= 0.0) return;
            try self.push(fitted.toInstanceWithBlend(blend, corner_radius, tint, border_color, border_width, self.currentClip(), node_id, self.len));
        }

        /// Emits an outer keyboard-navigation focus ring around `(x, y, w, h)`.
        pub fn focusRing(self: *Self, x: f32, y: f32, w: f32, h: f32, radius: f32, color: theme.Color) !void {
            try self.push(.{
                .rect = .{ x - 2.0, y - 2.0, w + 4.0, h + 4.0 },
                .radii = .{ radius + 2.0, radius + 2.0, radius + 2.0, radius + 2.0 },
                .fill_rgba = .{ 0.0, 0.0, 0.0, 0.0 },
                .border_rgba = .{ color[0], color[1], color[2], 0.85 },
                .border_width = 2.0,
            });
        }

        /// Emits a simple rounded rectangle with fill, optional border, and corner radius.
        pub fn rect(
            self: *Self,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            fill: theme.Color,
            border: theme.Color,
            border_w: f32,
            radius: f32,
        ) !void {
            try self.rectId(x, y, w, h, fill, border, border_w, radius, 0);
        }

        /// Emits a rounded rectangle tagged with `node_id` for `hit_test.hitTestInstances` picking.
        pub fn rectId(
            self: *Self,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            fill: theme.Color,
            border: theme.Color,
            border_w: f32,
            radius: f32,
            node_id: u32,
        ) !void {
            try self.push(.{
                .rect = .{ x, y, w, h },
                .radii = .{ radius, radius, radius, radius },
                .fill_rgba = fill,
                .border_rgba = border,
                .border_width = border_w,
                .node_id = node_id,
            });
        }

        /// Emits an interactive button with pointer cursor registration, hit-test `node_id`,
        /// rounded background/border, and centered label text with ellipsis overflow.
        pub fn button(
            self: *Self,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            label: []const u8,
            px_height: u16,
            fill: theme.Color,
            border: theme.Color,
            text_color: theme.Color,
            radius: f32,
            node_id: u32,
        ) !void {
            try self.rectId(x, y, w, h, fill, border, if (border[3] > 0.01) 1.0 else 0.0, radius, node_id);
            self.registerCursor(x, y, w, h, .pointer);
            const eff_px = atlas_mod.clampFontPxHeight(px_height);
            if (label.len > 0 and w > 8.0 and h >= @as(f32, @floatFromInt(eff_px))) {
                const pad_x: f32 = 8.0;
                const avail_w = @max(0.0, w - pad_x * 2.0);
                const tw = self.atlas.measureWidthWeighted(label, eff_px, .regular);
                const tx = if (tw < avail_w) x + (w - tw) * 0.5 else x + pad_x;
                const ty = y + (h - @as(f32, @floatFromInt(eff_px))) * 0.5;
                try self.textBox(tx, ty, avail_w, @floatFromInt(eff_px), label, eff_px, text_color, .ellipsis, 0.0);
            }
        }

        pub fn card(self: *Self, x: f32, y: f32, w: f32, h: f32, radius: f32, glass: bool) !void {
            try self.push(.{
                .rect = .{ x, y, w, h },
                .radii = .{ radius, radius, radius, radius },
                .fill_rgba = if (glass) .{ self.tokens.surface[0], self.tokens.surface[1], self.tokens.surface[2], 0.58 } else self.tokens.surface,
                .border_rgba = self.tokens.border,
                .shadow_rgba = self.tokens.shadow,
                .border_width = 1.2,
                .shadow_blur = if (glass) 12.0 else 8.0,
                .shadow_offset_y = if (glass) 0.0 else 3.0,
                .kind = @backingInt(if (glass) instance.Kind.backdrop_blur else instance.Kind.rect),
                .flags = if (glass) instance.Instance.FLAG_SPECULAR_RIM else 0,
            });
        }

        /// Hard-offset flat shadow card for bold graphic / zine layouts.
        pub fn hardShadowCard(
            self: *Self,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            radius: f32,
            fill: theme.Color,
            border: theme.Color,
            shadow: theme.Color,
            ox: f32,
            oy: f32,
            border_w: f32,
        ) !void {
            try self.push(.{
                .rect = .{ x + ox, y + oy, w, h },
                .radii = .{ radius, radius, radius, radius },
                .fill_rgba = shadow,
            });
            try self.push(.{
                .rect = .{ x, y, w, h },
                .radii = .{ radius, radius, radius, radius },
                .fill_rgba = fill,
                .border_rgba = border,
                .border_width = border_w,
            });
        }

        pub fn badge(self: *Self, x: f32, y: f32, label: []const u8, accent: theme.Color) !void {
            const tw = self.atlas.measureWidthWeighted(label, 12, .regular);
            const w = tw + 20.0;
            try self.push(.{
                .rect = .{ x, y, w, 24.0 },
                .radii = .{ 12, 12, 12, 12 },
                .fill_rgba = .{ accent[0], accent[1], accent[2], 0.18 },
                .border_rgba = .{ accent[0], accent[1], accent[2], 0.75 },
                .border_width = 1.0,
            });
            try self.textBox(x + 10.0, y + 6.0, tw + 2.0, 14.0, label, 12, accent, .visible, 0.0);
        }

        pub fn toggleSwitch(self: *Self, x: f32, y: f32, progress: f32, active_color: theme.Color) !void {
            const v = std.math.clamp(progress, 0.0, 1.0);
            const off = self.tokens.control_off;
            const track_col: theme.Color = .{
                off[0] + (active_color[0] - off[0]) * v,
                off[1] + (active_color[1] - off[1]) * v,
                off[2] + (active_color[2] - off[2]) * v,
                1.0,
            };
            self.registerCursor(x, y, 48.0, 26.0, .pointer);
            try self.push(.{
                .rect = .{ x, y, 48.0, 26.0 },
                .radii = .{ 13, 13, 13, 13 },
                .fill_rgba = track_col,
                .border_rgba = self.tokens.border,
                .border_width = 1.0,
            });
            try self.push(.{
                .rect = .{ x + 3.0 + progress * 22.0, y + 3.0, 20.0, 20.0 },
                .radii = .{ 10, 10, 10, 10 },
                .fill_rgba = self.tokens.knob,
                .shadow_rgba = self.tokens.shadow,
                .shadow_blur = 4.0,
                .shadow_offset_y = 1.5,
            });
        }

        pub fn progressBar(self: *Self, x: f32, y: f32, w: f32, h: f32, ratio: f32, c0: theme.Color, c1: theme.Color) !void {
            const r = h * 0.5;
            const clamped = std.math.clamp(ratio, 0.0, 1.0);
            try self.push(.{
                .rect = .{ x, y, w, h },
                .radii = .{ r, r, r, r },
                .fill_rgba = self.tokens.surface_elevated,
            });
            const fill_w = w * clamped;
            if (fill_w > 0.5) {
                try self.push(.{
                    .rect = .{ x, y, fill_w, h },
                    .radii = .{ r, r, r, r },
                    .fill_rgba = c0,
                    .border_rgba = c1,
                    .flags = instance.Instance.FLAG_GRADIENT,
                });
            }
        }

        pub fn radialGauge(self: *Self, cx: f32, cy: f32, radius: f32, thickness: f32, ratio: f32, color: theme.Color) !void {
            const clamped = std.math.clamp(ratio, 0.0, 1.0);
            try self.push(.{
                .rect = .{ cx, cy, radius, thickness },
                .radii = .{ 0.0, std.math.pi * 2.0, 0.0, 0.0 },
                .fill_rgba = .{ 1.0, 1.0, 1.0, 0.10 },
                .kind = @backingInt(instance.Kind.arc),
            });
            if (clamped > 0.001) {
                try self.push(.{
                    .rect = .{ cx, cy, radius, thickness },
                    .radii = .{ -std.math.pi * 0.5, clamped * std.math.pi * 2.0, 6.0, 0.0 },
                    .fill_rgba = color,
                    .shadow_rgba = .{ color[0], color[1], color[2], 0.45 },
                    .kind = @backingInt(instance.Kind.arc),
                });
            }
        }

        pub const LayoutScope = struct {
            builder: *Self,
            entered_depth: u32,

            pub fn slot(scope: LayoutScope, item_w: f32, item_h: f32) [4]f32 {
                return scope.builder.nextSlot(item_w, item_h);
            }

            pub fn space(scope: LayoutScope, size: f32) void {
                scope.builder.spacer(size);
            }

            pub fn end(scope: LayoutScope) void {
                const cur: u32 = @as(u32, scope.builder.layout_depth) + @as(u32, scope.builder.layout_overflow_depth);
                if (scope.entered_depth > 0 and cur >= scope.entered_depth) {
                    scope.builder.endStack();
                }
            }
        };

        pub fn setTheme(self: *Self, tokens: *const theme.ThemeTokens) void {
            self.tokens = tokens;
        }

        pub fn withTheme(self: *Self, tokens: *const theme.ThemeTokens) *const theme.ThemeTokens {
            const prev = self.tokens;
            self.tokens = tokens;
            return prev;
        }

        pub fn vstack(self: *Self, x: f32, y: f32, w: f32, h: f32, padding: f32, gap: f32) LayoutScope {
            self.beginVStack(x, y, w, h, padding, gap);
            return .{ .builder = self, .entered_depth = @as(u32, self.layout_depth) + @as(u32, self.layout_overflow_depth) };
        }

        pub fn hstack(self: *Self, x: f32, y: f32, w: f32, h: f32, padding: f32, gap: f32) LayoutScope {
            self.beginHStack(x, y, w, h, padding, gap);
            return .{ .builder = self, .entered_depth = @as(u32, self.layout_depth) + @as(u32, self.layout_overflow_depth) };
        }

        pub fn nextCard(self: *Self, h: f32, radius: f32, glass: bool) ![4]f32 {
            const r = self.nextSlot(0.0, h);
            try self.card(r[0], r[1], r[2], r[3], radius, glass);
            return r;
        }

        pub fn nextText(self: *Self, h: f32, text: []const u8, px_height: u16, color: theme.Color) ![4]f32 {
            const r = self.nextSlot(0.0, h);
            try self.textBox(r[0], r[1], r[2], r[3], text, px_height, color, .ellipsis, 0.0);
            return r;
        }

        pub fn stateButton(self: *Self, x: f32, y: f32, w: f32, h: f32, id: u32, label: []const u8, active: bool, hovered: bool) !void {
            const fill = if (active)
                self.tokens.accent
            else if (hovered)
                self.tokens.surface_elevated
            else
                self.tokens.surface;
            const border = if (active) self.tokens.accent else self.tokens.border;
            const text_col = if (active) self.tokens.knob else self.tokens.text_primary;
            try self.button(x, y, w, h, label, 13, fill, border, text_col, 8.0, id);
        }

        pub fn nextButton(self: *Self, w: f32, h: f32, id: u32, label: []const u8, active: bool, hovered: bool) ![4]f32 {
            const r = self.nextSlot(w, h);
            try self.stateButton(r[0], r[1], r[2], r[3], id, label, active, hovered);
            return r;
        }

        pub fn nextProgressBar(self: *Self, h: f32, ratio: f32, c0: theme.Color, c1: theme.Color) ![4]f32 {
            const r = self.nextSlot(0.0, h);
            try self.progressBar(r[0], r[1], r[2], r[3], ratio, c0, c1);
            return r;
        }

        pub fn listRow(
            self: *Self,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            id: u32,
            title: []const u8,
            subtitle: []const u8,
            trailing: []const u8,
            active: bool,
            hovered: bool,
        ) !void {
            if (id != 0) self.registerCursor(x, y, w, h, .pointer);
            const fill = if (active)
                theme.Color{ self.tokens.accent[0], self.tokens.accent[1], self.tokens.accent[2], 0.16 }
            else if (hovered)
                self.tokens.surface_elevated
            else
                self.tokens.surface;
            const border = if (active) self.tokens.accent else self.tokens.border;
            try self.push(.{
                .rect = .{ x, y, w, h },
                .radii = .{ 10, 10, 10, 10 },
                .fill_rgba = fill,
                .border_rgba = border,
                .border_width = if (active) 1.6 else 1.0,
                .node_id = id,
            });

            const pad_x: f32 = 12.0;
            const trailing_w: f32 = if (trailing.len > 0) @min(w * 0.35, self.atlas.measureWidthWeighted(trailing, 11, .regular) + 22.0) else 0.0;
            const text_w = @max(16.0, w - pad_x * 2.0 - if (trailing_w > 0.0) trailing_w + 8.0 else 0.0);

            if (subtitle.len > 0) {
                const title_y = y + @max(6.0, (h - 32.0) * 0.5);
                try self.textBox(x + pad_x, title_y, text_w, 16.0, title, 14, self.tokens.text_primary, .ellipsis, 0.0);
                try self.textBox(x + pad_x, title_y + 18.0, text_w, 14.0, subtitle, 12, self.tokens.text_muted, .ellipsis, 0.0);
            } else {
                const title_y = y + @max(4.0, (h - 16.0) * 0.5);
                try self.textBox(x + pad_x, title_y, text_w, 16.0, title, 14, self.tokens.text_primary, .ellipsis, 0.0);
            }

            if (trailing.len > 0) {
                const tx = x + w - pad_x - trailing_w;
                const ty = y + @max(4.0, (h - 22.0) * 0.5);
                try self.push(.{
                    .rect = .{ tx, ty, trailing_w, 22.0 },
                    .radii = .{ 11, 11, 11, 11 },
                    .fill_rgba = self.tokens.surface_elevated,
                    .border_rgba = self.tokens.border,
                    .border_width = 1.0,
                    .node_id = id,
                });
                try self.textBox(tx + 8.0, ty + 5.0, @max(8.0, trailing_w - 16.0), 12.0, trailing, 11, self.tokens.text_muted, .ellipsis, 0.5);
            }
        }

        pub fn nextListRow(
            self: *Self,
            h: f32,
            id: u32,
            title: []const u8,
            subtitle: []const u8,
            trailing: []const u8,
            active: bool,
            hovered: bool,
        ) ![4]f32 {
            const r = self.nextSlot(0.0, h);
            try self.listRow(r[0], r[1], r[2], r[3], id, title, subtitle, trailing, active, hovered);
            return r;
        }

        pub fn tabBar(
            self: *Self,
            x: f32,
            y: f32,
            w: f32,
            h: f32,
            base_id: u32,
            labels: []const []const u8,
            active_index: usize,
            hovered_id: ?u32,
        ) !void {
            if (labels.len > 0 and labels.len - 1 > @as(usize, std.math.maxInt(u32) - base_id)) {
                return error.IdOverflow;
            }
            try self.push(.{
                .rect = .{ x, y, w, h },
                .radii = .{ 12, 12, 12, 12 },
                .fill_rgba = self.tokens.surface_elevated,
                .border_rgba = self.tokens.border,
                .border_width = 1.0,
            });
            if (labels.len == 0) return;

            const pad: f32 = 4.0;
            const gap: f32 = 4.0;
            const inner_w = @max(1.0, w - pad * 2.0);
            const count_f: f32 = @floatFromInt(labels.len);
            const total_gap = gap * @as(f32, @floatFromInt(labels.len - 1));
            const tab_w = @max(16.0, (inner_w - total_gap) / count_f);
            const tab_h = @max(16.0, h - pad * 2.0);

            for (labels, 0..) |label, idx| {
                const tx = x + pad + @as(f32, @floatFromInt(idx)) * (tab_w + gap);
                const ty = y + pad;
                const tid: u32 = base_id + @as(u32, @intCast(idx));
                const is_active = idx == active_index;
                const is_hovered = hovered_id != null and hovered_id.? == tid;
                self.registerCursor(tx, ty, tab_w, tab_h, .pointer);
                try self.push(.{
                    .rect = .{ tx, ty, tab_w, tab_h },
                    .radii = .{ 8, 8, 8, 8 },
                    .fill_rgba = if (is_active)
                        self.tokens.accent
                    else if (is_hovered)
                        self.tokens.surface
                    else
                        .{ 0, 0, 0, 0 },
                    .node_id = tid,
                });
                const text_col = if (is_active) self.tokens.knob else self.tokens.text_primary;
                try self.textBox(tx + 6.0, ty + @max(2.0, (tab_h - 14.0) * 0.5), @max(8.0, tab_w - 12.0), 14.0, label, 12, text_col, .ellipsis, 0.5);
            }
        }

        pub fn nextTabBar(
            self: *Self,
            h: f32,
            base_id: u32,
            labels: []const []const u8,
            active_index: usize,
            hovered_id: ?u32,
        ) ![4]f32 {
            const r = self.nextSlot(0.0, h);
            try self.tabBar(r[0], r[1], r[2], r[3], base_id, labels, active_index, hovered_id);
            return r;
        }
    };
}

pub const DrawBuilder = DrawBuilderFor(*atlas_mod.GlyphAtlas);
pub const HeadlessDrawBuilder = DrawBuilderFor(atlas_mod.MetricGlyphAtlas);

pub const VStack = struct {
    pub fn begin(ui: anytype, x: f32, y: f32, w: f32, h: f32, padding: f32, gap: f32) @TypeOf(ui.*).LayoutScope {
        return ui.vstack(x, y, w, h, padding, gap);
    }
};

pub const HStack = struct {
    pub fn begin(ui: anytype, x: f32, y: f32, w: f32, h: f32, padding: f32, gap: f32) @TypeOf(ui.*).LayoutScope {
        return ui.hstack(x, y, w, h, padding, gap);
    }
};

pub const Card = struct {
    pub fn draw(ui: anytype, x: f32, y: f32, w: f32, h: f32, radius: f32, glass: bool) !void {
        return ui.card(x, y, w, h, radius, glass);
    }
    pub fn auto(ui: anytype, h: f32, radius: f32, glass: bool) ![4]f32 {
        return ui.nextCard(h, radius, glass);
    }
};

pub const ListRow = struct {
    pub fn draw(
        ui: anytype,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        id: u32,
        title: []const u8,
        subtitle: []const u8,
        trailing: []const u8,
        active: bool,
        hovered: bool,
    ) !void {
        return ui.listRow(x, y, w, h, id, title, subtitle, trailing, active, hovered);
    }
    pub fn auto(
        ui: anytype,
        h: f32,
        id: u32,
        title: []const u8,
        subtitle: []const u8,
        trailing: []const u8,
        active: bool,
        hovered: bool,
    ) ![4]f32 {
        return ui.nextListRow(h, id, title, subtitle, trailing, active, hovered);
    }
};

pub const TabBar = struct {
    pub fn draw(
        ui: anytype,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        base_id: u32,
        labels: []const []const u8,
        active_index: usize,
        hovered_id: ?u32,
    ) !void {
        return ui.tabBar(x, y, w, h, base_id, labels, active_index, hovered_id);
    }
    pub fn auto(
        ui: anytype,
        h: f32,
        base_id: u32,
        labels: []const []const u8,
        active_index: usize,
        hovered_id: ?u32,
    ) ![4]f32 {
        return ui.nextTabBar(h, base_id, labels, active_index, hovered_id);
    }
};

pub const ProgressBar = struct {
    pub fn draw(ui: anytype, x: f32, y: f32, w: f32, h: f32, ratio: f32, c0: theme.Color, c1: theme.Color) !void {
        return ui.progressBar(x, y, w, h, ratio, c0, c1);
    }
    pub fn auto(ui: anytype, h: f32, ratio: f32, c0: theme.Color, c1: theme.Color) ![4]f32 {
        return ui.nextProgressBar(h, ratio, c0, c1);
    }
};

/// Exact compile-time byte footprint of `HeadlessDrawBuilder`.
pub const HEADLESS_DRAW_BUILDER_BYTES: usize = @sizeOf(HeadlessDrawBuilder);
comptime {
    if (HEADLESS_DRAW_BUILDER_BYTES >= 16 * 1024) @compileError("HeadlessDrawBuilder exceeded 16 KiB stack budget");
}

/// Exact compile-time byte footprint of `DrawBuilder`.
pub const DRAW_BUILDER_BYTES: usize = @sizeOf(DrawBuilder);
comptime {
    if (DRAW_BUILDER_BYTES > 16 * 1024) @compileError("DrawBuilder exceeded 16 KiB stack budget");
}

test "kit draw builder composes card, badge, toggle, clip stack, overflow modes, and cursor hit-testing" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [256]instance.Instance = @splat(.{});
    const dark = theme.resolve(true);
    var ui = DrawBuilder.init(&buf, dark, ga);

    try ui.card(10, 10, 260, 160, 16, true);
    try ui.rect(16, 178, 120, 28, dark.surface, dark.border, 1.0, 6.0);
    try ui.button(144, 178, 96, 28, "Apply", 12, dark.accent, dark.border, dark.text_primary, 6.0, 77);
    try ui.badge(24, 24, "LIVE", dark.success);
    try ui.toggleSwitch(200, 24, 0.85, dark.accent);
    try ui.progressBar(24, 72, 220, 10, 0.65, dark.accent, dark.success);
    try ui.radialGauge(80, 124, 24, 5, 0.9, dark.accent);

    // Nested scissor clip stack intersects child clip into parent.
    ui.pushClip(.{ 20, 20, 100, 100 });
    ui.pushClip(.{ 50, 50, 120, 120 });
    const c = ui.currentClip().?;
    try std.testing.expectEqual(@as(f32, 50.0), c[0]);
    try std.testing.expectEqual(@as(f32, 70.0), c[2]);
    try ui.textBox(54, 54, 60, 18, "LONG OVERFLOWING TEXT", 14, dark.text_primary, .ellipsis, 0.0);
    try ui.textBox(54, 76, 60, 18, "FIT THIS LABEL", 20, dark.text_primary, .fit, 0.0);
    ui.popClip();
    ui.popClip();
    try std.testing.expect(ui.currentClip() == null);

    // Semantic cursor resolution.
    try std.testing.expectEqual(CursorKind.pointer, ui.resolveCursor(215, 34));
    try std.testing.expectEqual(CursorKind.default, ui.resolveCursor(5, 5));
}

test "kit declarative VStack/HStack/Grid layout stacks and paragraph wrapping" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [512]instance.Instance = @splat(.{});
    const dark = theme.resolve(true);
    var ui = DrawBuilder.init(&buf, dark, ga);

    ui.beginVStack(16, 16, 420, 320, 12, 10);
    const header_slot = ui.nextSlot(0, 32);
    try ui.rectId(header_slot[0], header_slot[1], header_slot[2], header_slot[3], dark.surface, dark.border, 1.0, 8.0, 100);

    ui.beginHStack(header_slot[0], header_slot[1] + 42.0, header_slot[2], 32, 0, 8);
    const left_btn = ui.nextSlot(120, 0);
    const right_btn = ui.nextSlot(120, 0);
    try std.testing.expect(right_btn[0] > left_btn[0] + left_btn[2]);
    ui.endStack();

    ui.spacer(42.0);
    const para_slot = ui.nextSlot(0, 56);
    const para_dim = try ui.paragraph(
        para_slot[0],
        para_slot[1],
        para_slot[2],
        para_slot[3],
        "Declarative layout stacks eliminate manual pixel offset math while keeping zero-allocation determinism.",
        .{ .family = .ui_sans, .weight = .regular, .px_height = 12, .color = dark.text_primary },
        3,
    );
    try std.testing.expect(para_dim[0] > 40.0 and para_dim[1] >= 16.0);
    try ui.focusRing(para_slot[0], para_slot[1], para_slot[2], para_slot[3], 6.0, dark.accent);

    ui.beginGrid(16, 200, 420, 120, 3, 8, 8);
    const g0 = ui.nextSlot(0, 40);
    const g1 = ui.nextSlot(0, 40);
    const g2 = ui.nextSlot(0, 40);
    const g3 = ui.nextSlot(0, 40);
    try std.testing.expect(g1[0] > g0[0]);
    try std.testing.expect(g2[0] > g1[0]);
    try std.testing.expect(g3[1] > g0[1]);
    ui.endStack();

    ui.endStack();
    try std.testing.expect(ui.len > 15);
}

test "kit DrawBuilder unifies shape and glyph capacity errors and supports graceful truncation" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.initInPlace();

    const tokens = theme.resolve(true);
    var tiny_buf: [2]instance.Instance = undefined;

    // 1. Default error_on_full mode maps both shape and glyph overflows to error.BufferFull.
    var ui_err = DrawBuilder.init(&tiny_buf, tokens, ga);
    try ui_err.rect(0, 0, 40, 20, tokens.surface, tokens.border, 1.0, 4.0);
    try std.testing.expectError(
        error.BufferFull,
        ui_err.textBox(4, 4, 80, 14, "ABCD", 12, tokens.text_primary, .visible, 0.0),
    );
    try std.testing.expect(ui_err.truncated);

    ui_err = DrawBuilder.init(&tiny_buf, tokens, ga);
    try ui_err.rect(0, 0, 40, 20, tokens.surface, tokens.border, 1.0, 4.0);
    try ui_err.rect(44, 0, 40, 20, tokens.surface, tokens.border, 1.0, 4.0);
    try std.testing.expectError(
        error.BufferFull,
        ui_err.rect(88, 0, 40, 20, tokens.surface, tokens.border, 1.0, 4.0),
    );
    try std.testing.expectError(
        error.BufferFull,
        ui_err.textStyled(4, 4, "Hi", .{ .px_height = 12, .color = tokens.text_primary }),
    );

    // 2. Truncating mode drops excess shapes and glyphs cleanly and counts exact omitted visible glyphs.
    // tiny_buf has 2 slots: rect takes slot 0, 'A' takes slot 1; 'B','C','D','E','F','G' (6 glyphs; spaces skipped) + trailing rect (1) = 7 dropped.
    var ui_trunc = DrawBuilder.initTruncating(&tiny_buf, tokens, ga);
    try ui_trunc.rect(0, 0, 40, 20, tokens.surface, tokens.border, 1.0, 4.0);
    try ui_trunc.textBox(4, 4, 80, 14, "A B CDEFG", 12, tokens.text_primary, .visible, 0.0);
    try ui_trunc.rect(88, 0, 40, 20, tokens.surface, tokens.border, 1.0, 4.0);
    try std.testing.expectEqual(@as(u32, 2), ui_trunc.len);
    try std.testing.expect(ui_trunc.truncated);
    try std.testing.expectEqual(@as(u32, 7), ui_trunc.dropped_instances);
}

test "kit.hitTest and DrawBuilder.hitTest resolve rectId items with clip and modal occlusion" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.initInPlace();

    var buf: [32]instance.Instance = @splat(.{});
    const dark = theme.resolve(true);
    var ui = DrawBuilder.init(&buf, dark, ga);

    try ui.rectId(10, 10, 120, 40, dark.surface, dark.border, 1.0, 6.0, 101);
    ui.pushClip(.{ 20, 10, 40, 40 });
    try ui.rectId(20, 15, 100, 30, dark.accent, dark.border, 1.0, 4.0, 202);
    ui.popClip();
    try ui.rect(100, 10, 40, 40, .{ 0.1, 0.1, 0.1, 1.0 }, .{ 0, 0, 0, 0 }, 0.0, 0.0);

    try std.testing.expectEqual(@as(?u32, 202), ui.hitTest(35, 25));
    try std.testing.expectEqual(@as(?u32, 202), hitTest(ui.slice(), 35, 25));
    try std.testing.expectEqual(@as(?u32, 101), ui.hitTest(80, 25));
    try std.testing.expectEqual(@as(?u32, null), ui.hitTest(115, 25));
    try std.testing.expectEqual(@as(?u32, null), ui.hitTest(std.math.nan(f32), 25));
}

test "kit HeadlessDrawBuilder matches DrawBuilder geometry and preserves DrawBuilder.atlas *GlyphAtlas compatibility" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.initInPlace();

    const dark = theme.resolve(true);
    var full_buf: [256]instance.Instance = @splat(.{});
    var headless_buf: [256]instance.Instance = @splat(.{});

    // Source compatibility: direct struct initialization and direct *GlyphAtlas field access.
    var full_ui: DrawBuilder = .{
        .buf = &full_buf,
        .tokens = dark,
        .atlas = ga,
    };
    const full_atlas_ptr: *atlas_mod.GlyphAtlas = full_ui.atlas;
    try std.testing.expect(!full_atlas_ptr.hasLoadedFace(.regular));
    full_ui.atlas.kerning_enabled = true;

    var headless_ui: HeadlessDrawBuilder = DrawBuilder.initHeadless(&headless_buf, dark);
    try std.testing.expectEqual(@sizeOf(DrawBuilder), DRAW_BUILDER_BYTES);
    try std.testing.expectEqual(@sizeOf(HeadlessDrawBuilder), HEADLESS_DRAW_BUILDER_BYTES);
    try std.testing.expect(DRAW_BUILDER_BYTES < 16 * 1024);
    try std.testing.expect(HEADLESS_DRAW_BUILDER_BYTES < 16 * 1024);

    const buildScene = struct {
        fn run(ui: anytype, tokens: *const theme.ThemeTokens) !void {
            ui.beginVStack(12, 12, 360, 260, 10, 8);
            const s0 = ui.nextSlot(0, 40);
            try ui.card(s0[0], s0[1], s0[2], s0[3], 8.0, false);
            try ui.textBox(s0[0] + 10, s0[1] + 10, s0[2] - 20, 20, "AVATAR Headless ✓", 14, tokens.text_primary, .ellipsis, 0.0);

            const s1 = ui.nextSlot(180, 36);
            try ui.button(s1[0], s1[1], s1[2], s1[3], "Deploy →", 13, tokens.accent, tokens.border, tokens.bg, 6.0, 77);

            const s2 = ui.nextSlot(0, 80);
            _ = try ui.paragraph(
                s2[0],
                s2[1],
                s2[2],
                s2[3],
                "Compact metric-only mode avoids heap-allocating GlyphAtlas during layout verification.",
                .{ .family = .ui_sans, .weight = .regular, .px_height = 12, .color = tokens.text_primary },
                3,
            );
            ui.endStack();
        }
    }.run;

    try buildScene(&full_ui, dark);
    try buildScene(&headless_ui, dark);

    try std.testing.expectEqual(full_ui.len, headless_ui.len);
    try std.testing.expectEqual(full_ui.hitTest(40, 80), headless_ui.hitTest(40, 80));
    for (full_ui.slice(), headless_ui.slice()) |fi, hi| {
        try std.testing.expectEqualSlices(f32, &fi.rect, &hi.rect);
        try std.testing.expectEqualSlices(f32, &fi.clip_rect, &hi.clip_rect);
        try std.testing.expectEqual(fi.kind, hi.kind);
        try std.testing.expectEqual(fi.flags, hi.flags);
        try std.testing.expectEqual(fi.node_id, hi.node_id);
        try std.testing.expectEqual(fi.z_order, hi.z_order);
    }

    // Out-of-range font heights (0 and 2000) and huge/non-finite box heights must clamp safely.
    var zero_buf: [64]instance.Instance = @splat(.{});
    var zero_ui = HeadlessDrawBuilder.init(&zero_buf, dark);
    try zero_ui.emitTextStyled("Hi", 4.0, 6.0, .{ .px_height = 0, .color = dark.text_primary }, null);
    try zero_ui.emitTextStyled("Hi", 4.0, 20.0, .{ .px_height = 2000, .color = dark.text_primary }, null);
    try zero_ui.textBox(0.0, 0.0, 200.0, 1e9, "Fit", 0, dark.text_primary, .fit, 0.0);
    try zero_ui.textBox(0.0, 0.0, 200.0, std.math.inf(f32), "Inf", 2000, dark.text_primary, .fit, 0.0);
    _ = try zero_ui.paragraph(0.0, 0.0, 200.0, 80.0, "Zero px paragraph", .{ .px_height = 0, .color = dark.text_primary }, 2);
    try zero_ui.button(0.0, 0.0, 120.0, 32.0, "Go", 0, dark.accent, dark.border, dark.bg, 4.0, 99);
    try std.testing.expect(zero_ui.len > 4);
    for (zero_ui.slice()) |inst| {
        for (inst.rect) |v| try std.testing.expect(std.math.isFinite(v));
    }
}

test "kit ergonomic VStack, HStack, Card, ListRow, TabBar, ProgressBar, and setTheme" {
    var inst_buf: [256]instance.Instance = undefined;
    var ui = HeadlessDrawBuilder.initHeadless(&inst_buf, theme.preset(.parchment));

    const col = VStack.begin(&ui, 16, 16, 360, 400, 12, 8);
    const tabs_rect = try TabBar.auto(&ui, 36, 100, &.{ "Triage", "Timer", "Themes" }, 1, 102);
    try std.testing.expectEqual(@as(f32, 28), tabs_rect[0]);
    try std.testing.expectEqual(@as(f32, 28), tabs_rect[1]);

    const row = HStack.begin(&ui, 0, 0, 0, 0, 0, 0);
    row.end();

    const card_rect = try Card.auto(&ui, 64, 12, false);
    try std.testing.expectEqual(@as(f32, 64), card_rect[3]);

    const r_rect = try ListRow.auto(&ui, 52, 200, "Approve PR #74", "Ready for merge", "P1", true, false);
    try std.testing.expectEqual(@as(f32, 52), r_rect[3]);

    const prev_theme = ui.withTheme(theme.preset(.dark));
    try std.testing.expect(prev_theme == &theme.PARCHMENT);
    _ = try ProgressBar.auto(&ui, 10, 0.75, ui.tokens.accent, ui.tokens.success);
    ui.setTheme(prev_theme);
    col.end();

    try std.testing.expectEqual(@as(?u32, 101), ui.hitTest(tabs_rect[0] + tabs_rect[2] * 0.5, tabs_rect[1] + 18));
    try std.testing.expectEqual(@as(?u32, 200), ui.hitTest(r_rect[0] + 20, r_rect[1] + 20));
}

test "kit LayoutScope guards double end, deep nesting overflow, listRow badge hit-test, and tabBar id overflow" {
    var inst_buf: [256]instance.Instance = undefined;
    var ui = HeadlessDrawBuilder.initHeadless(&inst_buf, theme.preset(.dark));

    // nextSlot and endStack on empty stack are safe no-ops in ReleaseFast.
    try std.testing.expectEqual([4]f32{ 0.0, 0.0, 0.0, 0.0 }, ui.nextSlot(40, 20));
    ui.endStack();
    try std.testing.expectEqual(@as(u8, 0), ui.layout_depth);

    // Double scope.end() is idempotent and does not pop outer scopes.
    const outer = VStack.begin(&ui, 0, 0, 320, 240, 8, 6);
    const inner = HStack.begin(&ui, 8, 8, 304, 40, 4, 4);
    inner.end();
    inner.end();
    try std.testing.expectEqual(@as(u8, 1), ui.layout_depth);
    outer.end();
    outer.end();
    try std.testing.expectEqual(@as(u8, 0), ui.layout_depth);

    // Nesting beyond MAX_LAYOUT_DEPTH never writes out-of-bounds and unwinds cleanly.
    var scopes: [MAX_LAYOUT_DEPTH + 3]HeadlessDrawBuilder.LayoutScope = undefined;
    for (&scopes) |*sc| {
        sc.* = VStack.begin(&ui, 0, 0, 200, 200, 4, 4);
    }
    try std.testing.expectEqual(@as(u8, MAX_LAYOUT_DEPTH), ui.layout_depth);
    try std.testing.expectEqual(@as(u16, 3), ui.layout_overflow_depth);
    _ = ui.nextSlot(0, 16);
    var i: usize = scopes.len;
    while (i > 0) {
        i -= 1;
        scopes[i].end();
    }
    try std.testing.expectEqual(@as(u8, 0), ui.layout_depth);
    try std.testing.expectEqual(@as(u16, 0), ui.layout_overflow_depth);

    // Trailing badge in listRow preserves row hit-testing.
    try ListRow.draw(&ui, 10, 10, 300, 52, 777, "Row Title", "Row Subtitle", "APPROVED", false, false);
    try std.testing.expectEqual(@as(?u32, 777), ui.hitTest(280, 36));

    // tabBar rejects u32 ID overflow without emitting partial instances.
    const len_before = ui.len;
    try std.testing.expectError(
        error.IdOverflow,
        TabBar.draw(&ui, 10, 80, 300, 36, std.math.maxInt(u32), &.{ "A", "B" }, 0, null),
    );
    try std.testing.expectEqual(len_before, ui.len);
}

test "safe stacks center content, query nested widths and auto-fit the remaining column" {
    const ga = try std.testing.allocator.create(atlas_mod.GlyphAtlas);
    defer std.testing.allocator.destroy(ga);
    ga.reset();
    var full = DrawBuilder.init(&.{}, &theme.DARK, ga);
    var headless = HeadlessDrawBuilder.init(&.{}, &theme.DARK);
    const vp: viewport.ViewportMetrics = .{
        .width_dp = 1200.5,
        .height_dp = 800,
        .safe_area = .{ .left = 10.5, .right = 10, .top = 20.25 },
        .keyboard_inset = 200,
    };
    inline for (.{ &full, &headless }) |ui| {
        try std.testing.expect(ui.containerWidth() == null);
        try ui.beginSafeFrame(vp, null);
        try std.testing.expectEqual(.expanded, ui.containerWidthClass().?);
        try ui.beginCenteredColumn(680, 12, 8);
        try std.testing.expectEqual(656, ui.containerWidth().?);
        try std.testing.expectEqual(.medium, ui.containerWidthClass().?);
        try std.testing.expectEqual([4]f32{ 272.5, 32.25, 656, 44 }, ui.nextSlot(0, 44));
        try std.testing.expectEqual(3, try ui.beginAutoGrid(208, 4, 4, 12));
        try std.testing.expectEqual(.compact, ui.containerWidthClass().?);
        try std.testing.expectEqual(208, ui.containerWidth().?);
        try std.testing.expectEqual([4]f32{ 276.5, 88.25, 208, 50 }, ui.nextSlot(0, 50));
        _ = ui.nextSlot(0, 60);
        try std.testing.expectEqual([4]f32{ 716.5, 88.25, 208, 44 }, ui.nextSlot(0, 44));
        try std.testing.expectEqual([4]f32{ 276.5, 160.25, 208, 44 }, ui.nextSlot(0, 44));
        ui.endStack();
        try std.testing.expectEqual(.medium, ui.containerWidthClass().?);
        try std.testing.expectError(error.NoLayoutSpace, ui.beginCenteredColumn(400, 0, 0));
        ui.endStack();
        ui.beginHStack(0, 0, 620, 100, 12, 8);
        try std.testing.expectEqual(596, ui.containerWidth().?);
        try std.testing.expectError(error.ExpectedColumn, ui.beginAutoGrid(100, 3, 0, 0));
        ui.endStack();
        ui.endStack();
        for ([_]f32{ 401.5, 401.49997 }, [_]u16{ 2, 1 }) |width, expected| {
            try ui.beginSafeFrame(try viewport.ViewportMetrics.desktop(width, 200, 1), null);
            try std.testing.expectEqual(expected, try ui.beginAutoGrid(200, 2, 0.3, 0.9));
            const first = ui.nextSlot(0, 40);
            const second = ui.nextSlot(0, 40);
            try std.testing.expectEqual(expected == 2, first[1] == second[1]);
            ui.endStack();
            ui.endStack();
        }
        try std.testing.expectEqual(0, ui.layout_depth);
    }
}

test "responsive layout errors are atomic even inside a legacy overflow scope" {
    var ui = HeadlessDrawBuilder.init(&.{}, &theme.DARK);
    var vp = try viewport.ViewportMetrics.desktop(1000, 640, 1);
    try std.testing.expectError(error.ExpectedColumn, ui.beginCenteredColumn(100, 0, 0));
    try std.testing.expectError(error.NoFold, ui.beginSafeFrame(vp, 1));
    vp.fold_posture = .book;
    vp.hinge_rect = .{ 320.5, 0, 24, 640 };
    try std.testing.expectError(error.PaneRequired, ui.beginSafeFrame(vp, null));
    try ui.beginSafeFrame(vp, 0);
    const saved = ui.layout_stack;
    vp.font_scale = std.math.nan(f32);
    try std.testing.expectError(error.InvalidScale, ui.beginSafeFrame(vp, 1));
    vp.font_scale = 1;
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -1, std.math.floatMax(f32) }) |bad| {
        try std.testing.expectError(error.InvalidLayout, ui.beginCenteredColumn(bad, 0, 0));
        try std.testing.expectError(error.InvalidLayout, ui.beginAutoGrid(100, 3, bad, 0));
        try std.testing.expectError(error.InvalidLayout, ui.beginAutoGrid(100, 3, 0, bad));
        try std.testing.expectError(error.InvalidLayout, ui.beginAutoGrid(bad, 3, 0, 0));
    }
    try std.testing.expectError(error.InvalidLayout, ui.beginAutoGrid(0.01, 3, 0, 0));
    try std.testing.expectError(error.InvalidLayout, ui.beginAutoGrid(100, 0, 0, 0));
    try std.testing.expectError(error.NoLayoutSpace, ui.beginCenteredColumn(100, 50, 0));
    try std.testing.expectError(error.NoLayoutSpace, ui.beginAutoGrid(100, 3, 160, 0));
    try std.testing.expectEqualDeep(saved, ui.layout_stack);
    try std.testing.expectEqual(1, ui.layout_depth);
    try std.testing.expectEqual(1, try ui.beginAutoGrid(500, 3, 0, 10));
    try std.testing.expectEqual([4]f32{ 0, 0, 320.5, 44 }, ui.nextSlot(0, 44));
    ui.endStack();
    ui.endStack();

    for (0..MAX_LAYOUT_DEPTH) |_| ui.beginVStack(0, 0, 680, 400, 4, 4);
    const full = ui.layout_stack;
    try std.testing.expectError(error.LayoutStackFull, ui.beginCenteredColumn(500, 0, 0));
    try std.testing.expectError(error.LayoutStackFull, ui.beginAutoGrid(200, 2, 0, 0));
    try std.testing.expectEqual(0, ui.layout_overflow_depth);
    ui.beginVStack(0, 0, 300, 400, 4, 4);
    try std.testing.expect(ui.containerWidthClass() == null);
    try std.testing.expectError(error.LayoutStackFull, ui.beginSafeFrame(vp, 1));
    try std.testing.expectEqual(1, ui.layout_overflow_depth);
    try std.testing.expectEqualDeep(full, ui.layout_stack);
    for (0..MAX_LAYOUT_DEPTH + 1) |_| ui.endStack();
    try std.testing.expectEqual(0, ui.layout_depth);
}

test "remaining columns accept scrolled origins and preserve fractional grid fits" {
    var ui = HeadlessDrawBuilder.init(&.{}, &theme.DARK);
    ui.beginVStack(-50, -100, 40, 200, 0, 0);
    try ui.beginCenteredColumn(32.9, 0, 0);
    try std.testing.expectEqual(3, try ui.beginAutoGrid(10.1, 3, 0.2, 1.1));
    const cell = ui.nextSlot(0, 20);
    try std.testing.expect(cell[0] < 0 and cell[1] < 0);
    try std.testing.expectEqual(@as(f32, 10.1), cell[2]);
    ui.endStack();
    ui.endStack();
    ui.endStack();
}

test "imageQuadBlended encodes normal and multiply flags while preserving order and clip" {
    var buf: [8]instance.Instance = undefined;
    var b = HeadlessDrawBuilder.init(&buf, &theme.DARK);
    const entry: image_atlas_mod.ImageEntry = .{ .occupied = true, .x = 4, .y = 6, .w = 20, .h = 10 };

    b.pushClip(.{ 2, 3, 120, 80 });
    try b.imageQuad(10, 10, 40, 20, &entry, .contain, 4.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, 1);
    try b.imageQuadBlended(12, 12, 40, 20, &entry, .cover, .multiply, 5.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, 2);
    try b.imageQuadBlended(14, 14, 40, 20, &entry, .stretch, .normal, 6.0, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0.0, 3);
    b.popClip();

    const out = b.slice();
    try std.testing.expectEqual(@as(usize, 3), out.len);
    try std.testing.expect(!out[0].multiplyBlendEnabled());
    try std.testing.expect(out[1].multiplyBlendEnabled());
    try std.testing.expect(!out[2].multiplyBlendEnabled());
    for (out, 0..) |inst, i| {
        try std.testing.expectEqual(@backingInt(instance.Kind.image), inst.kind);
        try std.testing.expect(inst.clipEnabled());
        try std.testing.expectEqual([4]f32{ 2, 3, 120, 80 }, inst.clip_rect);
        try std.testing.expectEqual(@as(u32, @intCast(i)), inst.z_order);
    }
}

test "variable width controls honor uploaded advances and UTF-8 ellipsis boundaries" {
    const ga = try std.testing.allocator.create(atlas_mod.GlyphAtlas);
    defer std.testing.allocator.destroy(ga);
    ga.initInPlace();
    _ = try ga.uploadGlyphR8('i', 12, .regular, 1, 1, 17, &.{255}, 1);
    _ = try ga.uploadGlyphR8('i', 11, .regular, 1, 1, 19, &.{255}, 1);
    var buf: [32]instance.Instance = undefined;
    const dark = theme.resolve(true);
    var ui = DrawBuilder.init(&buf, dark, ga);
    try ui.badge(0, 0, "ii", dark.accent);
    try std.testing.expectEqual(54, buf[0].rect[2]);
    const row = ui.len;
    try ui.listRow(0, 0, 400, 40, 0, "", "", "ii", false, false);
    try std.testing.expectEqual(60, buf[row + 1].rect[2]);

    const label = "·—🙂WWWW";
    const dots = ga.measureWidthWeighted("...", 12, .regular);
    ui.len = 0;
    const generation = ga.generation;
    try ui.textBox(0, 0, ga.measureWidthWeighted(".", 12, .regular) - 0.01, 16, label, 12, dark.accent, .ellipsis, 0);
    try std.testing.expectEqual(0, ui.len);
    try std.testing.expectEqual(generation, ga.generation);
    const cps = [_]u21{ '·', '—', '🙂' };
    for ([_][]const u8{ "", "·", "·—", "·—🙂" }, 0..) |prefix, n| {
        ui.len = 0;
        const width = ga.measureWidthWeighted(prefix, 12, .regular) + dots;
        try ui.textBox(0, 0, width, 16, label, 12, dark.accent, .ellipsis, 0);
        try std.testing.expectEqual(n + 3, ui.len);
        for (buf[0..ui.len], 0..) |glyph, i| try std.testing.expectEqual(if (i < n) cps[i] else @as(u21, '.'), glyph.glyphCodepoint());
    }
}

test "narrow ellipsis fits whole uploaded dots inside a clipped list row" {
    const ga = try std.testing.allocator.create(atlas_mod.GlyphAtlas);
    defer std.testing.allocator.destroy(ga);
    ga.initInPlace();
    _ = try ga.uploadGlyphR8('.', 11, .regular, 2, 2, 5, &.{ 255, 255, 255, 255 }, 2);
    var buf: [32]instance.Instance = undefined;
    var ui = DrawBuilder.init(&buf, &theme.DARK, ga);
    ui.pushClip(.{ 0, 0, 59, 40 });
    try ui.listRow(0, 0, 80, 40, 777, "A", "", "APPROVED", false, false);
    try std.testing.expectEqual(5, ui.len);
    for (buf[3..5]) |glyph| {
        try std.testing.expectEqual(@as(u21, '.'), glyph.glyphCodepoint());
        try std.testing.expect(glyph.clipEnabled());
        try std.testing.expectEqual([4]f32{ 48, 14, 11, 12 }, glyph.clip_rect);
    }

    ui.len = 0;
    const generation = ga.generation;
    try ui.textBox(60, 0, 12, 12, "é🙂WWWW", 11, theme.DARK.accent, .ellipsis, 0);
    try ui.textBox(0, 0, 12, 0, "é🙂WWWW", 11, theme.DARK.accent, .ellipsis, 0);
    try std.testing.expectEqual(0, ui.len);
    try std.testing.expectEqual(generation, ga.generation);

    for ([_]f32{ -1, 0, 4.99, 5, 9.99, 10, 14.99, 15 }, [_]usize{ 0, 0, 0, 1, 1, 2, 2, 3 }) |width, count| {
        ui.len = 0;
        try ui.textBox(0, 0, width, 12, "é🙂WWWW", 11, theme.DARK.accent, .ellipsis, 0);
        try std.testing.expectEqual(count, ui.len);
        for (ui.slice()) |glyph| try std.testing.expectEqual(@as(u21, '.'), glyph.glyphCodepoint());
    }
}
