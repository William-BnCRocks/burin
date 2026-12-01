const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const icons_mod = @import("icons.zig");

pub const MAX_CLIP_DEPTH: usize = 16;
pub const MAX_LAYOUT_DEPTH: usize = 16;
pub const MAX_CURSOR_REGIONS: usize = 256;

/// Engine-level text/content overflow modes.
pub const Overflow = enum(u8) {
    visible = 0,
    clip = 1,
    ellipsis = 2,
    fit = 3,
    scroll = 4,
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

/// Interactive widget visual state flags for hover, focus ring, active/pressed, and disabled states.
pub const WidgetState = packed struct(u8) {
    hovered: bool = false,
    focused: bool = false,
    pressed: bool = false,
    active: bool = false,
    disabled: bool = false,
    _pad: u3 = 0,
};

pub fn intersectRects(a: [4]f32, b: [4]f32) [4]f32 {
    const x0 = @max(a[0], b[0]);
    const y0 = @max(a[1], b[1]);
    const x1 = @min(a[0] + a[2], b[0] + b[2]);
    const y1 = @min(a[1] + a[3], b[1] + b[3]);
    return .{ x0, y0, @max(0.0, x1 - x0), @max(0.0, y1 - y0) };
}

/// Zero-allocation composable UI component kit emitting 128-byte `Instance` records,
/// with a 16-deep scissor clip stack, 16-deep declarative VStack/HStack/Grid layout stack,
/// 5 overflow modes, multi-line word wrapping, vector icons, textured images, and stateful widgets.
pub const DrawBuilder = struct {
    buf: []instance.Instance,
    len: u32 = 0,
    tokens: *const theme.ThemeTokens,
    atlas: *atlas_mod.GlyphAtlas,
    clip_stack: [MAX_CLIP_DEPTH][4]f32 = @splat(.{ 0, 0, 0, 0 }),
    clip_depth: u8 = 0,
    layout_stack: [MAX_LAYOUT_DEPTH]LayoutFrame = @splat(.{}),
    layout_depth: u8 = 0,
    cursor_regions: [MAX_CURSOR_REGIONS]CursorRegion = @splat(.{}),
    cursor_count: u16 = 0,

    pub fn init(buf: []instance.Instance, tokens: *const theme.ThemeTokens, ga: *atlas_mod.GlyphAtlas) DrawBuilder {
        return .{
            .buf = buf,
            .len = 0,
            .tokens = tokens,
            .atlas = ga,
        };
    }

    pub fn slice(self: *const DrawBuilder) []const instance.Instance {
        return self.buf[0..self.len];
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
        if (self.len >= self.buf.len) return error.BufferFull;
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
                try self.atlas.emitText(self.buf, &self.len, text, x, y, px_height, color, base_clip);
            },
            .scroll => {
                const full_w = atlas_mod.GlyphAtlas.measureWidth(text, px_height);
                const max_scroll = @max(0.0, full_w - w);
                const clamped_scroll = std.math.clamp(scroll_x, 0.0, max_scroll);
                try self.atlas.emitText(self.buf, &self.len, text, x - clamped_scroll, y, px_height, color, base_clip);
            },
            .fit => {
                var fitted_px: u16 = px_height;
                const h_cap: u16 = @max(6, @as(u16, @intFromFloat(@floor(@max(6.0, h)))));
                if (fitted_px > h_cap) fitted_px = h_cap;
                const full_w = atlas_mod.GlyphAtlas.measureWidth(text, fitted_px);
                if (full_w > w and w > 4.0) {
                    const ratio = w / full_w;
                    const est: u16 = @max(6, @as(u16, @intFromFloat(@floor(@as(f32, @floatFromInt(fitted_px)) * ratio))));
                    fitted_px = est;
                    while (fitted_px > 6 and atlas_mod.GlyphAtlas.measureWidth(text, fitted_px) > w) {
                        fitted_px -= 1;
                    }
                }
                const y_off = @max(0.0, (h - @as(f32, @floatFromInt(fitted_px))) * 0.5);
                try self.atlas.emitText(self.buf, &self.len, text, x, y + y_off, fitted_px, color, base_clip);
            },
            .ellipsis => {
                const full_w = atlas_mod.GlyphAtlas.measureWidth(text, px_height);
                if (full_w <= w) {
                    try self.atlas.emitText(self.buf, &self.len, text, x, y, px_height, color, base_clip);
                    return;
                }
                const dots = "...";
                const dots_w = atlas_mod.GlyphAtlas.measureWidth(dots, px_height);
                if (dots_w >= w) {
                    try self.atlas.emitText(self.buf, &self.len, dots, x, y, px_height, color, base_clip);
                    return;
                }
                var acc: f32 = 0.0;
                var keep: usize = 0;
                while (keep < text.len) {
                    const step = atlas_mod.decodeOneUtf8(text[keep..]);
                    const cw = atlas_mod.GlyphAtlas.measureCodepoint(step.cp, px_height);
                    if (acc + cw + dots_w > w) break;
                    acc += cw;
                    keep += step.len;
                }
                try self.atlas.emitText(self.buf, &self.len, text[0..keep], x, y, px_height, color, base_clip);
                try self.atlas.emitText(self.buf, &self.len, dots, x + acc, y, px_height, color, base_clip);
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
        try self.atlas.emitTextStyled(self.buf, &self.len, text, x, y, style, self.currentClip());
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
            while (scan < text.len) {
                if (text[scan] == '\n') {
                    best_end = scan;
                    break;
                }
                const step = atlas_mod.decodeOneUtf8(text[scan..]);
                const next_scan = scan + step.len;
                const cand_w = self.atlas.measureTextStyled(text[pos..next_scan], style);
                if (cand_w > max_w and next_scan > pos + step.len) {
                    best_end = if (last_word_end > pos) last_word_end else scan;
                    break;
                }
                best_end = next_scan;
                if (text[scan] == ' ') last_word_end = scan;
                scan = next_scan;
            }
            const line_slice = std.mem.trimEnd(u8, text[pos..best_end], " ");
            if (line_slice.len > 0) {
                try self.atlas.emitTextStyled(self.buf, &self.len, line_slice, x, cur_y, style, clip);
                const lw = self.atlas.measureTextStyled(line_slice, style);
                if (lw > widest) widest = lw;
            }
            pos = best_end;
            if (pos < text.len and (text[pos] == '\n' or text[pos] == ' ')) pos += 1;
            cur_y += line_h;
            line_idx += 1;
        }
        return .{ widest, cur_y - y };
    }

    // -------------------------------------------------------------------------
    // Vector Icons, Textured Image Quads, & Auto-Sized Containers
    // -------------------------------------------------------------------------

    /// Emits a crisp procedural vector icon from `icons.IconKind` at `(x, y)` with box size `size`.
    pub fn icon(
        self: *DrawBuilder,
        kind: icons_mod.IconKind,
        x: f32,
        y: f32,
        size: f32,
        color: theme.Color,
        stroke_width: f32,
    ) !void {
        _ = stroke_width;
        try icons_mod.emitIcon(self.buf, &self.len, kind, x, y, size, color, self.currentClip(), 0);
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

    /// Emits an auto-sized pill/tag container measuring `label` under `style` + `(pad_x, pad_y)`.
    /// Returns the emitted `[x, y, w, h]` bounding box.
    pub fn autoPill(
        self: *DrawBuilder,
        x: f32,
        y: f32,
        label: []const u8,
        style: atlas_mod.TextStyle,
        pad_x: f32,
        pad_y: f32,
        fill: theme.Color,
        border: theme.Color,
        node_id: u32,
    ) ![4]f32 {
        const tw = self.atlas.measureTextStyled(label, style);
        const w = @ceil(tw + pad_x * 2.0);
        const h = @ceil(@as(f32, @floatFromInt(style.px_height)) + pad_y * 2.0);
        const r = h * 0.5;
        try self.rectId(x, y, w, h, fill, border, if (border[3] > 0.01) 1.0 else 0.0, r, node_id);
        const tx = x + (w - tw) * 0.5;
        const ty = y + (h - @as(f32, @floatFromInt(style.px_height))) * 0.5;
        try self.atlas.emitTextStyled(self.buf, &self.len, label, tx, ty, style, self.currentClip());
        return .{ x, y, w, h };
    }

    /// Emits an auto-sized button with optional leading vector icon, measured text width,
    /// pointer cursor registration, and hit-test `node_id`. Returns `[x, y, w, h]`.
    pub fn autoButton(
        self: *DrawBuilder,
        x: f32,
        y: f32,
        label: []const u8,
        icon_opt: ?icons_mod.IconKind,
        style: atlas_mod.TextStyle,
        pad_x: f32,
        pad_y: f32,
        fill: theme.Color,
        border: theme.Color,
        radius: f32,
        node_id: u32,
    ) ![4]f32 {
        const tw = self.atlas.measureTextStyled(label, style);
        const icon_s: f32 = @floatFromInt(style.px_height);
        const icon_extra: f32 = if (icon_opt != null) (if (label.len > 0) icon_s + 6.0 else icon_s) else 0.0;
        const w = @ceil(tw + icon_extra + pad_x * 2.0);
        const h = @ceil(@as(f32, @floatFromInt(style.px_height)) + pad_y * 2.0);
        self.registerCursor(x, y, w, h, .pointer);
        try self.rectId(x, y, w, h, fill, border, if (border[3] > 0.01) 1.0 else 0.0, radius, node_id);

        var content_x = x + pad_x;
        const content_y = y + (h - icon_s) * 0.5;
        if (icon_opt) |ic| {
            try self.icon(ic, content_x, content_y, icon_s, style.color, 1.6);
            content_x += icon_s + 6.0;
        }
        if (label.len > 0) {
            try self.atlas.emitTextStyled(self.buf, &self.len, label, content_x, content_y, style, self.currentClip());
        }
        return .{ x, y, w, h };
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
        self.registerCursor(x, y, w, h, .pointer);
        try self.rectId(x, y, w, h, fill, border, if (border[3] > 0.01) 1.0 else 0.0, radius, node_id);
        if (label.len > 0 and w > 8.0 and h >= @as(f32, @floatFromInt(px_height))) {
            const pad_x: f32 = 8.0;
            const avail_w = @max(0.0, w - pad_x * 2.0);
            const tw = self.atlas.measureWidthWeighted(label, px_height, .regular);
            const tx = if (tw < avail_w) x + (w - tw) * 0.5 else x + pad_x;
            const ty = y + (h - @as(f32, @floatFromInt(px_height))) * 0.5;
            try self.textBox(tx, ty, avail_w, @floatFromInt(px_height), label, px_height, text_color, .ellipsis, 0.0);
        }
    }

    // -------------------------------------------------------------------------
    // Stateful Interactive Widget Kit (Focus Rings, Button, Tabs, Input, Slider, Dropdown, ScrollBar, Tooltip, Modal)
    // -------------------------------------------------------------------------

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

    /// Emits a stateful button with hover elevation, pressed tint, disabled muting, optional icon, and focus ring.
    pub fn statefulButton(
        self: *DrawBuilder,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        label: []const u8,
        icon_opt: ?icons_mod.IconKind,
        px_height: u16,
        state: WidgetState,
        radius: f32,
        node_id: u32,
    ) !void {
        self.registerCursor(x, y, w, h, if (state.disabled) .not_allowed else .pointer);
        const base_fill = if (state.active) self.tokens.accent else self.tokens.surface_elevated;
        const fill: theme.Color = if (state.disabled)
            .{ base_fill[0] * 0.5, base_fill[1] * 0.5, base_fill[2] * 0.5, 0.5 }
        else if (state.pressed)
            .{ @max(0.0, base_fill[0] - 0.06), @max(0.0, base_fill[1] - 0.06), @max(0.0, base_fill[2] - 0.06), base_fill[3] }
        else if (state.hovered)
            .{ @min(1.0, base_fill[0] + 0.06), @min(1.0, base_fill[1] + 0.06), @min(1.0, base_fill[2] + 0.06), base_fill[3] }
        else
            base_fill;

        const border = if (state.hovered or state.active) self.tokens.accent else self.tokens.border;
        const fg = if (state.disabled) self.tokens.text_muted else self.tokens.text_primary;

        if (state.focused and !state.disabled) {
            try self.focusRing(x, y, w, h, radius, self.tokens.accent);
        }
        try self.rectId(x, y, w, h, fill, border, 1.0, radius, node_id);

        const icon_s: f32 = @floatFromInt(px_height);
        const tw = self.atlas.measureWidthWeighted(label, px_height, .medium);
        const total_w = tw + (if (icon_opt != null) (if (label.len > 0) icon_s + 6.0 else icon_s) else 0.0);
        var cx = x + @max(8.0, (w - total_w) * 0.5);
        const cy = y + (h - icon_s) * 0.5;
        if (icon_opt) |ic| {
            try self.icon(ic, cx, cy, icon_s, fg, 1.6);
            cx += icon_s + 6.0;
        }
        if (label.len > 0 and w > 12.0) {
            try self.atlas.emitTextWeighted(self.buf, &self.len, label, cx, cy, px_height, .medium, fg, self.currentClip());
        }
    }

    /// Emits a horizontal segmented tab bar with active pill indicator, hover feedback, and per-tab `base_node_id + idx`.
    pub fn tabBar(
        self: *DrawBuilder,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        labels: []const []const u8,
        active_idx: usize,
        hovered_idx: ?usize,
        focused_idx: ?usize,
        base_node_id: u32,
    ) !void {
        if (labels.len == 0 or w <= 8.0 or h <= 8.0) return;
        try self.rect(x, y, w, h, self.tokens.surface, self.tokens.border, 1.0, 8.0);
        const pad: f32 = 3.0;
        const tab_w = @max(12.0, (w - pad * 2.0) / @as(f32, @floatFromInt(labels.len)));
        const tab_h = @max(8.0, h - pad * 2.0);
        for (labels, 0..) |lbl, idx| {
            const tx = x + pad + @as(f32, @floatFromInt(idx)) * tab_w;
            const ty = y + pad;
            const is_active = idx == active_idx;
            const is_hovered = if (hovered_idx) |hi| hi == idx else false;
            const is_focused = if (focused_idx) |fi| fi == idx else false;
            self.registerCursor(tx, ty, tab_w, tab_h, .pointer);
            if (is_active or is_hovered) {
                const fill: theme.Color = if (is_active) self.tokens.surface_elevated else .{ self.tokens.surface_elevated[0], self.tokens.surface_elevated[1], self.tokens.surface_elevated[2], 0.5 };
                const border: theme.Color = if (is_active) self.tokens.accent else .{ 0, 0, 0, 0 };
                try self.rectId(tx, ty, tab_w, tab_h, fill, border, if (is_active) 1.0 else 0.0, 6.0, base_node_id + @as(u32, @intCast(idx)));
            } else {
                try self.rectId(tx, ty, tab_w, tab_h, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, 0.0, 6.0, base_node_id + @as(u32, @intCast(idx)));
            }
            if (is_focused) {
                try self.focusRing(tx, ty, tab_w, tab_h, 6.0, self.tokens.accent);
            }
            const fg = if (is_active) self.tokens.text_primary else self.tokens.text_muted;
            const tw = self.atlas.measureWidthWeighted(lbl, 12, if (is_active) .semibold else .regular);
            const lx = tx + @max(4.0, (tab_w - tw) * 0.5);
            const ly = ty + (tab_h - 12.0) * 0.5;
            try self.atlas.emitTextWeighted(self.buf, &self.len, lbl, lx, ly, 12, if (is_active) .semibold else .regular, fg, self.currentClip());
        }
    }

    /// Emits a single-line text input box with placeholder fallback, selection highlight rect, I-beam caret, and focus ring.
    pub fn textInput(
        self: *DrawBuilder,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        text: []const u8,
        placeholder: []const u8,
        caret_byte: usize,
        sel_start: usize,
        sel_end: usize,
        state: WidgetState,
        node_id: u32,
    ) !void {
        self.registerCursor(x, y, w, h, if (state.disabled) .not_allowed else .text);
        if (state.focused and !state.disabled) {
            try self.focusRing(x, y, w, h, 7.0, self.tokens.accent);
        }
        const border = if (state.focused) self.tokens.accent else self.tokens.border;
        try self.rectId(x, y, w, h, self.tokens.surface, border, 1.0, 7.0, node_id);

        const pad_x: f32 = 10.0;
        const px_h: u16 = 13;
        const ty = y + (h - @as(f32, @floatFromInt(px_h))) * 0.5;
        const inner_clip = if (self.currentClip()) |cr|
            intersectRects(cr, .{ x + 4.0, y + 2.0, @max(0.0, w - 8.0), @max(0.0, h - 4.0) })
        else
            [4]f32{ x + 4.0, y + 2.0, @max(0.0, w - 8.0), @max(0.0, h - 4.0) };

        if (text.len > 0) {
            const s0 = @min(@min(sel_start, sel_end), text.len);
            const s1 = @min(@max(sel_start, sel_end), text.len);
            if (s1 > s0) {
                const sx0 = x + pad_x + self.atlas.measureWidthWeighted(text[0..s0], px_h, .regular);
                const sx1 = x + pad_x + self.atlas.measureWidthWeighted(text[0..s1], px_h, .regular);
                try self.push(.{
                    .rect = .{ sx0, ty - 2.0, @max(2.0, sx1 - sx0), @as(f32, @floatFromInt(px_h)) + 4.0 },
                    .radii = .{ 3, 3, 3, 3 },
                    .fill_rgba = .{ self.tokens.accent[0], self.tokens.accent[1], self.tokens.accent[2], 0.32 },
                    .clip_rect = inner_clip,
                    .flags = instance.Instance.FLAG_CLIP_ENABLED,
                });
            }
            try self.atlas.emitTextWeighted(self.buf, &self.len, text, x + pad_x, ty, px_h, .regular, self.tokens.text_primary, inner_clip);
        } else if (placeholder.len > 0) {
            try self.atlas.emitTextWeighted(self.buf, &self.len, placeholder, x + pad_x, ty, px_h, .regular, self.tokens.text_muted, inner_clip);
        }

        if (state.focused and !state.disabled) {
            const cb = @min(caret_byte, text.len);
            const cx = x + pad_x + self.atlas.measureWidthWeighted(text[0..cb], px_h, .regular);
            try self.push(.{
                .rect = .{ cx, ty - 1.0, 1.8, @as(f32, @floatFromInt(px_h)) + 2.0 },
                .fill_rgba = self.tokens.accent,
                .clip_rect = inner_clip,
                .flags = instance.Instance.FLAG_CLIP_ENABLED,
            });
        }
    }

    /// Emits a continuous horizontal slider with filled track, elevated thumb knob, and focus ring.
    pub fn slider(
        self: *DrawBuilder,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        value_01: f32,
        state: WidgetState,
        accent: theme.Color,
        node_id: u32,
    ) !void {
        const v = std.math.clamp(value_01, 0.0, 1.0);
        self.registerCursor(x, y, w, h, if (state.disabled) .not_allowed else .ew_resize);
        if (state.focused and !state.disabled) {
            try self.focusRing(x, y, w, h, h * 0.5, accent);
        }
        const track_h: f32 = 6.0;
        const track_y = y + (h - track_h) * 0.5;
        try self.rectId(x, track_y, w, track_h, self.tokens.surface_elevated, self.tokens.border, 1.0, 3.0, node_id);
        const fill_w = @max(track_h, w * v);
        try self.rect(x, track_y, fill_w, track_h, accent, .{ 0, 0, 0, 0 }, 0.0, 3.0);

        const knob_r: f32 = if (state.hovered or state.pressed) 8.0 else 7.0;
        const knob_x = std.math.clamp(x + w * v - knob_r, x, x + @max(0.0, w - knob_r * 2.0));
        const knob_y = y + h * 0.5 - knob_r;
        try self.push(.{
            .rect = .{ knob_x, knob_y, knob_r * 2.0, knob_r * 2.0 },
            .radii = .{ knob_r, knob_r, knob_r, knob_r },
            .fill_rgba = self.tokens.knob,
            .border_rgba = accent,
            .border_width = 1.5,
            .shadow_rgba = self.tokens.shadow,
            .shadow_blur = 4.0,
            .shadow_offset_y = 1.5,
            .node_id = node_id,
        });
    }

    /// Emits a dropdown trigger button with chevron icon and optional expanded popup menu.
    pub fn dropdown(
        self: *DrawBuilder,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        selected_label: []const u8,
        open: bool,
        options: []const []const u8,
        hovered_opt: ?usize,
        state: WidgetState,
        base_node_id: u32,
    ) !void {
        self.registerCursor(x, y, w, h, .pointer);
        if (state.focused) {
            try self.focusRing(x, y, w, h, 7.0, self.tokens.accent);
        }
        const border = if (open or state.focused or state.hovered) self.tokens.accent else self.tokens.border;
        try self.rectId(x, y, w, h, self.tokens.surface_elevated, border, 1.0, 7.0, base_node_id);
        const ty = y + (h - 13.0) * 0.5;
        try self.textBox(x + 10.0, ty, @max(8.0, w - 32.0), 15.0, selected_label, 13, self.tokens.text_primary, .ellipsis, 0.0);
        try self.icon(.chevron_down, x + w - 22.0, y + (h - 12.0) * 0.5, 12.0, self.tokens.text_muted, 1.6);

        if (open and options.len > 0) {
            const row_h: f32 = 28.0;
            const menu_h = @as(f32, @floatFromInt(options.len)) * row_h + 8.0;
            const menu_y = y + h + 4.0;
            try self.push(.{
                .rect = .{ x, menu_y, w, menu_h },
                .radii = .{ 8, 8, 8, 8 },
                .fill_rgba = .{ self.tokens.surface_elevated[0], self.tokens.surface_elevated[1], self.tokens.surface_elevated[2], 1.0 },
                .border_rgba = self.tokens.border,
                .border_width = 1.0,
                .shadow_rgba = self.tokens.shadow,
                .shadow_blur = 10.0,
                .shadow_offset_y = 4.0,
            });
            for (options, 0..) |opt, idx| {
                const ry = menu_y + 4.0 + @as(f32, @floatFromInt(idx)) * row_h;
                const is_hov = if (hovered_opt) |ho| ho == idx else false;
                self.registerCursor(x + 4.0, ry, w - 8.0, row_h, .pointer);
                if (is_hov) {
                    try self.rectId(x + 4.0, ry, w - 8.0, row_h, .{ self.tokens.accent[0], self.tokens.accent[1], self.tokens.accent[2], 0.22 }, .{ 0, 0, 0, 0 }, 0.0, 5.0, base_node_id + 1 + @as(u32, @intCast(idx)));
                } else {
                    try self.rectId(x + 4.0, ry, w - 8.0, row_h, .{ 0, 0, 0, 0 }, .{ 0, 0, 0, 0 }, 0.0, 5.0, base_node_id + 1 + @as(u32, @intCast(idx)));
                }
                try self.textBox(x + 12.0, ry + (row_h - 13.0) * 0.5, @max(8.0, w - 24.0), 15.0, opt, 13, self.tokens.text_primary, .ellipsis, 0.0);
            }
        }
    }

    /// Emits a vertical scrollbar track + proportional thumb for scroll containers.
    pub fn scrollBar(
        self: *DrawBuilder,
        x: f32,
        y: f32,
        w: f32,
        h: f32,
        scroll_y: f32,
        content_h: f32,
        viewport_h: f32,
        thumb_hovered: bool,
        node_id: u32,
    ) !void {
        if (content_h <= viewport_h or h <= 8.0) return;
        const r = w * 0.5;
        try self.rect(x, y, w, h, .{ self.tokens.surface[0], self.tokens.surface[1], self.tokens.surface[2], 0.45 }, .{ 0, 0, 0, 0 }, 0.0, r);
        const ratio = std.math.clamp(viewport_h / content_h, 0.08, 1.0);
        const thumb_h = @max(18.0, h * ratio);
        const max_scroll = @max(1.0, content_h - viewport_h);
        const t = std.math.clamp(scroll_y / max_scroll, 0.0, 1.0);
        const thumb_y = y + (h - thumb_h) * t;
        self.registerCursor(x, thumb_y, w, thumb_h, .grab);
        const thumb_col = if (thumb_hovered) self.tokens.accent else self.tokens.text_muted;
        try self.rectId(x, thumb_y, w, thumb_h, thumb_col, .{ 0, 0, 0, 0 }, 0.0, r, node_id);
    }

    /// Emits a viewport-clamped floating tooltip near `(anchor_x, anchor_y)`.
    pub fn tooltip(
        self: *DrawBuilder,
        anchor_x: f32,
        anchor_y: f32,
        viewport_w: f32,
        viewport_h: f32,
        text: []const u8,
    ) !void {
        if (text.len == 0) return;
        const tw = self.atlas.measureWidthWeighted(text, 12, .medium);
        const box_w = tw + 16.0;
        const box_h: f32 = 24.0;
        const tx = std.math.clamp(anchor_x, 6.0, @max(6.0, viewport_w - box_w - 6.0));
        const ty = if (anchor_y - box_h - 6.0 >= 4.0)
            anchor_y - box_h - 6.0
        else
            @min(@max(4.0, viewport_h - box_h - 4.0), anchor_y + 18.0);
        try self.push(.{
            .rect = .{ tx, ty, box_w, box_h },
            .radii = .{ 6, 6, 6, 6 },
            .fill_rgba = .{ self.tokens.surface_elevated[0], self.tokens.surface_elevated[1], self.tokens.surface_elevated[2], 1.0 },
            .border_rgba = self.tokens.border,
            .border_width = 1.0,
            .shadow_rgba = self.tokens.shadow,
            .shadow_blur = 8.0,
            .shadow_offset_y = 2.0,
        });
        try self.atlas.emitTextWeighted(self.buf, &self.len, text, tx + 8.0, ty + 6.0, 12, .medium, self.tokens.text_primary, self.currentClip());
    }

    /// Emits a dimmed backdrop scrim and centered opaque modal dialog card, returning the dialog's `[x, y, w, h]` body rect.
    pub fn modalDialog(
        self: *DrawBuilder,
        viewport_w: f32,
        viewport_h: f32,
        dialog_w: f32,
        dialog_h: f32,
        title: []const u8,
        node_id: u32,
    ) ![4]f32 {
        try self.rect(0, 0, viewport_w, viewport_h, .{ 0.0, 0.0, 0.0, 0.55 }, .{ 0, 0, 0, 0 }, 0.0, 0.0);
        const dx = @max(12.0, (viewport_w - dialog_w) * 0.5);
        const dy = @max(12.0, (viewport_h - dialog_h) * 0.5);
        try self.push(.{
            .rect = .{ dx, dy, dialog_w, dialog_h },
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = .{ self.tokens.surface[0], self.tokens.surface[1], self.tokens.surface[2], 1.0 },
            .border_rgba = self.tokens.border,
            .border_width = 1.2,
            .shadow_rgba = self.tokens.shadow,
            .shadow_blur = 18.0,
            .shadow_offset_y = 6.0,
            .node_id = node_id,
        });
        if (title.len > 0) {
            try self.atlas.emitTextWeighted(self.buf, &self.len, title, dx + 18.0, dy + 16.0, 15, .semibold, self.tokens.text_primary, self.currentClip());
        }
        return .{ dx + 18.0, dy + 44.0, @max(0.0, dialog_w - 36.0), @max(0.0, dialog_h - 60.0) };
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

test "kit declarative VStack/HStack/Grid layout, auto-sized containers, paragraph wrapping, and stateful widget kit" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var buf: [512]instance.Instance = @splat(.{});
    const dark = theme.resolve(true);
    var ui = DrawBuilder.init(&buf, dark, ga);

    ui.beginVStack(16, 16, 420, 320, 12, 10);
    const header_slot = ui.nextSlot(0, 32);
    const tabs = [_][]const u8{ "Canvas", "Layers", "Export" };
    try ui.tabBar(header_slot[0], header_slot[1], header_slot[2], header_slot[3], &tabs, 0, 1, 0, 100);

    const input_slot = ui.nextSlot(0, 32);
    try ui.textInput(input_slot[0], input_slot[1], input_slot[2], input_slot[3], "burin_studio.zig", "Search...", 5, 0, 5, .{ .focused = true }, 200);

    const slider_slot = ui.nextSlot(0, 24);
    try ui.slider(slider_slot[0], slider_slot[1], slider_slot[2], slider_slot[3], 0.72, .{ .hovered = true }, dark.accent, 300);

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

    const btn_box = try ui.autoButton(
        para_slot[0],
        para_slot[1] + 64.0,
        "Render",
        .play,
        .{ .family = .ui_sans, .weight = .semibold, .px_height = 13, .color = dark.text_primary },
        12.0,
        7.0,
        dark.accent,
        dark.border,
        8.0,
        400,
    );
    try std.testing.expect(btn_box[2] > 50.0 and btn_box[3] >= 25.0);

    try ui.scrollBar(444, 16, 8, 240, 60.0, 720.0, 240.0, true, 500);
    ui.endStack();

    try std.testing.expect(ui.len > 25);
}
