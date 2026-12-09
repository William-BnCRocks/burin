const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const hit_test = @import("hit_test.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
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
/// Backing glyph atlas for `DrawBuilder`: either a full rasterizing `*GlyphAtlas` or a
/// stack-safe, metric-only `MetricGlyphAtlas` for headless verification and mobile shims.
pub const AtlasBackend = union(enum) {
    full: *atlas_mod.GlyphAtlas,
    metric: atlas_mod.MetricGlyphAtlas,

    pub fn setScaleFactor(self: *AtlasBackend, scale: f32) error{InvalidScale}!void {
        return switch (self.*) {
            .full => |ga| ga.setScaleFactor(scale),
            .metric => |*ma| ma.setScaleFactor(scale),
        };
    }

    pub fn scaleFactor(self: *const AtlasBackend) f32 {
        return switch (self.*) {
            .full => |ga| ga.scale_factor,
            .metric => |*ma| ma.scale_factor,
        };
    }

    pub fn kerningEnabled(self: *const AtlasBackend) bool {
        return switch (self.*) {
            .full => |ga| ga.kerning_enabled,
            .metric => |*ma| ma.kerning_enabled,
        };
    }

    pub fn setKerningEnabled(self: *AtlasBackend, enabled: bool) void {
        switch (self.*) {
            .full => |ga| ga.kerning_enabled = enabled,
            .metric => |*ma| ma.kerning_enabled = enabled,
        }
    }

    pub fn physicalPxHeight(self: *const AtlasBackend, logical_px_height: u16) u16 {
        return switch (self.*) {
            .full => |ga| blk: {
                const scaled = @round(@as(f32, @floatFromInt(logical_px_height)) * ga.scale_factor);
                const clamped = std.math.clamp(scaled, 3.0, @as(f32, @floatFromInt(atlas_mod.ATLAS_H - atlas_mod.ATLAS_PADDING * 2)));
                break :blk @intFromFloat(clamped);
            },
            .metric => |*ma| ma.physicalPxHeight(logical_px_height),
        };
    }

    pub fn glyphMetricsWeighted(
        self: *AtlasBackend,
        codepoint: u21,
        logical_px_height: u16,
        weight: atlas_mod.FontWeight,
    ) atlas_mod.GlyphMetrics {
        return switch (self.*) {
            .full => |ga| ga.glyphMetricsWeighted(codepoint, logical_px_height, weight),
            .metric => |*ma| ma.glyphMetricsWeighted(codepoint, logical_px_height, weight),
        };
    }

    pub fn measurePairAdvanceWeighted(
        self: *const AtlasBackend,
        prev_cp: ?u21,
        cp: u21,
        px_height: u16,
        weight: atlas_mod.FontWeight,
    ) f32 {
        return switch (self.*) {
            .full => |ga| ga.measurePairAdvanceWeighted(prev_cp, cp, px_height, weight),
            .metric => |*ma| ma.measurePairAdvanceWeighted(prev_cp, cp, px_height, weight),
        };
    }

    pub fn measureWidthWeighted(
        self: *const AtlasBackend,
        text: []const u8,
        px_height: u16,
        weight: atlas_mod.FontWeight,
    ) f32 {
        return switch (self.*) {
            .full => |ga| ga.measureWidthWeighted(text, px_height, weight),
            .metric => |*ma| ma.measureWidthWeighted(text, px_height, weight),
        };
    }

    pub fn measureCodepointStep(self: *const AtlasBackend, prev_cp: ?u21, cp: u21, style: atlas_mod.TextStyle) f32 {
        return switch (self.*) {
            .full => |ga| ga.measureCodepointStep(prev_cp, cp, style),
            .metric => |*ma| ma.measureCodepointStep(prev_cp, cp, style),
        };
    }

    pub fn measureTextStyled(self: *const AtlasBackend, text: []const u8, style: atlas_mod.TextStyle) f32 {
        return switch (self.*) {
            .full => |ga| ga.measureTextStyled(text, style),
            .metric => |*ma| ma.measureTextStyled(text, style),
        };
    }

    pub fn emitText(
        self: *AtlasBackend,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        px_height: u16,
        color: theme.Color,
        clip_rect: ?[4]f32,
    ) error{ InstanceBufferFull, AtlasEntriesFull, AtlasPixelsFull }!void {
        return switch (self.*) {
            .full => |ga| ga.emitText(out_instances, out_count, text, x, y, px_height, color, clip_rect),
            .metric => |*ma| ma.emitText(out_instances, out_count, text, x, y, px_height, color, clip_rect),
        };
    }

    pub fn emitTextWeighted(
        self: *AtlasBackend,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        px_height: u16,
        weight: atlas_mod.FontWeight,
        color: theme.Color,
        clip_rect: ?[4]f32,
    ) error{ InstanceBufferFull, AtlasEntriesFull, AtlasPixelsFull }!void {
        return switch (self.*) {
            .full => |ga| ga.emitTextWeighted(out_instances, out_count, text, x, y, px_height, weight, color, clip_rect),
            .metric => |*ma| ma.emitTextWeighted(out_instances, out_count, text, x, y, px_height, weight, color, clip_rect),
        };
    }

    pub fn emitTextStyled(
        self: *AtlasBackend,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        style: atlas_mod.TextStyle,
        clip_rect: ?[4]f32,
    ) error{ InstanceBufferFull, AtlasEntriesFull, AtlasPixelsFull }!void {
        return switch (self.*) {
            .full => |ga| ga.emitTextStyled(out_instances, out_count, text, x, y, style, clip_rect),
            .metric => |*ma| ma.emitTextStyled(out_instances, out_count, text, x, y, style, clip_rect),
        };
    }

    pub fn emitTextCountingDropped(
        self: *AtlasBackend,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        px_height: u16,
        color: theme.Color,
        clip_rect: ?[4]f32,
        dropped_out: *u32,
    ) error{ InstanceBufferFull, AtlasEntriesFull, AtlasPixelsFull }!void {
        return switch (self.*) {
            .full => |ga| ga.emitTextCountingDropped(out_instances, out_count, text, x, y, px_height, color, clip_rect, dropped_out),
            .metric => |*ma| ma.emitTextCountingDropped(out_instances, out_count, text, x, y, px_height, color, clip_rect, dropped_out),
        };
    }

    pub fn emitTextStyledCountingDropped(
        self: *AtlasBackend,
        out_instances: []instance.Instance,
        out_count: *u32,
        text: []const u8,
        x: f32,
        y: f32,
        style: atlas_mod.TextStyle,
        clip_rect: ?[4]f32,
        dropped_out: *u32,
    ) error{ InstanceBufferFull, AtlasEntriesFull, AtlasPixelsFull }!void {
        return switch (self.*) {
            .full => |ga| ga.emitTextStyledCountingDropped(out_instances, out_count, text, x, y, style, clip_rect, dropped_out),
            .metric => |*ma| ma.emitTextStyledCountingDropped(out_instances, out_count, text, x, y, style, clip_rect, dropped_out),
        };
    }
};

pub const DrawBuilder = struct {
    buf: []instance.Instance,
    len: u32 = 0,
    tokens: *const theme.ThemeTokens,
    atlas: AtlasBackend,
    clip_stack: [MAX_CLIP_DEPTH][4]f32 = @splat(.{ 0, 0, 0, 0 }),
    clip_depth: u8 = 0,
    layout_stack: [MAX_LAYOUT_DEPTH]LayoutFrame = @splat(.{}),
    layout_depth: u8 = 0,
    cursor_regions: [MAX_CURSOR_REGIONS]CursorRegion = @splat(.{}),
    cursor_count: u16 = 0,
    overflow_policy: OverflowPolicy = .error_on_full,
    truncated: bool = false,
    dropped_instances: u32 = 0,

    pub fn init(buf: []instance.Instance, tokens: *const theme.ThemeTokens, ga: *atlas_mod.GlyphAtlas) DrawBuilder {
        return .{
            .buf = buf,
            .len = 0,
            .tokens = tokens,
            .atlas = .{ .full = ga },
        };
    }

    /// Initializes a `DrawBuilder` configured with `.truncate` so dense frames degrade
    /// gracefully instead of returning `error.BufferFull`.
    pub fn initTruncating(buf: []instance.Instance, tokens: *const theme.ThemeTokens, ga: *atlas_mod.GlyphAtlas) DrawBuilder {
        var db = init(buf, tokens, ga);
        db.overflow_policy = .truncate;
        return db;
    }

    /// Initializes a stack-safe, headless `DrawBuilder` backed by a caller-configured `MetricGlyphAtlas`
    /// with zero `GlyphAtlas` allocation (suitable for 1 MiB stack verification and mobile shims).
    pub fn initMetric(buf: []instance.Instance, tokens: *const theme.ThemeTokens, ma: atlas_mod.MetricGlyphAtlas) DrawBuilder {
        return .{
            .buf = buf,
            .len = 0,
            .tokens = tokens,
            .atlas = .{ .metric = ma },
        };
    }

    /// Initializes a truncating headless `DrawBuilder` backed by `MetricGlyphAtlas`.
    pub fn initMetricTruncating(buf: []instance.Instance, tokens: *const theme.ThemeTokens, ma: atlas_mod.MetricGlyphAtlas) DrawBuilder {
        var db = initMetric(buf, tokens, ma);
        db.overflow_policy = .truncate;
        return db;
    }

    /// Initializes a stack-safe headless `DrawBuilder` using a default `MetricGlyphAtlas`.
    pub fn initHeadless(buf: []instance.Instance, tokens: *const theme.ThemeTokens) DrawBuilder {
        return initMetric(buf, tokens, atlas_mod.MetricGlyphAtlas.init());
    }

    /// Initializes a truncating headless `DrawBuilder` using a default `MetricGlyphAtlas`.
    pub fn initHeadlessTruncating(buf: []instance.Instance, tokens: *const theme.ThemeTokens) DrawBuilder {
        return initMetricTruncating(buf, tokens, atlas_mod.MetricGlyphAtlas.init());
    }

    /// Returns the underlying rasterizing `*GlyphAtlas` when active, or `null` in metric-only headless mode.
    pub fn fullAtlas(self: *const DrawBuilder) ?*atlas_mod.GlyphAtlas {
        return switch (self.atlas) {
            .full => |ga| ga,
            .metric => null,
        };
    }

    pub fn setOverflowPolicy(self: *DrawBuilder, policy: OverflowPolicy) void {
        self.overflow_policy = policy;
    }

    pub fn slice(self: *const DrawBuilder) []const instance.Instance {
        return self.buf[0..self.len];
    }

    /// Zero-allocation hit test against instances emitted so far, returning the topmost `node_id` at `(x, y)`.
    pub fn hitTest(self: *const DrawBuilder, x: f32, y: f32) ?u32 {
        return hit_test.hitTest(self.slice(), x, y);
    }

    pub fn pushClip(self: *DrawBuilder, clip_rect: [4]f32) void {
        assert(self.clip_depth < MAX_CLIP_DEPTH);
        assert(clip_rect[2] >= 0.0 and clip_rect[3] >= 0.0);
        const eff = if (self.clip_depth > 0)
            intersectRects(self.clip_stack[self.clip_depth - 1], clip_rect)
        else
            clip_rect;
        self.clip_stack[self.clip_depth] = eff;
        self.clip_depth += 1;
    }

    pub fn popClip(self: *DrawBuilder) void {
        assert(self.clip_depth > 0);
        self.clip_depth -= 1;
    }

    pub fn currentClip(self: *const DrawBuilder) ?[4]f32 {
        if (self.clip_depth == 0) return null;
        return self.clip_stack[self.clip_depth - 1];
    }

    // -------------------------------------------------------------------------
    // Declarative Flex / Grid / Stack Layout Engine
    // -------------------------------------------------------------------------

    pub fn beginVStack(self: *DrawBuilder, x: f32, y: f32, w: f32, h: f32, padding: f32, gap: f32) void {
        assert(self.layout_depth < MAX_LAYOUT_DEPTH);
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

    pub fn beginHStack(self: *DrawBuilder, x: f32, y: f32, w: f32, h: f32, padding: f32, gap: f32) void {
        assert(self.layout_depth < MAX_LAYOUT_DEPTH);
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

    pub fn beginGrid(self: *DrawBuilder, x: f32, y: f32, w: f32, h: f32, cols: u16, padding: f32, gap: f32) void {
        assert(self.layout_depth < MAX_LAYOUT_DEPTH);
        const eff_cols: u16 = @max(1, cols);
        const inner_w = @max(0.0, w - padding * 2.0);
        const total_gaps = @as(f32, @floatFromInt(eff_cols - 1)) * gap;
        const cell_w = @max(1.0, (inner_w - total_gaps) / @as(f32, @floatFromInt(eff_cols)));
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

    pub fn endStack(self: *DrawBuilder) void {
        assert(self.layout_depth > 0);
        self.layout_depth -= 1;
    }

    /// Allocates the next `[x, y, w, h]` slot from the active VStack, HStack, or Grid frame.
    /// Passing `item_w == 0` in a VStack or Grid uses the full column width; passing `item_h == 0`
    /// in an HStack uses the full row height.
    pub fn nextSlot(self: *DrawBuilder, item_w: f32, item_h: f32) [4]f32 {
        assert(self.layout_depth > 0);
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
    pub fn spacer(self: *DrawBuilder, size: f32) void {
        if (self.layout_depth == 0 or size <= 0.0) return;
        const f = &self.layout_stack[self.layout_depth - 1];
        switch (f.kind) {
            .vstack, .grid => f.cursor_y += size,
            .hstack => f.cursor_x += size,
        }
    }

    pub fn registerCursor(self: *DrawBuilder, x: f32, y: f32, w: f32, h: f32, cursor: CursorKind) void {
        if (self.cursor_count >= MAX_CURSOR_REGIONS) return;
        const r = if (self.currentClip()) |cr| intersectRects(cr, .{ x, y, w, h }) else [4]f32{ x, y, w, h };
        if (r[2] <= 0.0 or r[3] <= 0.0) return;
        self.cursor_regions[self.cursor_count] = .{ .rect = r, .cursor = cursor };
        self.cursor_count += 1;
    }

    /// Resolves the topmost semantic cursor under pointer (px, py) in reverse-painter order.
    pub fn resolveCursor(self: *const DrawBuilder, px: f32, py: f32) CursorKind {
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

    pub fn push(self: *DrawBuilder, inst: instance.Instance) error{BufferFull}!void {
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
        self: *DrawBuilder,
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
        self: *DrawBuilder,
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
        self: *DrawBuilder,
        text: []const u8,
        x: f32,
        y: f32,
        px_height: u16,
        color: theme.Color,
        clip_rect: ?[4]f32,
    ) CapacityError!void {
        var omitted: u32 = 0;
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
    }

    fn emitTextStyledChecked(
        self: *DrawBuilder,
        text: []const u8,
        x: f32,
        y: f32,
        style: atlas_mod.TextStyle,
        clip_rect: ?[4]f32,
    ) CapacityError!void {
        var omitted: u32 = 0;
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
    }

    /// Emits text inside box `(x, y, w, h)` using any of the 5 engine-level `Overflow` modes.
    pub fn textBox(
        self: *DrawBuilder,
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
        assert(w >= 0.0 and h >= 0.0);
        if (text.len == 0) return;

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
                var fitted_px: u16 = px_height;
                const h_cap: u16 = @max(6, @as(u16, @intFromFloat(@floor(@max(6.0, h)))));
                if (fitted_px > h_cap) fitted_px = h_cap;
                const full_w = self.atlas.measureWidthWeighted(text, fitted_px, .regular);
                if (full_w > w and w > 4.0) {
                    const ratio = w / full_w;
                    const est: u16 = @max(6, @as(u16, @intFromFloat(@floor(@as(f32, @floatFromInt(fitted_px)) * ratio))));
                    fitted_px = est;
                    while (fitted_px > 6 and self.atlas.measureWidthWeighted(text, fitted_px, .regular) > w) {
                        fitted_px -= 1;
                    }
                }
                const y_off = @max(0.0, (h - @as(f32, @floatFromInt(fitted_px))) * 0.5);
                try self.emitTextChecked(text, x, y + y_off, fitted_px, color, base_clip);
            },
            .ellipsis => {
                const full_w = self.atlas.measureWidthWeighted(text, px_height, .regular);
                if (full_w <= w) {
                    try self.emitTextChecked(text, x, y, px_height, color, base_clip);
                    return;
                }
                const dots = "...";
                const dots_w = self.atlas.measureWidthWeighted(dots, px_height, .regular);
                if (dots_w >= w) {
                    try self.emitTextChecked(dots, x, y, px_height, color, base_clip);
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
        self: *DrawBuilder,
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
        self: *DrawBuilder,
        x: f32,
        y: f32,
        max_w: f32,
        max_h: f32,
        text: []const u8,
        style: atlas_mod.TextStyle,
        max_lines: u16,
    ) ![2]f32 {
        if (text.len == 0 or max_w <= 4.0 or max_h <= 4.0 or max_lines == 0) return .{ 0.0, 0.0 };
        const line_h = @max(@as(f32, @floatFromInt(style.px_height)) + 4.0, style.lineHeightPx());
        const clip = if (self.currentClip()) |cr|
            intersectRects(cr, .{ x, y, max_w, max_h })
        else
            [4]f32{ x, y, max_w, max_h };

        var pos: usize = 0;
        var line_idx: u16 = 0;
        var cur_y: f32 = y;
        var widest: f32 = 0.0;

        while (pos < text.len and line_idx < max_lines) {
            if (cur_y + @as(f32, @floatFromInt(style.px_height)) > y + max_h + 0.5) break;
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
                run_w += self.atlas.measureCodepointStep(prev_cp, step.cp, style);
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
                try self.emitTextStyledChecked(line_slice, x, cur_y, style, clip);
                const lw = self.atlas.measureTextStyled(line_slice, style);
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
        self: *DrawBuilder,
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
        const fitted = image_atlas_mod.computeFittedImageQuad(.{ x, y, w, h }, entry, fit);
        if (fitted.rect[2] <= 0.0 or fitted.rect[3] <= 0.0) return;
        try self.push(fitted.toInstance(corner_radius, tint, border_color, border_width, self.currentClip(), node_id, self.len));
    }

    /// Emits an outer keyboard-navigation focus ring around `(x, y, w, h)`.
    pub fn focusRing(self: *DrawBuilder, x: f32, y: f32, w: f32, h: f32, radius: f32, color: theme.Color) !void {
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
        self: *DrawBuilder,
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
        self: *DrawBuilder,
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
        self: *DrawBuilder,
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
        if (label.len > 0 and w > 8.0 and h >= @as(f32, @floatFromInt(px_height))) {
            const pad_x: f32 = 8.0;
            const avail_w = @max(0.0, w - pad_x * 2.0);
            const tw = self.atlas.measureWidthWeighted(label, px_height, .regular);
            const tx = if (tw < avail_w) x + (w - tw) * 0.5 else x + pad_x;
            const ty = y + (h - @as(f32, @floatFromInt(px_height))) * 0.5;
            try self.textBox(tx, ty, avail_w, @floatFromInt(px_height), label, px_height, text_color, .ellipsis, 0.0);
        }
    }

    pub fn card(self: *DrawBuilder, x: f32, y: f32, w: f32, h: f32, radius: f32, glass: bool) !void {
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
        self: *DrawBuilder,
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

    pub fn badge(self: *DrawBuilder, x: f32, y: f32, label: []const u8, accent: theme.Color) !void {
        const tw = atlas_mod.GlyphAtlas.measureWidth(label, 12);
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

    pub fn toggleSwitch(self: *DrawBuilder, x: f32, y: f32, progress: f32, active_color: theme.Color) !void {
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

    pub fn progressBar(self: *DrawBuilder, x: f32, y: f32, w: f32, h: f32, ratio: f32, c0: theme.Color, c1: theme.Color) !void {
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

    pub fn radialGauge(self: *DrawBuilder, cx: f32, cy: f32, radius: f32, thickness: f32, ratio: f32, color: theme.Color) !void {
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
};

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

test "kit DrawBuilder.initHeadless matches DrawBuilder.init geometry with zero GlyphAtlas allocation" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.initInPlace();

    const dark = theme.resolve(true);
    var full_buf: [256]instance.Instance = @splat(.{});
    var headless_buf: [256]instance.Instance = @splat(.{});

    var full_ui = DrawBuilder.init(&full_buf, dark, ga);
    var headless_ui = DrawBuilder.initHeadless(&headless_buf, dark);
    try std.testing.expect(full_ui.fullAtlas() != null);
    try std.testing.expect(headless_ui.fullAtlas() == null);
    try std.testing.expectEqual(@sizeOf(DrawBuilder), DRAW_BUILDER_BYTES);
    try std.testing.expect(DRAW_BUILDER_BYTES < 16 * 1024);

    const buildScene = struct {
        fn run(ui: *DrawBuilder, tokens: *const theme.ThemeTokens) !void {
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
}
