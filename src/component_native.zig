//! Native component frames use logical dp. Keep the atlas and action surface
//! across frames, and start each frame with a fresh DrawBuilder.
//! Pass builder.slice() and the updated glyph atlas to the chosen backend.
//! Dispatch actions by model ID via State.edit / State.activate. The host
//! supplies editing, selection and IME. Only visible controls are published.
//!
//! Groups lay out full-width cells with their own spacing and decoration.
//! Text alignment applies within leaves. Font weights map to four atlas
//! faces at 8–64 logical pixels. Controls have a 44 dp minimum and textareas grow with their value.
//! Layout uses the first usable fold pane and up to 2048 boxes per frame.
const std = @import("std");
const ui = @import("components.zig");
const controls = @import("component_control.zig");
const kit = @import("kit.zig");
const atlas = @import("atlas.zig");
const theme = @import("theme.zig");
const viewport = @import("viewport.zig");
const a11y = @import("a11y.zig");
const Rect = [4]f32;
const Text = []const u8;
const Item = a11y.ActionItem;

pub const Scroll = struct { offset: f32, max_offset: f32 };

/// Start at the top, revealing the focused control if necessary.
pub fn draw(app: ui.App, state: *const ui.State, vp: viewport.ViewportMetrics, builder: *kit.DrawBuilder, actions: *a11y.ActionSurface) !void {
    _ = try frame(app, state, vp, builder, actions, null, null, &.{}, &.{});
}

/// Pass the previous offset plus the wheel or drag delta. Explicit scrolling
/// takes precedence over focus, including while a textarea owns the keyboard.
pub fn drawScrolled(app: ui.App, state: *const ui.State, vp: viewport.ViewportMetrics, builder: *kit.DrawBuilder, actions: *a11y.ActionSurface, offset: f32) !Scroll {
    if (!std.math.isFinite(offset)) return error.InvalidScroll;
    return frame(app, state, vp, builder, actions, offset, null, &.{}, &.{});
}

/// One retained value per mounted component surface. No caller-owned node or
/// frame pointers survive drawWithScroll. Explicit IDs survive sibling reordering.
/// Without an ID a region is identified by its page and its preorder ordinal
/// among all of the page's scroll groups, including those the width hides.
pub const ScrollState = struct {
    const Entry = struct {
        id: ?u32,
        ordinal: u32 = 0,
        clip: Rect = @splat(0),
        scroll: Scroll = .{ .offset = 0, .max_offset = 0 },
    };
    /// The offset of a pane outside its visibility range or collapsed.
    const Dormant = struct { id: ?u32, ordinal: u32, offset: f32 };
    const capacity = @import("scroll.zig").MAX_SCROLL_VIEWPORTS;
    entries: [capacity]Entry = undefined,
    count: usize = 0,
    // Dormant offsets have their own bound, so a full set of active panes
    // never displaces them. Panes at the top need no record. The most
    // recently active come first. When more go dormant than fit, the pane
    // that has been dormant longest is evicted and returns at the top.
    dormant: [capacity]Dormant = undefined,
    dormant_count: usize = 0,
    page: ?usize = null,
    focus: u32 = 0,
    // Preserve fully visible focus across late layout changes. A manual
    // offset change takes precedence until the next painted frame.
    focus_visible: bool = false,
    root: Scroll = .{ .offset = 0, .max_offset = 0 },
    area: Rect = @splat(0),

    /// Mounted scrollports only. A dormant pane is not a target until it is drawn again.
    pub fn get(self: *const ScrollState, id: u32) ?Scroll {
        if (id == 0) return self.root;
        for (self.entries[0..self.count]) |e| if (e.id == id) return e.scroll;
        return null;
    }

    fn same(id: ?u32, ordinal: u32, other_id: ?u32, other_ordinal: u32) bool {
        if (id) |key| return other_id == key;
        return other_id == null and other_ordinal == ordinal;
    }

    // Active or dormant offset for restoring a pane when it is laid out.
    fn retained(self: *const ScrollState, id: ?u32, ordinal: u32) ?f32 {
        for (self.entries[0..self.count]) |e| if (same(id, ordinal, e.id, e.ordinal)) return e.scroll.offset;
        for (self.dormant[0..self.dormant_count]) |d| if (same(id, ordinal, d.id, d.ordinal)) return d.offset;
        return null;
    }

    // Panes that left view this frame precede older dormant offsets, so
    // truncation at the bound evicts the longest dormant first.
    fn retire(self: *ScrollState, old: *const ScrollState) void {
        for (old.entries[0..old.count]) |e| self.keep(e.id, e.ordinal, e.scroll.offset);
        for (old.dormant[0..old.dormant_count]) |d| self.keep(d.id, d.ordinal, d.offset);
    }

    fn keep(self: *ScrollState, id: ?u32, ordinal: u32, offset: f32) void {
        if (offset == 0 or self.dormant_count == self.dormant.len or self.retained(id, ordinal) != null) return;
        self.dormant[self.dormant_count] = .{ .id = id, .ordinal = ordinal, .offset = offset };
        self.dormant_count += 1;
    }

    fn move(self: *ScrollState, target: *Scroll, delta: f32) bool {
        if (!std.math.isFinite(delta)) return false;
        const old = target.offset;
        target.offset = std.math.clamp(old + delta, 0, target.max_offset);
        if (old == target.offset) return false;
        self.focus_visible = false;
        return true;
    }

    /// Target an explicit scroll_id, or zero for the document.
    pub fn scrollBy(self: *ScrollState, id: u32, delta: f32) bool {
        if (id == 0) return self.move(&self.root, delta);
        for (self.entries[0..self.count]) |*e| if (e.id == id) return self.move(&e.scroll, delta);
        return false;
    }

    fn contains(r: Rect, x: f32, y: f32) bool {
        return x >= r[0] and y >= r[1] and x < r[0] + r[2] and y < r[1] + r[3];
    }

    /// Route logical dp at a point to the innermost visible scrollport.
    /// When it reaches an edge the next gesture can move an ancestor.
    pub fn scrollAt(self: *ScrollState, x: f32, y: f32, delta: f32) bool {
        if (!contains(self.area, x, y)) return false;
        var i = self.count;
        while (i > 0) {
            i -= 1;
            const e = &self.entries[i];
            if (contains(e.clip, x, y) and self.move(&e.scroll, delta)) return true;
        }
        return self.move(&self.root, delta);
    }
};

/// Retain scrolls alongside State and give Input.scroll_state the same pointer.
/// Legacy draw/drawScrolled keep the single document scroll fallback.
pub fn drawWithScroll(app: ui.App, state: *const ui.State, vp: viewport.ViewportMetrics, builder: *kit.DrawBuilder, actions: *a11y.ActionSurface, scrolls: *ScrollState) !Scroll {
    return frame(app, state, vp, builder, actions, null, scrolls, &.{}, &.{});
}

const images = @import("image_atlas.zig");
/// Bind existing atlas entries by the same asset path used on the web.
/// The renderer borrows this table only for the duration of the draw.
pub const ImageAsset = struct { src: Text, entry: images.ImageEntry };

/// Supports normal and multiply image compositing via the atlas backend. Missing entries,
/// uneven sprite grids and unoccupied slots fall back to the accessible description.
pub fn drawWithImages(app: ui.App, state: *const ui.State, vp: viewport.ViewportMetrics, builder: *kit.DrawBuilder, actions: *a11y.ActionSurface, scrolls: ?*ScrollState, assets: []const ImageAsset) !Scroll {
    return frame(app, state, vp, builder, actions, null, scrolls, assets, &.{});
}

pub const FontAsset = @import("component_fonts.zig").FontAsset;

/// Use the same family declarations as HTML. The caller parses static TTF bytes into
/// resident storage once, independently of frame construction and image uploads.
pub fn drawWithAssets(app: ui.App, state: *const ui.State, vp: viewport.ViewportMetrics, builder: *kit.DrawBuilder, actions: *a11y.ActionSurface, scrolls: ?*ScrollState, assets: []const ImageAsset, fonts: []const FontAsset) !Scroll {
    return frame(app, state, vp, builder, actions, null, scrolls, assets, fonts);
}

fn revealOffset(old: f32, top: f32, bottom: f32, height: f32) f32 {
    if (top < old or bottom - top >= height) return top;
    if (bottom > old + height) return @max(top, bottom - height + 8);
    return old;
}

fn frame(app: ui.App, state: *const ui.State, vp: viewport.ViewportMetrics, b: *kit.DrawBuilder, actions: *a11y.ActionSurface, offset: ?f32, retained: ?*ScrollState, assets: []const ImageAsset, fonts: []const FontAsset) !Scroll {
    try ui.validate(app);
    if (state.page >= app.pages.len) return error.InvalidPage;
    var area = try vp.usableRect();
    if (try vp.foldPanes()) |panes| area = panes[0];
    if (b.clip_depth >= kit.MAX_CLIP_DEPTH) return error.ClipDepthExceeded;
    b.pushClip(area);
    defer b.popClip();
    const palette = app.tokens orelse ui.Tokens{};
    var f: Frame = .{ .app = app, .state = state, .b = b, .focus_color = rgba(palette.focusColor()), .scale = vp.font_scale, .clip = b.currentClip().? };
    f.assets = assets;
    f.fonts = fonts;
    f.viewport_clip = f.clip;
    f.previous = retained;
    f.next.area = f.clip;
    f.next.page = state.page;
    f.next.focus = state.focus;
    var base: f32 = 0;
    if (retained) |old| {
        if (old.page == state.page) base = old.root.offset;
        f.reveal_focus = old.focus_visible or old.page != state.page or old.focus != state.focus or !std.meta.eql(old.area, f.clip);
    }
    const height = try f.layout(area);
    if (f.deferred) {
        // Vertical flex allocation is known only after intrinsic measurement.
        // Resolve those scrollports against their final track sizes.
        f.resolving = true;
        f.focus_measured = false;
        f.box_index = 0;
        f.track_index = 0;
        f.scroll_index = 0;
        f.ordinal = 0;
        _ = try f.layout(area);
    }
    if (retained != null) {
        if (f.focus_measured and f.reveal_focus) base = revealOffset(base, f.focus_top - area[1], f.focus_bottom - area[1], area[3]);
        f.reveal = base;
    }
    const limit = @max(0, height - area[3]);
    const scroll = std.math.clamp(offset orelse f.reveal, 0, limit);
    try f.decorate(area, ui.resolve(app, .app, .{}), 0);
    f.paint = true;
    f.next.count = f.scroll_index;
    f.scroll_index = 0;
    f.box_index = 0;
    f.track_index = 0;
    area[1] -= scroll;
    _ = try f.layout(area);
    if (b.truncated) return error.BufferFull;
    actions.publish(f.items[0..f.count]);
    actions.component_width = f.viewport_clip[2];
    actions.clearFocus();
    if (actions.findById(state.focus)) |item| {
        if (item.canFocus()) try actions.focusById(state.focus);
    }
    f.next.root = .{ .offset = scroll, .max_offset = limit };
    if (retained) |old| {
        if (old.page == state.page) f.next.retire(old);
        old.* = f.next;
    }
    return f.next.root;
}

// Scroll groups in a subtree, counted as groupWithSummary would reach them.
fn scrollports(raw: ui.Node) u32 {
    var node = raw;
    var arrangement: ?ui.Layout = null;
    while (node == .styled) {
        if (arrangement == null) arrangement = node.styled.layout;
        node = node.styled.child.*;
    }
    const scroll = if (arrangement) |spec| spec.scroll else false;
    const children: []const ui.Node, const own: u32 = switch (node) {
        .column, .row, .card, .list, .list_row => |items| .{ items, @intFromBool(scroll) },
        .fragment => |fragment| .{ fragment.children, 0 },
        .form => |form| .{ form.children, 0 },
        .disclosure => |d| .{ d.children, 0 },
        else => return 0,
    };
    var n = own;
    for (children) |child| n += scrollports(child);
    return n;
}

fn dp(n: u16) f32 {
    return @floatFromInt(n);
}

fn padding(s: ui.Resolved, w: f32) f32 {
    return @min(w / 3, dp(s.padding));
}

fn rgba(v: u32) theme.Color {
    var color: theme.Color = undefined;
    inline for (0..4) |i| color[i] = @as(f32, @floatFromInt((v >> ((3 - i) * 8)) & 255)) / 255;
    return color;
}

fn clampTrack(t: ui.Track, value: f32) f32 {
    return t.clamp(value);
}

const Frame = struct {
    const Box = struct { height: f32, text_height: f32 };
    app: ui.App,
    state: *const ui.State,
    assets: []const ImageAsset = &.{},
    fonts: []const FontAsset = &.{},
    b: *kit.DrawBuilder,
    focus_color: theme.Color,
    scale: f32,
    clip: Rect,
    paint: bool = false,
    reveal: f32 = 0,
    items: [a11y.MAX_SURFACE_ACTIONS]Item = undefined,
    count: usize = 0,
    // Preorder heights let the paint pass emit backgrounds first
    // without remeasuring subtrees at every nesting level.
    boxes: [2048]Box = undefined,
    box_index: usize = 0,
    // Reserve contiguous child extents before descending into nested columns.
    track_heights: [2048]f32 = undefined,
    track_index: usize = 0,
    focus_measured: bool = false,
    focus_top: f32 = 0,
    focus_bottom: f32 = 0,
    viewport_clip: Rect = undefined,
    previous: ?*const ScrollState = null,
    next: ScrollState = .{},
    scroll_index: usize = 0,
    ordinal: u32 = 0,
    reveal_focus: bool = false,
    resolving: bool = false,
    deferred: bool = false,
    inherited: ?f32 = null,

    fn px(self: *Frame, size: f32) u16 {
        return atlas.clampFontPxHeight(@intFromFloat(std.math.clamp(@round(size * self.scale), 8, 64)));
    }

    fn layout(self: *Frame, area: Rect) !f32 {
        const root = ui.resolve(self.app, .app, .{});
        const pad = padding(root, area[2]);
        const gap = dp(root.gap);
        const limit = self.app.max_width orelse 0;
        const w = if (limit == 0) area[2] - 2 * pad else @min(dp(limit), area[2] - 2 * pad);
        const x = area[0] + (area[2] - w) / 2;
        var y = area[1] + pad;
        if (self.app.show_name) y += try self.render(.{ .text = self.app.name }, x, y, w) + gap;
        if (self.app.navigation.len > 0) y += try self.group(self.app.navigation, .nav, .{}, x, y, w) + gap;
        const panel_width = dp(self.app.panel_width orelse 0);
        const side = panel_width > 0 and area[2] >= dp(self.app.panel_collapse_below) and
            w > panel_width + gap and self.app.panel.len > 0;
        const panel_w = if (side) panel_width else w;
        const main_w = if (side) w - panel_w - gap else w;
        const leading = side and self.app.panel_side == .start;
        const main_x = if (leading) x + panel_w + gap else x;
        var bottom = y + try self.group(self.app.pages[self.state.page].children, .page, .{}, main_x, y, main_w);
        if (self.app.panel.len > 0) {
            const top = if (side) y else bottom + gap;
            bottom = @max(bottom, top + try self.group(self.app.panel, .panel, .{}, if (leading) x else x + w - panel_w, top, panel_w));
        }
        return @max(dp(root.min_height), bottom + pad - area[1]);
    }

    fn box(self: *Frame) !*Box {
        if (self.box_index == self.boxes.len) return error.TooManyBoxes;
        const h = &self.boxes[self.box_index];
        self.box_index += 1;
        return h;
    }

    fn decorate(self: *Frame, r: Rect, s: ui.Resolved, id: u32) !void {
        if (id == 0 and s.background & 255 == 0 and s.border_width == 0) return;
        try self.b.rectId(r[0], r[1], r[2], r[3], rgba(s.background), rgba(s.border), dp(s.border_width), dp(s.radius), id);
    }

    const StyledNode = struct {
        node: ui.Node,
        style: ui.Style,
        layout: ?ui.Layout,
    };

    // Intrinsic measurement and drawing must use the same resolved wrappers.
    fn unwrap(self: *const Frame, raw: ui.Node) ?StyledNode {
        var node = raw;
        var style: ui.Style = .{};
        var arrangement: ?ui.Layout = null;
        while (node == .styled) {
            if (arrangement == null) arrangement = node.styled.layout;
            style = node.styled.style.overlay(style);
            node = node.styled.child.*;
        }
        if (node == .hidden or node == .action) return null;
        // A frame's own box does not carry over to the link in its place.
        if (node == .embed) {
            const link = node.embed.link();
            node = .{ .link = link };
            style = .{};
        }
        style = if (node == .link) ui.linkOverrides(self.app, node.link, style) else ui.nodeStyle(node).overlay(style);
        return .{ .node = node, .style = style, .layout = arrangement };
    }

    fn groupChildVisible(self: *const Frame, child: anytype, mask: []const bool, i: usize) bool {
        if (@TypeOf(child) == ui.Link) return true;
        return if (mask.len != 0) mask[i] else self.occupiesSpace(child);
    }

    fn occupiesSpace(self: *const Frame, raw: ui.Node) bool {
        const node = raw.viewportContent(self.viewport_clip[2]) orelse return false;
        return node != .hidden and node != .action;
    }

    fn preferred(self: *Frame, raw: ui.Node) f32 {
        const resolved = self.unwrap(raw) orelse return 0;
        const node = resolved.node;
        const arrangement = resolved.layout;
        const style = resolved.style;
        const role = ui.nodeRole(node);
        const r = ui.resolve(self.app, role, style);
        const pad = 2 * dp(r.padding);
        const text = switch (node) {
            .column, .row, .card, .list, .list_row => |children| {
                var width: f32 = 0;
                const spec = arrangement orelse ui.Layout{};
                const row = role == .row and self.viewport_clip[2] >= dp(spec.collapse_below);
                var seen = false;
                for (children, 0..) |child, i| {
                    if (!self.occupiesSpace(child)) continue;
                    const track = if (row and spec.tracks.len != 0) spec.tracks[i] else ui.Track{};
                    const size = clampTrack(track, if (track.fixed) |fixed| dp(fixed) else self.preferred(child));
                    width = if (row) width + size + (if (seen) dp(r.gap) else @as(f32, 0)) else @max(width, size);
                    seen = true;
                }
                return width + pad;
            },
            inline .heading, .title, .caption, .text, .alert, .status, .badge => |v| v,
            inline .link, .input, .textarea, .checkbox, .select, .submit, .palette_button => |v| v.label,
            .disclosure => |v| v.summary,
            inline .form, .fragment => |form| {
                var width: f32 = 0;
                for (form.children) |child| {
                    if (self.occupiesSpace(child)) width = @max(width, self.preferred(child));
                }
                return width + pad;
            },
            .image, .figure => {
                const img = if (node == .image) node.image else node.figure.image;
                const img_w = if (self.lookup(img)) |entry|
                    if (img.width) |width| dp(width) else dp(img.height orelse entry.h) * entry.aspect()
                else
                    @max(dp(img.width orelse 0), self.b.atlas.measureTextStyled(img.alt, self.textStyle(r, role, style)));
                const cap_w: f32 = if (node == .figure and node.figure.caption.len != 0)
                    self.preferred(.{ .caption = node.figure.caption })
                else
                    0;
                return @max(pad + img_w, cap_w);
            },
            inline .audio, .video => |clip| {
                const cap_w: f32 = if (clip.caption.len != 0) self.preferred(.{ .caption = clip.caption }) else 0;
                return @max(pad + self.b.atlas.measureTextStyled(clip.label, self.textStyle(r, role, style)), cap_w);
            },
            .code => |code| {
                var width: f32 = 0;
                var lines = std.mem.splitScalar(u8, code.text, '\n');
                while (lines.next()) |line| width = @max(width, self.b.atlas.measureTextStyled(line, self.textStyle(r, role, style)));
                return pad + width;
            },
            .audio_deck => |deck| deck.label,
            .divider => return @max(1, dp(r.border_width)),
            .hidden, .styled, .embed, .action => unreachable,
        };
        return pad + self.b.atlas.measureTextStyled(text, self.textStyle(r, role, style));
    }

    fn group(self: *Frame, children: anytype, role: ui.Role, overrides: ui.Style, x: f32, y: f32, w: f32) anyerror!f32 {
        return self.groupWithSummary(children, role, overrides, x, y, w, null, null);
    }

    // An identified summary is a toggle and anonymous ones are plain text.
    const Summary = struct { label: Text, id: u32 = 0, open: bool = false };

    fn groupWithSummary(self: *Frame, children: anytype, role: ui.Role, overrides: ui.Style, x: f32, y: f32, w: f32, summary: ?Summary, arrangement: ?ui.Layout) anyerror!f32 {
        const s = ui.resolve(self.app, role, overrides);
        const bounds = try self.box();
        if (self.paint and self.visible(y, bounds.height)) try self.decorate(.{ x, y, w, bounds.height }, s, 0);
        const pad = padding(s, w);
        const gap = dp(s.gap);
        const inner = w - 2 * pad;
        const layout_spec = arrangement orelse ui.Layout{};
        const tracks = layout_spec.tracks;
        // Explicit tracks retain their source indices, including dormant cells.
        // Ordinary groups can stream past hidden fields without storing a mask.
        var storage: [2048]bool = undefined;
        if (tracks.len > storage.len) return error.TooManyBoxes;
        const mask = storage[0..tracks.len];
        var count: usize = 0;
        if (tracks.len != 0 or role == .row or role == .nav) {
            for (children, 0..) |child, i| {
                const occupies = @TypeOf(child) == ui.Link or self.occupiesSpace(child);
                if (tracks.len != 0) mask[i] = occupies;
                if (occupies) count += 1;
            }
        }
        const n: f32 = @floatFromInt(count);
        const collapsed = self.viewport_clip[2] < dp(layout_spec.collapse_below);
        const height = if (collapsed) 0 else switch (layout_spec.height) {
            .natural => @as(f32, 0),
            .fixed => |value| dp(value),
            .viewport => self.viewport_clip[3],
        };
        const captured = !self.focus_measured;
        const inherited = self.inherited;
        self.inherited = null;
        const old_clip = self.clip;
        var lane: ?*ScrollState.Entry = null;
        var shift: f32 = 0;
        var port_height = height;
        const ordinal = self.ordinal;
        if (layout_spec.scroll) self.ordinal += 1;
        if (self.previous) |old| if (layout_spec.scroll and !collapsed) {
            if (self.scroll_index == self.next.entries.len) return error.TooManyScrollports;
            const i = self.scroll_index;
            self.scroll_index += 1;
            const e = &self.next.entries[i];
            lane = e;
            if (height == 0) port_height = inherited orelse 0;
            if (self.paint) {
                if (self.b.clip_depth >= kit.MAX_CLIP_DEPTH) return error.ClipDepthExceeded;
                self.b.pushClip(.{ x, y, w, bounds.height });
                self.clip = self.b.currentClip().?;
                e.clip = self.clip;
                shift = e.scroll.offset;
            } else {
                e.* = .{ .id = layout_spec.scroll_id, .ordinal = ordinal };
                if (old.page == self.state.page) if (old.retained(e.id, e.ordinal)) |prior| {
                    e.scroll.offset = prior;
                };
            }
        };
        defer if (lane != null and self.paint) {
            self.b.popClip();
            self.clip = old_clip;
        };
        const vertical = role == .column and tracks.len > 0 and !collapsed;
        var across = !collapsed and (role == .row or role == .nav) and n > 0;
        const available = @max(0, (if (across) inner else height - 2 * pad) - @max(0, n - 1) * gap);
        var natural: f32 = 0;
        var minimum: f32 = 0;
        if (across) for (children, 0..) |child, i| {
            if (!self.groupChildVisible(child, mask, i)) continue;
            const node: ui.Node = if (@TypeOf(child) == ui.Link) .{ .link = child } else child;
            const t = if (tracks.len == 0) ui.Track{} else tracks[i];
            if (t.weight != null) {
                minimum += @max(1, dp(t.min));
                continue;
            }
            natural += clampTrack(t, if (t.fixed) |v| dp(v) else self.preferred(node));
        };
        if (across and (natural + minimum > available or available <= 0)) across = false;
        const unit = if (across and minimum > 0) ui.Track.unitVisible(tracks, @max(0, available - natural), null, mask) else 0;
        const slots = if (vertical) children.len else 0;
        if (slots > self.track_heights.len - self.track_index) return error.TooManyBoxes;
        const heights = self.track_heights[self.track_index..][0..slots];
        self.track_index += slots;
        var focus_child: usize = 0;
        var offset: f32 = 0;
        var h: f32 = 0;
        if (summary) |head| {
            const style = self.textStyle(s, role, overrides);
            const line = style.lineHeightPx();
            // Keep every wrapped line clear of the first-line chevron.
            const gutter = if (head.id == 0) 0 else @min(inner / 3, line);
            h = try self.paragraph(head.label, x + pad + gutter, y + pad, inner - gutter, style, s.alignment);
            if (head.id != 0) {
                if (self.paint and gutter > 0 and self.visible(y + pad, line)) {
                    try self.chevron(x + pad, y + pad + line / 2, gutter, style.color, head.open);
                }
                h = try self.toggle(head, s, .{ x, y, w, @max(44, pad + h) }) - pad;
            }
        }
        var seen = summary != null;
        for (children, 0..) |child, i| {
            if (!self.groupChildVisible(child, mask, i)) {
                // Count omitted panes so later anonymous panes keep their own offsets.
                if (@TypeOf(child) == ui.Node and self.previous != null and !self.paint) self.ordinal += scrollports(child);
                continue;
            }
            if (!across and seen) h += gap;
            seen = true;
            const track = if (tracks.len == 0) ui.Track{} else tracks[i];
            const node: ui.Node = if (@TypeOf(child) == ui.Link) .{ .link = child } else child;
            const cell = if (across) clampTrack(track, if (track.weight) |weight| unit * dp(weight) else if (track.fixed) |v| dp(v) else self.preferred(node)) else inner;
            const left = x + pad + offset;
            if (across) offset += cell + gap;
            const top = y - shift + pad + if (across) @as(f32, 0) else h;
            const had_focus = self.focus_measured;
            // A weight shares a finite budget. In natural flow the child's
            // intrinsic height must reach the page scroller instead.
            const bounded_track = track.fixed != null or (track.weight != null and height > 0);
            self.inherited = if (across and height > 0) @max(0, height - 2 * pad) else if (vertical and bounded_track) blk: {
                if (!self.paint and !self.resolving) self.deferred = self.previous != null;
                break :blk if (self.paint or self.resolving) heights[i] else 0;
            } else null;
            const size = try self.render(node, left, top, cell);
            self.inherited = null;
            if (vertical and !self.paint and !self.resolving) {
                if (!had_focus and self.focus_measured) focus_child = i;
                heights[i] = size;
                if (track.weight == null) natural += @max(size, clampTrack(track, if (track.fixed) |v| dp(v) else size));
            }
            h = if (across) @max(h, size) else h + (if (vertical and (self.paint or self.resolving)) heights[i] else size);
        }
        if (vertical and !self.paint and !self.resolving) {
            // Resolve once, after every intrinsic height is known. Honor the
            // page scroller's guarantee that content remains reachable.
            const scale = ui.Track.unitVisible(tracks, @max(0, available - natural), heights, mask);
            for (tracks, heights, 0..) |track, *extent, i| {
                if (!mask[i]) continue;
                const basis = if (track.weight) |weight| scale * dp(weight) else if (track.fixed) |v| dp(v) else extent.*;
                const size = @max(extent.*, clampTrack(track, basis));
                const extra = size - extent.*;
                extent.* = size;
                h += extra;
                if (i < focus_child) {
                    self.reveal += extra;
                    // Retained focus is revealed from measured coordinates,
                    // including expansion from a minimum-only sibling.
                    self.focus_top += extra;
                    self.focus_bottom += extra;
                }
            }
        }
        const full = @max(dp(s.min_height), height, h + 2 * pad);
        bounds.height = full;
        if (lane) |e| {
            // An exhausted vertical track cannot provide a usable scrollport.
            // Keep its minimum reachable rather than clipping it to zero.
            if (height != 0 or inherited != null) bounds.height = @max(1, port_height);
            if (!self.paint) {
                const limit = @max(0, full - bounds.height);
                const focused = captured and self.focus_measured;
                var pos = e.scroll.offset;
                if (focused and self.reveal_focus) pos = revealOffset(pos, self.focus_top - y, self.focus_bottom - y, bounds.height);
                e.scroll = .{ .offset = std.math.clamp(pos, 0, limit), .max_offset = limit };
                if (focused) {
                    self.focus_top -= e.scroll.offset;
                    self.focus_bottom -= e.scroll.offset;
                }
            }
        }
        return bounds.height;
    }

    fn lookup(self: *const Frame, img: ui.Image) ?images.ImageEntry {
        for (self.assets) |asset| {
            if (!std.mem.eql(u8, asset.src, img.src)) continue;
            var entry = asset.entry;
            if (!entry.occupied or entry.w == 0 or entry.h == 0 or @as(u32, entry.x) + entry.w > images.IMG_ATLAS_W or @as(u32, entry.y) + entry.h > images.IMG_ATLAS_H) return null;
            if (img.sprite) |grid| {
                if (entry.w % grid.columns != 0 or entry.h % grid.rows != 0) return null;
                entry.w /= grid.columns;
                entry.h /= grid.rows;
                entry.x += entry.w * grid.column;
                entry.y += entry.h * grid.row;
                entry.source_aspect = dp(grid.cell_width) / dp(grid.cell_height);
                entry.sprite = true;
            }
            return entry;
        }
        return null;
    }

    fn media(self: *Frame, fig: ui.Figure, s: ui.Resolved, role: ui.Role, overrides: ui.Style, x: f32, y: f32, w: f32) anyerror!f32 {
        const bounds = try self.box();
        const pad = padding(s, w);
        const inner = w - 2 * pad;
        const img = fig.image;
        var h: f32 = 0;
        // Content reaches into a border wider than the padding. Fill beneath
        // it and stroke the border once above, so opaque media hides no edge.
        const overlay = dp(s.border_width) > pad and s.border & 255 != 0;
        const painted = self.paint and self.visible(y, bounds.height);
        var fill = s;
        if (overlay) fill.border_width = 0;
        if (painted) try self.decorate(.{ x, y, w, bounds.height }, fill, 0);
        if (self.lookup(img)) |entry| {
            const ratio = entry.aspect();
            const width = @min(inner, if (img.width) |width| dp(width) else dp(img.height orelse entry.h) * ratio);
            h = if (img.height) |height| dp(height) else width / ratio;
            const dx = switch (s.alignment) {
                .start => 0,
                .center => (inner - width) / 2,
                .end => inner - width,
            };
            if (self.paint and self.visible(y + pad, h)) try self.b.imageQuadBlended(x + pad + dx, y + pad, width, h, &entry, if (img.fit == .cover) .cover else .contain, if (img.blend == .multiply) .multiply else .normal, dp(s.radius), rgba(0xffffffff), rgba(0), 0, 0);
        } else {
            h = @max(dp(img.height orelse 0), try self.paragraph(img.alt, x + pad, y + pad, inner, self.textStyle(s, role, overrides), s.alignment));
        }
        if (painted and overlay) try self.b.rectId(x, y, w, bounds.height, rgba(0), rgba(s.border), dp(s.border_width), dp(s.radius), 0);
        // Like <figcaption>, the caption follows the decorated media box and
        // shares the ordinary caption's box, decoration and text path.
        bounds.height = @max(dp(s.min_height), 2 * pad + h);
        const caption: f32 = if (fig.caption.len != 0) try self.render(.{ .caption = fig.caption }, x, y + bounds.height, w) else 0;
        return bounds.height + caption;
    }

    fn render(self: *Frame, raw: ui.Node, x: f32, y: f32, w: f32) !f32 {
        const resolved = self.unwrap(raw) orelse return 0;
        const node = resolved.node;
        const arrangement = resolved.layout;
        const overrides = resolved.style;
        const role = ui.nodeRole(node);
        switch (node) {
            .image => |img| return self.media(.{ .image = img }, ui.resolve(self.app, role, overrides), role, overrides, x, y, w),
            .figure => |fig| return self.media(fig, ui.resolve(self.app, role, overrides), role, overrides, x, y, w),
            // A canvas plays nothing, so it names the clip instead.
            inline .audio, .video => |clip| {
                const s = ui.resolve(self.app, role, overrides);
                const bounds = try self.box();
                const pad = padding(s, w);
                const inner = w - 2 * pad;
                if (self.paint and self.visible(y, bounds.height)) try self.decorate(.{ x, y, w, bounds.height }, s, 0);
                const text_h = try self.paragraph(clip.label, x + pad, y + pad, inner, self.textStyle(s, role, overrides), s.alignment);
                bounds.text_height = text_h;
                bounds.height = @max(dp(s.min_height), 2 * pad + text_h);
                const caption: f32 = if (clip.caption.len != 0) try self.render(.{ .caption = clip.caption }, x, y + bounds.height, w) else 0;
                return bounds.height + caption;
            },
            .audio_deck => |deck| {
                const s = ui.resolve(self.app, role, overrides);
                const bounds = try self.box();
                const pad = padding(s, w);
                const inner = w - 2 * pad;
                if (self.paint and self.visible(y, bounds.height)) try self.decorate(.{ x, y, w, bounds.height }, s, 0);
                const text_h = try self.paragraph(deck.label, x + pad, y + pad, inner, self.textStyle(s, role, overrides), s.alignment);
                bounds.text_height = text_h;
                bounds.height = @max(dp(s.min_height), 2 * pad + text_h);
                return bounds.height;
            },
            .fragment => |fragment| return self.group(fragment.children, role, overrides, x, y, w),
            .column, .row, .card, .list, .list_row => |children| return self.groupWithSummary(children, role, overrides, x, y, w, null, arrangement),
            .disclosure => |d| {
                const head: Summary = .{ .label = d.summary, .id = d.id, .open = d.id == 0 or self.state.isOpen(d) };
                // Closed panes keep later anonymous scroll offsets stable.
                if (!head.open and self.previous != null and !self.paint) self.ordinal += scrollports(node);
                const shown: []const ui.Node = if (head.open) d.children else &.{};
                return self.groupWithSummary(shown, role, overrides, x, y, w, head, null);
            },
            .form => |form| return self.group(form.children, role, overrides, x, y, w),
            else => {},
        }
        const s = ui.resolve(self.app, role, overrides);
        const bounds = try self.box();
        const pad = padding(s, w);
        const inner = w - 2 * pad;
        const id: u32 = switch (node) {
            inline .textarea, .input, .select, .checkbox => |v| v.id,
            inline .submit, .palette_button => |v| v.id,
            .link => |v| v.id,
            else => 0,
        };
        const label = switch (node) {
            .divider => "",
            .badge, .heading, .title, .text, .caption, .alert, .status => |v| v,
            .code => |code| code.text,
            inline .textarea, .input, .select, .checkbox => |v| v.label,
            inline .submit, .palette_button => |v| v.label,
            .link => |v| v.label,
            else => unreachable,
        };
        // Selects cycle options on activation. Edits accept only option
        // values, so they claim a choice rather than free-text set_value.
        const caps: u16 = switch (node) {
            .textarea, .input => Item.DEFAULT_UI_INPUT_CAPS,
            .link => Item.DEFAULT_UI_LINK_CAPS,
            .checkbox => Item.DEFAULT_UI_TOGGLE_CAPS,
            .select => Item.DEFAULT_UI_BUTTON_CAPS | Item.CAP_SELECT,
            else => Item.DEFAULT_UI_BUTTON_CAPS,
        };
        const checked = node == .checkbox and self.state.fieldValue(node).len > 0;
        const value = switch (node) {
            .textarea => |f| if (self.state.fieldValue(node).len == 0) f.placeholder else self.state.fieldValue(node),
            .input => |f| if (f.kind == .password and self.state.fieldValue(node).len != 0) "********" else self.state.fieldValue(node),
            .checkbox => if (checked) "[x]" else "[ ]",
            .select => |f| blk: {
                for (f.options) |o| if (std.mem.eql(u8, o.value, self.state.fieldValue(node))) break :blk o.label;
                break :blk "";
            },
            else => label,
        };
        var top = y;
        if (node == .textarea or node == .input or node == .select or node == .checkbox) {
            const required = switch (node) {
                inline .textarea, .input, .select, .checkbox => |f| f.required,
                else => unreachable,
            };
            const mark = if (required) @min(w / 3, dp(s.font_size) * self.scale) else 0;
            const lh = try self.paragraph(label, x, y, w - mark, self.textStyle(s, role, overrides), s.alignment);
            if (mark > 0) _ = try self.paragraph("*", x + w - mark, y, mark, self.textStyle(s, role, overrides), s.alignment);
            top += lh + @max(4, dp(s.gap));
        }
        if (self.paint and self.visible(top, bounds.height)) {
            const r: Rect = .{ x, top, w, bounds.height };
            try self.decorate(r, s, id);
            var name: @FieldType(Item, "label") = undefined;
            const action_label = if (node == .select) selectLabel(&name, label, value) else label;
            if (id != 0 and try self.target(id, action_label, caps, checked, controls.enabled(node), r)) {
                self.b.registerCursor(x, top, w, bounds.height, if (node == .textarea or node == .input) .text else .pointer);
                if (id == self.state.focus) try self.b.focusRing(x, top, w, bounds.height, dp(s.radius), self.focus_color);
                if (node == .link and !node.link.external and node.link.query.len == 0 and ui.pageFor(self.app, node.link.path) == self.state.page)
                    try self.b.rectId(x, top + bounds.height - 2, w, 2, rgba(s.foreground), rgba(s.foreground), 0, 1, id);
            }
        }
        const center = node == .submit or node == .palette_button or node == .link;
        const content_y = if (self.paint and center) top + (bounds.height - bounds.text_height) / 2 else top + pad;
        const text_h = try self.paragraph(value, x + pad, content_y, inner, self.textStyle(s, role, overrides), s.alignment);
        bounds.text_height = text_h;
        bounds.height = @max(if (id != 0) @as(f32, 44) else 0, dp(s.min_height), 2 * pad + text_h);
        if (!self.paint and id != 0 and id == self.state.focus) {
            self.focus_measured = true;
            self.focus_top = top;
            self.focus_bottom = top + bounds.height;
            self.reveal = top + bounds.height + 8 - self.clip[1] - self.clip[3];
        }
        return top - y + bounds.height;
    }

    fn chevron(self: *Frame, x: f32, cy: f32, gutter: f32, color: theme.Color, open: bool) !void {
        const step = gutter / 8;
        // Transpose the right-facing steps to point down when expanded.
        for (0..5) |i| {
            const along = dp(@intCast(i)) * step;
            const inset = dp(@intCast(@min(i, 4 - i))) * step;
            const dx = if (open) along else inset + step / 2;
            const dy = if (open) inset + step / 2 else along;
            try self.b.rect(x + dx, cy - 2.5 * step + dy, if (open) step else 2 * step, if (open) 2 * step else step, color, rgba(0), 0, 0);
        }
    }

    // Publish a disclosure summary like any other control and return its height.
    fn toggle(self: *Frame, head: Summary, s: ui.Resolved, r: Rect) !f32 {
        if (self.paint and self.visible(r[1], r[3])) {
            try self.b.rectId(r[0], r[1], r[2], r[3], rgba(0), rgba(0), 0, dp(s.radius), head.id);
            if (try self.target(head.id, head.label, Item.DEFAULT_UI_TOGGLE_CAPS, head.open, true, r)) {
                self.b.registerCursor(r[0], r[1], r[2], r[3], .pointer);
                if (head.id == self.state.focus) try self.b.focusRing(r[0], r[1], r[2], r[3], dp(s.radius), self.focus_color);
            }
        }
        if (!self.paint and head.id == self.state.focus) {
            self.focus_measured = true;
            self.focus_top = r[1];
            self.focus_bottom = r[1] + r[3];
            self.reveal = r[1] + r[3] + 8 - self.clip[1] - self.clip[3];
        }
        return r[3];
    }

    fn visible(self: *Frame, y: f32, h: f32) bool {
        return y + h > self.clip[1] and y < self.clip[1] + self.clip[3];
    }

    fn textStyle(self: *Frame, r: ui.Resolved, role: ui.Role, overrides: ui.Style) atlas.TextStyle {
        const typography = ui.typography(self.app, role, overrides);
        const px_height = self.px(dp(r.font_size));
        const weight: atlas.FontWeight = if (r.weight >= 700) .bold else if (r.weight >= 600) .semibold else if (r.weight >= 500) .medium else .regular;
        return .{
            .px_height = px_height,
            .color = rgba(r.foreground),
            .weight = weight,
            .face = FontAsset.resolve(self.fonts, typography.family, r.weight),
            .tracking_px = (typography.letter_spacing orelse 0) * dp(px_height),
        };
    }

    // Measure and paint with one resolved style.
    fn paragraph(self: *Frame, s: Text, x: f32, y: f32, w: f32, style: atlas.TextStyle, alignment: ui.Align) !f32 {
        const line = style.lineHeightPx();
        var pos: usize = 0;
        var h: f32 = 0;
        while (pos < s.len) {
            const start = pos;
            var last_space = start;
            var width: f32 = 0;
            var prev: ?u21 = null;
            while (pos < s.len and s[pos] != '\n') {
                const step = atlas.decodeOneUtf8(s[pos..]);
                width += self.b.atlas.measureCodepointStep(prev, step.cp, style);
                if (width > w and pos > start) {
                    if (last_space > start) pos = last_space;
                    break;
                }
                pos += step.len;
                if (step.cp == ' ') last_space = pos;
                prev = step.cp;
            }
            if (self.paint and self.visible(y + h, line) and pos > start) {
                const remaining = @max(0, w - self.b.atlas.measureTextStyled(s[start..pos], style));
                const dx = switch (alignment) {
                    .start => 0,
                    .center => remaining / 2,
                    .end => remaining,
                };
                try self.b.emitTextStyled(s[start..pos], x + dx, y + h, style, .{ x, y + h, w, line });
            }
            if (pos < s.len and s[pos] == '\n') pos += 1;
            h += line;
        }
        if (s.len > 0 and s[s.len - 1] == '\n') h += line;
        return h;
    }

    // Match the widget projection's "field: option". Share space when both
    // are long so a long field name cannot hide the current selection.
    fn selectLabel(buf: *@FieldType(Item, "label"), field: Text, option: Text) Text {
        const separator = ": ";
        const room = buf.len - separator.len;
        const n = a11y.utf8SafePrefixLen(field, room - @min(room / 2, option.len));
        const m = a11y.utf8SafePrefixLen(option, room - n);
        @memcpy(buf[0..n], field[0..n]);
        @memcpy(buf[n..][0..separator.len], separator);
        const start = n + separator.len;
        @memcpy(buf[start..][0..m], option[0..m]);
        return buf[0 .. start + m];
    }

    fn target(self: *Frame, id: u32, label: Text, caps: u16, checked: bool, enabled: bool, r: Rect) !bool {
        const hit = kit.intersectRects(self.clip, r);
        if (hit[2] <= 0 or hit[3] <= 0) return false;
        if (self.count == self.items.len) return error.TooManyActions;
        if (id == self.state.focus) self.next.focus_visible = hit[3] >= r[3] - 0.01;
        self.items[self.count] = Item.initWithCaps(id, label, caps, enabled, hit);
        self.items[self.count].checked = checked;
        self.count += 1;
        return enabled;
    }
};

test "native components responsive Postmark, focus and keyboard scroll" {
    const message = "A longer message that wraps at phone width and stays within the bounds of the card. ";
    const content: []const ui.Node = &.{ .{ .caption = "Today" }, .{ .title = "Welcome" }, .{ .text = message ++ message ++ message } };
    var app: ui.App = .{ .name = "Postmark", .panel_width = 400, .panel_collapse_below = 768, .navigation = &.{
        .{ .id = 1, .label = "Inbox", .path = "/index.html" },
        .{ .id = 2, .label = "Sent", .path = "/sent.html" },
        .{ .id = 3, .label = "Account", .path = "/account.html" },
    }, .pages = &.{
        .{ .path = "/", .title = "Inbox", .children = &.{ .{ .heading = "Inbox" }, .{ .card = content }, .{ .card = content } } },
        .{ .path = "/sent.html", .title = "Sent", .children = &.{.{ .heading = "Sent" }} },
        .{ .path = "/account.html", .title = "Account", .children = &.{.{ .heading = "Account" }} },
    }, .panel = &.{ .{ .title = "Compose" }, .{ .text = "New message" }, .{ .form = .{ .action = "/send", .children = &.{
        .{ .textarea = .{ .id = 4, .name = "message", .label = "Message", .required = true } },
        .{ .row = &.{ .{ .submit = .{ .id = 5, .label = "Draft", .name = "intent", .value = "draft", .validate = false } }, .{ .submit = .{ .id = 6, .label = "Send", .name = "intent", .value = "send" } } } },
    } } } } };
    const alloc = std.testing.allocator;
    const ga = try alloc.create(atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.initInPlace();
    const buf = try alloc.alloc(@import("instance.zig").Instance, 4096);
    defer alloc.free(buf);
    var actions = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var b = kit.DrawBuilder.init(buf, &theme.DARK, ga);
    try draw(app, &state, try viewport.ViewportMetrics.desktop(1280, 800, 1), &b, &actions);
    try std.testing.expectEqual(6, actions.count);
    try std.testing.expect(actions.findById(4).?.rect[0] > 750);
    try std.testing.expectEqual(rgba(ui.resolve(app, .app, .{}).background), b.slice()[0].fill_rgba);
    try std.testing.expect(actions.findById(4).?.capabilities_mask == Item.DEFAULT_UI_INPUT_CAPS);
    app.tokens = .{ .paper = 0x161331ff, .ink = 0xefdcffff, .accent = 0xdf48baff };
    var vp: viewport.ViewportMetrics = .{ .width_dp = 390, .height_dp = 844, .safe_area = .{ .top = 44, .bottom = 34, .left = 8, .right = 8 } };
    b = kit.DrawBuilder.init(buf, &theme.LIGHT, ga);
    const first = try drawScrolled(app, &state, vp, &b, &actions, 0);
    try std.testing.expect(first.max_offset > 0 and actions.findById(1) != null);
    try std.testing.expectEqual(rgba(ui.resolve(app, .app, .{}).background), b.slice()[0].fill_rgba);
    try state.edit(app, 4, "First line\nRésumé");
    state.focus = 4;
    vp.height_dp = 540;
    vp.keyboard_inset = 280;
    b = kit.DrawBuilder.init(buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    try std.testing.expectEqual(4, actions.focused_action_id);
    // Exceed the textarea minimum so every extra line changes its hit bounds.
    const lines = "1\n2\n3\n4\n5\n6";
    const style = ui.resolve(app, .textarea, .{});
    const line = (atlas.TextStyle{ .px_height = style.font_size }).lineHeightPx();
    inline for (.{ lines, lines ++ "\n", lines ++ "\n\n" }, 6..) |value, count| {
        try state.edit(app, 4, value);
        b = kit.DrawBuilder.init(buf, &theme.LIGHT, ga);
        try draw(app, &state, vp, &b, &actions);
        const field = actions.findById(4).?;
        try std.testing.expect(field.focused);
        const height = 2 * dp(style.padding) + line * @as(f32, @floatFromInt(count));
        try std.testing.expectApproxEqAbs(height, field.rect[3], 0.001);
        try std.testing.expectEqual(4, b.hitTest(field.rect[0] + 20, field.rect[1] + height - 4).?);
    }
    try state.edit(app, 4, "First line\nRésumé");
    b = kit.DrawBuilder.init(buf, &theme.LIGHT, ga);
    const end = try drawScrolled(app, &state, vp, &b, &actions, 1e6);
    try std.testing.expectEqual(end.max_offset, end.offset);
    try std.testing.expect(actions.findById(1) == null);
    try std.testing.expect(actions.findById(5).?.rect[0] < actions.findById(6).?.rect[0]);
    for (actions.slice()) |item| {
        const r = item.rect;
        try std.testing.expect(r[0] >= 8 and r[1] >= 44 and r[0] + r[2] <= 382 and r[1] + r[3] <= 260);
        try std.testing.expectEqual(item.action_id, b.hitTest(r[0] + r[2] / 2, r[1] + r[3] / 2).?);
    }
    b = kit.DrawBuilder.init(buf[0..1], &theme.LIGHT, ga);
    try std.testing.expectError(error.BufferFull, draw(app, &state, vp, &b, &actions));
    try std.testing.expectEqual(0, b.clip_depth);
}

test "native components merge role, link and wrapper styles without changing identity" {
    const link: ui.Node = .{ .link = .{ .id = 17, .label = "Go", .path = "/", .style = .{ .background = 0xaaaaaaff, .radius = 13 } } };
    var nodes = [_]ui.Node{ui.styledRuntime(.{ .background = 0x112233ff, .alignment = .end }, &link)};
    const app: ui.App = .{
        .name = "Example",
        .navigation = &.{},
        .styles = &.{.{ .role = .link, .style = .{ .min_height = 68, .radius = 6, .border_width = 2, .border = 0xff00ffff } }},
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{.{ .card = &nodes }} }},
    };
    const alloc = std.testing.allocator;
    const ga = try alloc.create(atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.initInPlace();
    var buf: [256]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    const state: ui.State = .{ .focus = 17 };
    const vp = try viewport.ViewportMetrics.desktop(390, 844, 1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    const item = actions.findById(17).?.*;
    try std.testing.expect(item.focused and item.capabilities_mask == Item.DEFAULT_UI_LINK_CAPS);
    try std.testing.expectEqual(68, item.rect[3]);
    for (b.slice()) |inst| {
        if (inst.node_id != 17) continue;
        try std.testing.expectEqual(rgba(0x112233ff), inst.fill_rgba);
        try std.testing.expectEqual(13, inst.radii[0]);
        try std.testing.expectEqual(2, inst.border_width);
        break;
    } else return error.MissingLink;
    const previous = try alloc.dupe(@import("instance.zig").Instance, b.slice());
    defer alloc.free(previous);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    try std.testing.expectEqual(item.node_incarnation, actions.findById(17).?.node_incarnation);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(previous), std.mem.sliceAsBytes(b.slice()));

    // A new frame can change decoration without reassigning the action.
    nodes[0] = ui.styledRuntime(.{ .background = 0xcc5522ff, .radius = 0, .border_width = 3, .border = 0x112233ff, .padding = 6, .alignment = .center }, &link);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    try std.testing.expectEqual(item.node_incarnation, actions.findById(17).?.node_incarnation);
    for (b.slice()) |inst| {
        if (inst.node_id != 17) continue;
        try std.testing.expectEqual(rgba(0xcc5522ff), inst.fill_rgba);
        try std.testing.expectEqual(0, inst.radii[0]);
        try std.testing.expectEqual(3, inst.border_width);
        break;
    } else return error.MissingLink;
}

test "expanded disclosure summary uses its resolved foreground" {
    const t = std.testing;
    const app: ui.App = .{
        .name = "Example",
        .show_name = false,
        .styles = &.{.{ .role = .disclosure, .style = .{ .padding = 6, .foreground = 0x998877ff } }},
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            ui.styled(.{ .foreground = 0x123456ff }, .{ .disclosure = .{ .summary = "Summary", .children = &.{} } }),
        } }},
    };
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [256]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &.{}, try viewport.ViewportMetrics.desktop(390, 844, 1), &b, &actions);
    for (b.slice()) |inst| if (std.mem.eql(f32, &inst.fill_rgba, &rgba(0x123456ff))) return;
    return error.MissingSummaryColor;
}

test "native arbitrary tracks redistribute clamped space and collapse at the app breakpoint" {
    const app: ui.App = .{
        .name = "Tracks",
        .show_name = false,
        .styles = &.{.{ .role = .app, .style = .{ .padding = 0 } }},
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            ui.arrange(.{ .collapse_below = 640, .tracks = &.{ .{ .fixed = 140 }, .{ .weight = 1, .max = 200 }, .{ .weight = 2 }, .{ .weight = 1 } } }, .{ .row = &.{
                .{ .link = .{ .id = 1, .path = "/", .label = "A" } }, .{ .link = .{ .id = 2, .path = "/", .label = "B" } },
                .{ .link = .{ .id = 3, .path = "/", .label = "C" } }, .{ .link = .{ .id = 4, .path = "/", .label = "D" } },
            } }),
        } }},
    };
    const alloc = std.testing.allocator;
    const ga = try alloc.create(atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.initInPlace();
    var buf: [256]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    const state: ui.State = .{};
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, try viewport.ViewportMetrics.desktop(1570, 800, 1), &b, &actions);
    for ([_]f32{ 140, 200, 800, 400 }, 1..) |width, id| try std.testing.expectApproxEqAbs(width, actions.findById(@intCast(id)).?.rect[2], 0.01);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, try viewport.ViewportMetrics.desktop(639, 800, 1), &b, &actions);
    try std.testing.expectEqual(639, actions.findById(1).?.rect[2]);
    try std.testing.expect(actions.findById(4).?.rect[1] > actions.findById(1).?.rect[1]);
}

test "intrinsic badge and nested list contribute width before a weighted track in either order" {
    const alloc = std.testing.allocator;
    const ga = try alloc.create(atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.initInPlace();
    var buf: [512]@import("instance.zig").Instance = undefined;
    const list = ui.Node{ .list = &.{.{ .list_row = &.{
        .{ .badge = "Ready" },
        .{ .link = .{ .id = 1, .path = "/", .label = "One" } },
    } }} };
    const link = ui.Node{ .link = .{ .id = 2, .path = "/", .label = "Two" } };
    const one = comptime ui.arrange(.{ .tracks = &.{.{ .weight = 1 }} }, .{ .row = &.{link} });
    for ([_]bool{ false, true }) |reverse| {
        const pair = if (reverse) ui.arrange(.{ .tracks = &.{ .{ .weight = 1 }, .{} }, .collapse_below = 400 }, .{ .row = &.{ one, list } }) else ui.arrange(.{ .tracks = &.{ .{}, .{ .weight = 1 } }, .collapse_below = 400 }, .{ .row = &.{ list, one } });
        const app: ui.App = .{ .name = "Intrinsic", .show_name = false, .styles = &.{.{ .role = .app, .style = .{ .padding = 16 } }}, .pages = &.{.{ .path = "/", .title = "Tracks", .children = &.{pair} }} };
        for ([_]u32{ 320, 720, 1920 }) |width| {
            var actions = a11y.ActionSurface.init(1);
            var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
            try draw(app, &.{}, try viewport.ViewportMetrics.desktop(@floatFromInt(width), 700, 1), &b, &actions);
            const first = (actions.findById(1) orelse return error.MissingListLink).rect;
            const second = (actions.findById(2) orelse return error.MissingWeightedLink).rect;
            try std.testing.expect(first[2] > 0 and second[2] > 0);
            if (width < 400) {
                try std.testing.expect((first[1] > second[1]) == reverse);
                try std.testing.expectEqual(@as(f32, @floatFromInt(width - 32)), second[2]);
            } else {
                try std.testing.expectEqual(first[1], second[1]);
                try std.testing.expect((first[0] > second[0]) == reverse);
                const start = if (reverse) second[0] + second[2] + 10 else 16;
                try std.testing.expect(first[0] > start + 16);
                try std.testing.expectApproxEqAbs(@as(f32, @floatFromInt(width - 16)), @max(first[0] + first[2], second[0] + second[2]), 0.1);
            }
        }
    }
}

test "vertical tracks reserve natural content before sharing bounded remaining height" {
    const alloc = std.testing.allocator;
    const ga = try alloc.create(atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.initInPlace();
    var buf: [512]@import("instance.zig").Instance = undefined;
    const app: ui.App = .{ .name = "Vertical", .show_name = false, .styles = &.{.{ .role = .app, .style = .{ .padding = 16 } }}, .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        ui.arrange(.{ .height = .{ .fixed = 500 }, .tracks = &.{ .{}, .{ .weight = 1, .max = 80 }, .{ .weight = 2 }, .{ .fixed = 50 } } }, .{ .column = &.{
            .{ .link = .{ .id = 1, .path = "/", .label = "First" } },
            .{ .link = .{ .id = 2, .path = "/", .label = "Second" } },
            .{ .link = .{ .id = 3, .path = "/", .label = "Third" } },
            .{ .link = .{ .id = 4, .path = "/", .label = "Last" } },
        } }),
    } }} };
    var actions = a11y.ActionSurface.init(1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    const result = try drawScrolled(app, &.{}, try viewport.ViewportMetrics.desktop(720, 532, 1), &b, &actions, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0), result.max_offset, 0.01);
    try std.testing.expectEqual(16 + 44 + 10 + 80 + 10, actions.findById(3).?.rect[1]);
    try std.testing.expectApproxEqAbs(@as(f32, 466), actions.findById(4).?.rect[1], 0.01);
}

test "content tracks measure nested fixed widths and collapse the inner row independently" {
    const alloc = std.testing.allocator;
    const ga = try alloc.create(atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.initInPlace();
    var buf: [256]@import("instance.zig").Instance = undefined;
    const app: ui.App = .{ .name = "Nested", .show_name = false, .styles = &.{.{ .role = .app, .style = .{ .padding = 16 } }}, .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
        ui.arrange(.{ .tracks = &.{ .{}, .{ .weight = 1 }, .{ .weight = 1, .min = 180 } } }, .{ .row = &.{
            ui.arrange(.{ .collapse_below = 650, .tracks = &.{ .{ .fixed = 100 }, .{ .fixed = 140 } } }, .{ .row = &.{
                .{ .link = .{ .id = 1, .path = "/", .label = "A" } }, .{ .link = .{ .id = 2, .path = "/", .label = "B" } },
            } }),
            .{ .link = .{ .id = 3, .path = "/", .label = "C" } },
            .{ .link = .{ .id = 4, .path = "/", .label = "D" } },
        } }),
    } }} };
    var actions = a11y.ActionSurface.init(1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &.{}, try viewport.ViewportMetrics.desktop(652, 800, 1), &b, &actions);
    for ([_]f32{ 100, 140, 170, 180 }, 1..) |w, id| try std.testing.expectApproxEqAbs(w, actions.findById(@intCast(id)).?.rect[2], 0.01);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &.{}, try viewport.ViewportMetrics.desktop(640, 800, 1), &b, &actions);
    try std.testing.expect(actions.findById(2).?.rect[1] > actions.findById(1).?.rect[1]);
    try std.testing.expectEqual(actions.findById(1).?.rect[1], actions.findById(4).?.rect[1]);
}

test "a long wrapper chain draws like its single merged wrapper" {
    const alloc = std.testing.allocator;
    const ga = try alloc.create(atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.initInPlace();
    var chain: [101]ui.Node = undefined;
    chain[0] = .{ .link = .{ .id = 1, .path = "/", .label = "Open" } };
    for (1..chain.len) |i| chain[i] = ui.styledRuntime(.{ .padding = @intCast(i % 20 + 1) }, &chain[i - 1]);
    const merged = ui.styledRuntime(.{ .padding = 1 }, &chain[0]);
    var bufs: [2][64]@import("instance.zig").Instance = undefined;
    var drawn: [2][]const u8 = undefined;
    var rects: [2]Rect = undefined;
    for ([_]ui.Node{ chain[100], merged }, &bufs, &drawn, &rects) |node, *buf, *bytes, *rect| {
        const app: ui.App = .{ .name = "Tree", .pages = &.{.{ .title = "Home", .path = "/", .children = &.{node} }} };
        var actions = a11y.ActionSurface.init(1);
        var b = kit.DrawBuilder.init(buf, &theme.LIGHT, ga);
        try draw(app, &.{}, try viewport.ViewportMetrics.desktop(600, 400, 1), &b, &actions);
        bytes.* = std.mem.sliceAsBytes(b.slice());
        rect.* = actions.findById(1).?.rect;
    }
    try std.testing.expectEqual(rects[1], rects[0]);
    try std.testing.expectEqualSlices(u8, drawn[1], drawn[0]);
}

test "active links measure and draw like explicit weights in navigation and content" {
    const alloc = std.testing.allocator;
    const ga = try alloc.create(atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.initInPlace();
    var buf: [512]@import("instance.zig").Instance = undefined;
    const vp = try viewport.ViewportMetrics.desktop(900, 600, 1);
    const rules = [_]ui.Rule{.{ .role = .link, .style = .{ .weight = 400 } }};
    for ([_]u16{ 700, 400 }) |weight| {
        var nav = [_]ui.Link{.{ .id = 1, .path = "/", .label = "Inventory", .active = true }};
        var children = [_]ui.Node{.{ .link = .{ .id = 2, .path = "/", .label = "Warehouse", .active = true } }};
        const pages = [_]ui.Page{.{ .title = "Home", .path = "/", .children = &children }};
        var app: ui.App = .{ .name = "Store", .pages = &pages, .navigation = &nav, .styles = if (weight == 400) &rules else &.{} };
        var actions = a11y.ActionSurface.init(1);
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        try draw(app, &.{}, vp, &b, &actions);
        const nav_rect = actions.findById(1).?.rect;
        const content_rect = actions.findById(2).?.rect;
        const actual = try alloc.dupe(@import("instance.zig").Instance, b.slice());
        defer alloc.free(actual);

        app.styles = &.{};
        nav[0].active = false;
        nav[0].style.weight = weight;
        children[0].link.active = false;
        children[0].link.style.weight = weight;
        b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        try draw(app, &.{}, vp, &b, &actions);
        try std.testing.expectEqual(nav_rect, actions.findById(1).?.rect);
        try std.testing.expectEqual(content_rect, actions.findById(2).?.rect);
        try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(actual), std.mem.sliceAsBytes(b.slice()));
    }
}

fn links(comptime base: u32) ui.Node {
    const Static = struct {
        const items = blk: {
            var nodes: [6]ui.Node = undefined;
            for (&nodes, 0..) |*node, i| node.* = .{ .link = .{ .id = base + @as(u32, @intCast(i)), .path = "/", .label = "Open" } };
            break :blk nodes;
        };
    };
    return .{ .column = &Static.items };
}

test "component scroll regions clip independent actions and route wheel, focus and drag" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const left = comptime ui.arrange(.{ .scroll = true, .scroll_id = 90 }, links(1));
    const right = comptime ui.arrange(.{ .scroll = true, .scroll_id = 91 }, links(11));
    const layout: ui.Layout = .{ .height = .viewport, .collapse_below = 500, .tracks = &.{ .{ .weight = 1 }, .{ .weight = 1 } } };
    const app: ui.App = .{ .name = "Lanes", .show_name = false, .styles = &.{.{ .role = .app, .style = .{ .padding = 0 } }}, .pages = &.{.{ .title = "Main", .path = "/", .children = &.{
        ui.arrange(layout, .{ .row = &.{ left, right } }),
    } }} };
    const vp = try viewport.ViewportMetrics.desktop(610, 126, 1);
    var buf: [512]@import("instance.zig").Instance = undefined;
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    var actions = a11y.ActionSurface.init(1);
    var scrolls: ScrollState = .{};
    var state: ui.State = .{};
    var input: ui.input.Input = .{ .app = app, .state = &state, .surface = &actions, .scroll_state = &scrolls };
    const root = try drawWithScroll(app, &state, vp, &b, &actions, &scrolls);
    try t.expectEqual(0, root.max_offset);
    try t.expectEqual(18, actions.findById(3).?.rect[3]);
    try t.expect(actions.findById(4) == null and actions.findById(14) == null);
    try t.expect(!scrolls.scrollAt(-1, 0, 10));
    try t.expect(!scrolls.scrollBy(90, std.math.nan(f32)));
    _ = try input.desktop(.{ .pointer_move = .{ .x = 24, .y = 24 } });
    _ = try input.desktop(.{ .scroll_wheel = .{ .dy = 54, .dx = 0, .vx = 0, .vy = 0, .node_id = 0 } });
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithScroll(app, &state, vp, &b, &actions, &scrolls);
    try t.expectEqual(54, scrolls.get(90).?.offset);
    try t.expectEqual(0, scrolls.get(91).?.offset);
    try t.expect(actions.findById(1) == null and actions.findById(11) != null);
    try t.expectEqual(2, b.hitTest(24, 24).?);
    state.focus = 16;
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithScroll(app, &state, vp, &b, &actions, &scrolls);
    try t.expectEqual(16, actions.focused_action_id);
    try t.expectEqual(54, scrolls.get(90).?.offset);
    try t.expectEqual(scrolls.get(91).?.max_offset, scrolls.get(91).?.offset);
    var device: @import("mobile.zig").MobileState = .{};
    const Phase = @import("mobile.zig").TouchPhase;
    for ([_]Phase{ .began, .moved, .ended }, [_]f32{ 20, 60, 80 }) |phase, y| {
        const effect = try input.touch(&device, .{ .surface_id = 1, .touch_id = 5, .phase = @backingInt(phase), .logical_x = 420, .logical_y = y });
        try t.expect(effect == .none);
    }
    try t.expectEqual(scrolls.get(91).?.max_offset - 60, scrolls.get(91).?.offset);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithScroll(app, &state, vp, &b, &actions, &scrolls);
    try t.expect(actions.findById(16) == null);
    state.focus = 11;
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithScroll(app, &state, vp, &b, &actions, &scrolls);
    try t.expectEqual(0, scrolls.get(91).?.offset);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    const swapped: ui.App = .{
        .name = app.name,
        .show_name = app.show_name,
        .styles = app.styles,
        .pages = &.{.{ .title = "Main", .path = "/", .children = &.{
            ui.arrange(layout, .{ .row = &.{ right, left } }),
        } }},
    };
    _ = try drawWithScroll(swapped, &state, vp, &b, &actions, &scrolls);
    try t.expectEqual(11, b.hitTest(24, 24).?);
    try t.expectEqual(2, b.hitTest(420, 24).?);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    const narrow = try drawWithScroll(app, &state, try viewport.ViewportMetrics.desktop(390, 126, 1), &b, &actions, &scrolls);
    try t.expect(narrow.max_offset > 0);
    try t.expectEqual(0, scrolls.get(90).?.max_offset);
    try t.expectEqual(0, scrolls.get(90).?.offset);
    try t.expectEqual(11, actions.focused_action_id);
}

test "weighted vertical tracks constrain scrolling children and preserve footer" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const app: ui.App = .{ .name = "Column", .show_name = false, .styles = &.{.{ .role = .app, .style = .{ .padding = 0 } }}, .pages = &.{.{ .title = "Main", .path = "/", .children = &.{
        ui.arrange(.{ .height = .viewport, .tracks = &.{ .{ .weight = 1 }, .{ .fixed = 44 } } }, .{ .column = &.{
            ui.arrange(.{ .scroll = true, .scroll_id = 91 }, links(1)),
            .{ .link = .{ .id = 7, .path = "/", .label = "Footer" } },
        } }),
    } }} };
    var buf: [512]@import("instance.zig").Instance = undefined;
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    var actions = a11y.ActionSurface.init(1);
    var scrolls: ScrollState = .{};
    const root = try drawWithScroll(app, &.{ .focus = 6 }, try viewport.ViewportMetrics.desktop(610, 180, 1), &b, &actions, &scrolls);
    try t.expectApproxEqAbs(@as(f32, 0), root.max_offset, 0.001);
    try t.expectEqual(6, actions.focused_action_id);
    try t.expectApproxEqAbs(@as(f32, 136), actions.findById(7).?.rect[1], 0.001);
    try t.expect(actions.findById(1) == null);
    try t.expectEqual(7, b.hitTest(24, 155).?);
}

test "nested scrollports reveal from inside out, chain at edges and publish atomically" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const app: ui.App = .{
        .name = "Nested",
        .show_name = false,
        .styles = &.{.{ .role = .app, .style = .{ .padding = 0 } }},
        .pages = &.{.{ .title = "Main", .path = "/", .children = &.{
            ui.arrange(.{ .scroll = true, .scroll_id = 88, .height = .{ .fixed = 180 } }, .{ .column = &.{
                links(11),
                ui.arrange(.{ .scroll = true, .scroll_id = 89, .height = .{ .fixed = 100 } }, links(1)),
                links(21),
            } }),
        } }},
    };
    var buf: [512]@import("instance.zig").Instance = undefined;
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    var actions = a11y.ActionSurface.init(1);
    var scrolls: ScrollState = .{};
    const state: ui.State = .{ .focus = 6 };
    const vp = try viewport.ViewportMetrics.desktop(500, 360, 1);
    _ = try drawWithScroll(app, &state, vp, &b, &actions, &scrolls);
    try t.expectEqual(6, actions.focused_action_id);
    const hit = actions.findById(6).?.rect;
    try t.expect(hit[1] >= 0 and hit[1] + hit[3] <= 180);
    const outer = scrolls.get(88).?.offset;
    const inner = scrolls.get(89).?.offset;
    try t.expect(outer > 0 and inner > 0);
    try t.expect(scrolls.scrollAt(5, hit[1] + 1, -10));
    try t.expectEqual(outer, scrolls.get(88).?.offset);
    try t.expectEqual(inner - 10, scrolls.get(89).?.offset);
    try t.expect(scrolls.scrollBy(89, 1e6));
    try t.expect(scrolls.scrollAt(5, hit[1] + 1, 10));
    try t.expectEqual(outer + 10, scrolls.get(88).?.offset);
    b = kit.DrawBuilder.init(buf[0..1], &theme.LIGHT, ga);
    try t.expectError(error.BufferFull, drawWithScroll(app, &.{ .focus = 11 }, vp, &b, &actions, &scrolls));
    try t.expectEqual(outer + 10, scrolls.get(88).?.offset);
    try t.expectEqual(6, actions.focused_action_id);
    try t.expectEqual(0, b.clip_depth);
}

test "unbounded weighted columns keep scrolling children at their natural height" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const app: ui.App = .{ .name = "Natural", .show_name = false, .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        ui.arrange(.{ .tracks = &.{.{ .weight = 1 }} }, .{ .column = &.{
            ui.arrange(.{ .scroll = true, .scroll_id = 90 }, links(1)),
        } }),
    } }} };
    var actions = a11y.ActionSurface.init(1);
    var buf: [512]@import("instance.zig").Instance = undefined;
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    var scrolls: ScrollState = .{};
    const root = try drawWithScroll(app, &.{}, try viewport.ViewportMetrics.desktop(620, 180, 1), &b, &actions, &scrolls);
    try t.expectEqual(0, scrolls.get(90).?.max_offset);
    try t.expect(root.max_offset > 100);
    try t.expectEqual(44, actions.findById(2).?.rect[3]);
}

test "focus reveal accounts for a minimum-only track before the target" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const app: ui.App = .{ .name = "Minimum", .show_name = false, .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
        ui.arrange(.{ .tracks = &.{ .{ .min = 300 }, .{} } }, .{ .column = &.{
            .{ .text = "Intro" },
            .{ .link = .{ .id = 1, .path = "/", .label = "Target" } },
        } }),
    } }} };
    var actions = a11y.ActionSurface.init(1);
    var buf: [512]@import("instance.zig").Instance = undefined;
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    var scrolls: ScrollState = .{};
    const root = try drawWithScroll(app, &.{ .focus = 1 }, try viewport.ViewportMetrics.desktop(620, 180, 1), &b, &actions, &scrolls);
    try t.expect(root.offset > 140);
    try t.expectEqual(44, actions.findById(1).?.rect[3]);
}

test "native images emit atlas imageQuads for plain and 4x3 sprite cells and fall back when absent" {
    const t = std.testing;
    const inst_mod = @import("instance.zig");
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const img_atlas = try t.allocator.create(images.ImageAtlas);
    defer t.allocator.destroy(img_atlas);
    img_atlas.* = .{};
    const plain_px: [32 * 16 * 4]u8 = @splat(0xff);
    const sheet_px: [48 * 24 * 4]u8 = @splat(0xaa);
    const plain = (try img_atlas.uploadRgba(32, 16, &plain_px)).*;
    const sheet = (try img_atlas.uploadRgba(48, 24, &sheet_px)).*;
    const assets = [_]ImageAsset{
        .{ .src = "/assets/plain.png", .entry = plain },
        .{ .src = "/assets/sheet.png", .entry = sheet },
        .{ .src = "/assets/empty.png", .entry = .{ .occupied = false, .x = 0, .y = 0, .w = 16, .h = 16 } },
    };
    const last_cell: ui.Sprite = .{ .columns = 4, .rows = 3, .column = 3, .row = 2, .cell_width = 12, .cell_height = 8 };
    const app: ui.App = .{
        .name = "Media",
        .show_name = false,
        .styles = &.{.{ .role = .app, .style = .{ .padding = 0 } }},
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            ui.styled(.{ .radius = 6 }, .{ .image = .{ .src = "/assets/plain.png", .alt = "Plain", .width = 128 } }),
            .{ .figure = .{ .image = .{ .src = "/assets/sheet.png", .alt = "Cover", .width = 96, .height = 32, .fit = .cover, .sprite = last_cell }, .caption = "Last cell" } },
            .{ .image = .{ .src = "/assets/sheet.png", .alt = "", .width = 96, .height = 32, .fit = .contain, .sprite = last_cell } },
        } }},
    };
    const vp = try viewport.ViewportMetrics.desktop(400, 400, 1);
    var buf: [256]inst_mod.Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithImages(app, &.{}, vp, &b, &actions, null, &assets);

    var quads: [4]inst_mod.Instance = undefined;
    var quad_count: usize = 0;
    var has_caption_glyph = false;
    const caption_color = rgba(ui.resolve(app, .caption, .{}).foreground);
    for (b.slice()) |inst| {
        if (inst.kind == @backingInt(inst_mod.Kind.image)) {
            quads[quad_count] = inst;
            quad_count += 1;
        } else if (inst.kind == @backingInt(inst_mod.Kind.glyph) and std.mem.eql(f32, &inst.fill_rgba, &caption_color)) {
            has_caption_glyph = true;
        }
    }
    try t.expectEqual(@as(usize, 3), quad_count);
    try t.expect(has_caption_glyph);

    const px: f32 = @floatFromInt(plain.x);
    const py: f32 = @floatFromInt(plain.y);
    const sx: f32 = @floatFromInt(sheet.x);
    const sy: f32 = @floatFromInt(sheet.y);
    // Plain 32x16 image scaled to width 128 keeps 2:1 aspect (128x64) and corner radius.
    try t.expectEqual([4]f32{ 0, 0, 128, 64 }, quads[0].rect);
    try t.expectEqual([4]f32{ px, py, px + 32, py + 16 }, quads[0].radii);
    try t.expectEqual(@as(f32, 6), quads[0].shadow_offset_x);
    // 4x3 last cell (12x8) in 96x32 viewport: cover crops vertically, contain pillarboxes horizontally.
    try t.expectEqual([4]f32{ 0, 74, 96, 32 }, quads[1].rect);
    try t.expectEqual([4]f32{ sx + 36, sy + 18, sx + 48, sy + 22 }, quads[1].radii);
    try t.expectEqual(@as(f32, 24), quads[2].rect[0]);
    try t.expectEqual(@as(f32, 48), quads[2].rect[2]);
    try t.expectEqual(@as(f32, 32), quads[2].rect[3]);
    try t.expectEqual([4]f32{ sx + 36, sy + 16, sx + 48, sy + 24 }, quads[2].radii);

    // Absent assets, uneven sprite grids and unoccupied slots fall back without emitting image quads.
    const fallback: ui.App = .{
        .name = "Fallback",
        .show_name = false,
        .styles = &.{.{ .role = .app, .style = .{ .padding = 0 } }},
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            .{ .figure = .{ .image = .{ .src = "/assets/missing.png", .alt = "Fallback alt", .height = 40 }, .caption = "Fallback cap" } },
            .{ .image = .{ .src = "/assets/plain.png", .alt = "Uneven", .sprite = .{ .columns = 3, .rows = 2, .column = 2, .row = 1 } } },
            .{ .image = .{ .src = "/assets/empty.png", .alt = "" } },
        } }},
    };
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithImages(fallback, &.{}, vp, &b, &actions, null, &assets);
    var alt_glyphs: usize = 0;
    var cap_glyphs: usize = 0;
    const text_color = rgba(ui.resolve(fallback, .text, .{}).foreground);
    const fb_cap_color = rgba(ui.resolve(fallback, .caption, .{}).foreground);
    for (b.slice()) |inst| {
        try t.expect(inst.kind != @backingInt(inst_mod.Kind.image));
        if (inst.kind == @backingInt(inst_mod.Kind.glyph)) {
            if (std.mem.eql(f32, &inst.fill_rgba, &text_color)) alt_glyphs += 1;
            if (std.mem.eql(f32, &inst.fill_rgba, &fb_cap_color)) cap_glyphs += 1;
        }
    }
    try t.expect(alt_glyphs > 0 and cap_glyphs > 0);
}

test "intrinsic row figures reserve caption width without atlas or when image width is narrower" {
    const t = std.testing;
    const inst_mod = @import("instance.zig");
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const app: ui.App = .{
        .name = "Figures",
        .show_name = false,
        .styles = &.{
            .{ .role = .app, .style = .{ .padding = 0 } },
            .{ .role = .caption, .style = .{ .foreground = 0x224466ff } },
        },
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            .{ .row = &.{
                .{ .figure = .{ .image = .{ .src = "/assets/missing.png", .alt = "" }, .caption = "Figure 1" } },
                .{ .link = .{ .id = 1, .path = "/", .label = "Next" } },
            } },
            .{ .row = &.{
                .{ .figure = .{ .image = .{ .src = "/assets/missing.png", .alt = "", .width = 8 }, .caption = "Figure 1" } },
                .{ .link = .{ .id = 2, .path = "/", .label = "After" } },
            } },
        } }},
    };
    const vp = try viewport.ViewportMetrics.desktop(400, 300, 1);
    var buf: [256]inst_mod.Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithImages(app, &.{}, vp, &b, &actions, null, &.{});

    const caption = ui.resolve(app, .caption, .{});
    const expected = ga.measureWidthWeighted("Figure 1", caption.font_size, .semibold);
    const first = actions.findById(1).?.rect;
    const second = actions.findById(2).?.rect;
    try t.expect(first[0] >= expected and first[0] == second[0] and second[1] > first[1]);
    var visible = [_]usize{ 0, 0 };
    for (b.slice()) |inst| {
        if (inst.kind != @backingInt(inst_mod.Kind.glyph) or !std.mem.eql(f32, &inst.fill_rgba, &rgba(caption.foreground))) continue;
        try t.expect(inst.rect[2] > 0 and inst.clip_rect[2] >= expected - 0.01);
        visible[@intFromBool(inst.rect[1] >= second[1])] += 1;
    }
    try t.expectEqual([2]usize{ 7, 7 }, visible);
}

test "figure captions share ordinary caption decoration, padding, minimum height and following link offset" {
    const t = std.testing;
    const ins = @import("instance.zig");
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const rules = [_]ui.Rule{ .{ .role = .app, .style = .{ .padding = 16 } }, .{ .role = .caption, .style = .{ .padding = 6, .min_height = 60, .background = 0x334455ff, .border_width = 1, .border = 0x998877ff, .foreground = 0x224466ff } } };
    const vp = try viewport.ViewportMetrics.desktop(400, 300, 1);
    var buf: [256]ins.Instance = undefined;
    var ordinary: []const ins.Instance = &.{};
    defer t.allocator.free(ordinary);
    var link_rects: [2][4]f32 = undefined;
    const firsts = [_]ui.Node{
        .{ .caption = "Figure 1" },
        .{ .figure = .{ .image = .{ .src = "/assets/missing.png", .alt = "" }, .caption = "Figure 1" } },
    };
    for (firsts, 0..) |first, i| {
        const app: ui.App = .{ .name = "Captions", .show_name = false, .styles = &rules, .pages = &.{.{ .path = "/", .title = "Home", .children = &.{
            first,
            .{ .link = .{ .id = 1, .path = "/", .label = "Next" } },
        } }} };
        var actions = a11y.ActionSurface.init(1);
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        _ = try drawWithImages(app, &.{}, vp, &b, &actions, null, &.{});
        link_rects[i] = actions.findById(1).?.rect;
        var decorated = false;
        var glyphs: usize = 0;
        for (b.slice()) |inst| {
            if (std.mem.eql(f32, &inst.fill_rgba, &rgba(0x334455ff))) {
                try t.expectEqual([4]f32{ 16, 16, 368, 60 }, inst.rect);
                try t.expectEqual(@as(f32, 1), inst.border_width);
                decorated = true;
            } else if (inst.kind == @backingInt(ins.Kind.glyph) and std.mem.eql(f32, &inst.fill_rgba, &rgba(0x224466ff))) {
                try t.expectApproxEqAbs(@as(f32, 22), inst.clip_rect[0], 0.01);
                try t.expectApproxEqAbs(@as(f32, 22), inst.clip_rect[1], 0.01);
                glyphs += 1;
            }
        }
        try t.expect(decorated);
        try t.expectEqual(@as(usize, 7), glyphs);
        if (i == 0) ordinary = try t.allocator.dupe(ins.Instance, b.slice()) else try t.expectEqualSlices(u8, std.mem.sliceAsBytes(ordinary), std.mem.sliceAsBytes(b.slice()));
    }
    try t.expectEqual(@as(f32, 16 + 60 + 10), link_rects[0][1]);
    try t.expectEqual(link_rects[0], link_rects[1]);
}

test "styled figure decorates and pads only its media, leaving the caption outside" {
    const t = std.testing;
    const ins = @import("instance.zig");
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const img_atlas = try t.allocator.create(images.ImageAtlas);
    defer t.allocator.destroy(img_atlas);
    img_atlas.* = .{};
    const px: [32 * 16 * 4]u8 = @splat(0xff);
    const assets = [_]ImageAsset{.{ .src = "/assets/plain.png", .entry = (try img_atlas.uploadRgba(32, 16, &px)).* }};
    const app: ui.App = .{
        .name = "Figure",
        .show_name = false,
        .styles = &.{
            .{ .role = .app, .style = .{ .padding = 0 } },
            .{ .role = .caption, .style = .{ .padding = 0, .foreground = 0x224466ff } },
        },
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            ui.styled(.{ .padding = 8, .background = 0x334455ff, .border_width = 2, .border = 0x998877ff }, .{ .figure = .{ .image = .{ .src = "/assets/plain.png", .alt = "", .width = 64 }, .caption = "Figure 1" } }),
        } }},
    };
    const vp = try viewport.ViewportMetrics.desktop(400, 300, 1);
    var buf: [256]ins.Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithImages(app, &.{}, vp, &b, &actions, null, &assets);

    var decorations: usize = 0;
    var quads: usize = 0;
    var glyphs: usize = 0;
    for (b.slice()) |inst| {
        if (std.mem.eql(f32, &inst.fill_rgba, &rgba(0x334455ff))) {
            // 64x32 media plus 8px padding on each side; caption excluded.
            try t.expectEqual(@as(f32, 0), inst.rect[1]);
            try t.expectEqual(@as(f32, 48), inst.rect[3]);
            try t.expectEqual(@as(f32, 2), inst.border_width);
            decorations += 1;
        } else if (inst.kind == @backingInt(ins.Kind.image)) {
            try t.expectEqual([4]f32{ 8, 8, 64, 32 }, inst.rect);
            quads += 1;
        } else if (inst.kind == @backingInt(ins.Kind.glyph) and std.mem.eql(f32, &inst.fill_rgba, &rgba(0x224466ff))) {
            // The caption starts below the media box, unpadded by the figure.
            try t.expectApproxEqAbs(@as(f32, 0), inst.clip_rect[0], 0.01);
            try t.expectApproxEqAbs(@as(f32, 48), inst.clip_rect[1], 0.01);
            glyphs += 1;
        }
    }
    try t.expectEqual(@as(usize, 1), decorations);
    try t.expectEqual(@as(usize, 1), quads);
    try t.expectEqual(@as(usize, 7), glyphs);
}

test "unpadded opaque media keeps a single translucent border visible on all four edges" {
    const t = std.testing;
    const ins = @import("instance.zig");
    const raster = @import("cpu_raster.zig");
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const img_atlas = try t.allocator.create(images.ImageAtlas);
    defer t.allocator.destroy(img_atlas);
    img_atlas.* = .{};
    var blue: [32 * 16 * 4]u8 = undefined;
    for (0..32 * 16) |i| blue[i * 4 ..][0..4].* = .{ 0, 0, 255, 255 };
    const assets = [_]ImageAsset{.{ .src = "/assets/blue.png", .entry = (try img_atlas.uploadRgba(32, 16, &blue)).* }};
    const app: ui.App = .{
        .name = "Border",
        .show_name = false,
        .styles = &.{
            .{ .role = .app, .style = .{ .padding = 0 } },
            .{ .role = .caption, .style = .{ .padding = 0, .foreground = 0x224466ff } },
        },
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            ui.styled(.{ .padding = 0, .background = 0x00ff00ff, .border_width = 3, .border = 0xff000080 }, .{ .figure = .{ .image = .{ .src = "/assets/blue.png", .alt = "", .width = 64 }, .caption = "Figure 1" } }),
        } }},
    };
    // The viewport matches the media so the image reaches every border edge.
    const vp = try viewport.ViewportMetrics.desktop(64, 96, 1);
    var buf: [256]ins.Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithImages(app, &.{}, vp, &b, &actions, null, &assets);

    var strokes: usize = 0;
    var quads: usize = 0;
    var glyphs: usize = 0;
    for (b.slice()) |inst| {
        if (inst.kind == @backingInt(ins.Kind.image)) {
            try t.expectEqual([4]f32{ 0, 0, 64, 32 }, inst.rect);
            try t.expectEqual(@as(f32, 0), inst.border_width);
            quads += 1;
        } else if (std.mem.eql(f32, &inst.fill_rgba, &rgba(0x00ff00ff))) {
            try t.expectEqual([4]f32{ 0, 0, 64, 32 }, inst.rect);
            try t.expectEqual(@as(f32, 0), inst.border_width);
        } else if (inst.kind == @backingInt(ins.Kind.rect) and inst.border_width > 0) {
            try t.expectEqual([4]f32{ 0, 0, 64, 32 }, inst.rect);
            try t.expectEqual(rgba(0), inst.fill_rgba);
            try t.expectEqual(rgba(0xff000080), inst.border_rgba);
            try t.expectEqual(@as(f32, 3), inst.border_width);
            try t.expectEqual(@as(usize, 1), quads);
            strokes += 1;
        } else if (inst.kind == @backingInt(ins.Kind.glyph) and std.mem.eql(f32, &inst.fill_rgba, &rgba(0x224466ff))) {
            try t.expectApproxEqAbs(@as(f32, 32), inst.clip_rect[1], 0.01);
            glyphs += 1;
        }
    }
    try t.expectEqual(@as(usize, 1), quads);
    try t.expectEqual(@as(usize, 1), strokes);
    try t.expectEqual(@as(usize, 7), glyphs);

    const pixels = try t.allocator.alloc(u8, 64 * 96 * 4);
    defer t.allocator.free(pixels);
    var fb = raster.Framebuffer.init(64, 96, pixels);
    raster.rasterizeWithAtlases(&fb, b.slice(), .{ 1, 1, 1, 1 }, ga, img_atlas, null);
    const Probe = struct {
        fn expect(frame_buffer: *const raster.Framebuffer, x: usize, y: usize, want: [3]u8) !void {
            const px = frame_buffer.pixels[(y * 64 + x) * 4 ..][0..4];
            for (want, px[0..3]) |w, got| try std.testing.expect(@abs(@as(i16, w) - got) <= 2);
            try std.testing.expectEqual(@as(u8, 255), px[3]);
        }
    };
    // Half-opaque red stroked once over opaque blue; a second stroke would give 191.
    const ring = [3]u8{ 128, 0, 127 };
    try Probe.expect(&fb, 32, 1, ring);
    try Probe.expect(&fb, 32, 30, ring);
    try Probe.expect(&fb, 1, 16, ring);
    try Probe.expect(&fb, 62, 16, ring);
    // Inside the 3 dp ring the media is untouched by fill or border.
    for ([_][2]usize{ .{ 32, 3 }, .{ 32, 28 }, .{ 3, 16 }, .{ 60, 16 }, .{ 32, 16 } }) |p| try Probe.expect(&fb, p[0], p[1], .{ 0, 0, 255 });
}

test "sprites use declared cell aspect for contain, cover and auto-sizing without changing plain images" {
    const t = std.testing;
    const inst_mod = @import("instance.zig");
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const img_atlas = try t.allocator.create(images.ImageAtlas);
    defer t.allocator.destroy(img_atlas);
    img_atlas.* = .{};
    const sheet_px: [40 * 10 * 4]u8 = @splat(0xaa);
    const plain_px: [20 * 10 * 4]u8 = @splat(0x55);
    const sheet = (try img_atlas.uploadRgba(40, 10, &sheet_px)).*;
    const plain = (try img_atlas.uploadRgba(20, 10, &plain_px)).*;
    const assets = [_]ImageAsset{
        .{ .src = "/assets/sheet.png", .entry = sheet },
        .{ .src = "/assets/plain.png", .entry = plain },
    };
    const square_col1: ui.Sprite = .{ .columns = 2, .rows = 1, .column = 1, .row = 0 };
    const tall_col0: ui.Sprite = .{ .columns = 2, .rows = 1, .column = 0, .row = 0, .cell_width = 1, .cell_height = 2 };
    const wide_col1: ui.Sprite = .{ .columns = 2, .rows = 1, .column = 1, .row = 0, .cell_width = 4, .cell_height = 1 };
    const app: ui.App = .{
        .name = "Sprites",
        .show_name = false,
        .styles = &.{.{ .role = .app, .style = .{ .padding = 0 } }},
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            .{ .image = .{ .src = "/assets/sheet.png", .alt = "", .width = 32, .height = 32, .fit = .contain, .sprite = square_col1 } },
            .{ .image = .{ .src = "/assets/sheet.png", .alt = "", .width = 32, .height = 32, .fit = .cover, .sprite = tall_col0 } },
            .{ .image = .{ .src = "/assets/sheet.png", .alt = "", .width = 32, .height = 32, .fit = .contain, .sprite = tall_col0 } },
            .{ .image = .{ .src = "/assets/sheet.png", .alt = "", .width = 32, .height = 32, .fit = .cover, .sprite = wide_col1 } },
            .{ .image = .{ .src = "/assets/sheet.png", .alt = "", .width = 32, .height = 32, .fit = .contain, .sprite = wide_col1 } },
            .{ .image = .{ .src = "/assets/sheet.png", .alt = "", .width = 24, .sprite = square_col1 } },
            .{ .row = &.{
                .{ .image = .{ .src = "/assets/sheet.png", .alt = "", .height = 24, .sprite = tall_col0 } },
                .{ .link = .{ .id = 1, .path = "/", .label = "Side" } },
            } },
            .{ .image = .{ .src = "/assets/sheet.png", .alt = "", .sprite = square_col1 } },
            .{ .image = .{ .src = "/assets/plain.png", .alt = "", .width = 32, .height = 32, .fit = .contain } },
            .{ .image = .{ .src = "/assets/plain.png", .alt = "" } },
        } }},
    };
    const vp = try viewport.ViewportMetrics.desktop(400, 500, 1);
    var buf: [256]inst_mod.Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithImages(app, &.{}, vp, &b, &actions, null, &assets);

    try t.expect(sheet.source_aspect == null and plain.source_aspect == null);
    var quads: [16]inst_mod.Instance = undefined;
    var quad_count: usize = 0;
    for (b.slice()) |inst| {
        if (inst.kind == @backingInt(inst_mod.Kind.image)) {
            quads[quad_count] = inst;
            quad_count += 1;
        }
    }
    try t.expectEqual(@as(usize, 10), quad_count);

    const sx: f32 = @floatFromInt(sheet.x);
    const sy: f32 = @floatFromInt(sheet.y);
    const px: f32 = @floatFromInt(plain.x);
    const py: f32 = @floatFromInt(plain.y);

    // 40x10 2-column sheet, default square sprite into 32x32 contain fills 32x32 and samples 20x10 UV.
    try t.expectEqual([4]f32{ 0, 0, 32, 32 }, quads[0].rect);
    try t.expectEqual([4]f32{ sx + 20, sy, sx + 40, sy + 10 }, quads[0].radii);
    // Declared 1:2 portrait sprite into 32x32: cover crops Y proportionally, contain pillarboxes X.
    try t.expectEqual([4]f32{ 0, 42, 32, 32 }, quads[1].rect);
    try t.expectEqual([4]f32{ sx, sy + 2.5, sx + 20, sy + 7.5 }, quads[1].radii);
    try t.expectEqual([4]f32{ 8, 84, 16, 32 }, quads[2].rect);
    try t.expectEqual([4]f32{ sx, sy, sx + 20, sy + 10 }, quads[2].radii);
    // Declared 4:1 wide sprite into 32x32: cover crops X proportionally, contain letterboxes Y.
    try t.expectEqual([4]f32{ 0, 126, 32, 32 }, quads[3].rect);
    try t.expectEqual([4]f32{ sx + 27.5, sy, sx + 32.5, sy + 10 }, quads[3].radii);
    try t.expectEqual([4]f32{ 0, 180, 32, 8 }, quads[4].rect);
    try t.expectEqual([4]f32{ sx + 20, sy, sx + 40, sy + 10 }, quads[4].radii);
    // Auto-height (width only), auto-width in intrinsic row (height only), and full auto-size honor declared cell aspect.
    try t.expectEqual([4]f32{ 0, 210, 24, 24 }, quads[5].rect);
    try t.expectEqual([4]f32{ sx + 20, sy, sx + 40, sy + 10 }, quads[5].radii);
    try t.expectEqual([4]f32{ 0, 244, 12, 24 }, quads[6].rect);
    try t.expectEqual([4]f32{ sx, sy, sx + 20, sy + 10 }, quads[6].radii);
    const side = actions.findById(1).?.rect;
    try t.expectEqual(@as(f32, 22), side[0]);
    try t.expectEqual(@as(f32, 244), side[1]);
    try t.expectEqual([4]f32{ 0, 298, 10, 10 }, quads[7].rect);
    try t.expectEqual([4]f32{ sx + 20, sy, sx + 40, sy + 10 }, quads[7].radii);
    // Plain 20x10 non-sprite retains its 2:1 pixel aspect for both contain and auto-sizing.
    try t.expectEqual([4]f32{ 0, 326, 32, 16 }, quads[8].rect);
    try t.expectEqual([4]f32{ px, py, px + 20, py + 10 }, quads[8].radii);
    try t.expectEqual([4]f32{ 0, 360, 20, 10 }, quads[9].rect);
    try t.expectEqual([4]f32{ px, py, px + 20, py + 10 }, quads[9].radii);
}

test "magnified sprite cells in images and figures never bleed from neighboring cells" {
    const t = std.testing;
    const ins = @import("instance.zig");
    const raster = @import("cpu_raster.zig");
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const img_atlas = try t.allocator.create(images.ImageAtlas);
    defer t.allocator.destroy(img_atlas);
    img_atlas.* = .{};
    const red = [4]u8{ 255, 0, 0, 255 };
    const blue = [4]u8{ 0, 0, 255, 255 };
    // 4x2 opaque sheet, red left and blue right, plus a 2x1 sheet of one-texel cells.
    var sheet_px: [4 * 2 * 4]u8 = undefined;
    for (0..8) |i| sheet_px[i * 4 ..][0..4].* = if (i % 4 < 2) red else blue;
    const assets = [_]ImageAsset{
        .{ .src = "/assets/sheet.png", .entry = (try img_atlas.uploadRgba(4, 2, &sheet_px)).* },
        .{ .src = "/assets/pair.png", .entry = (try img_atlas.uploadRgba(2, 1, &(red ++ blue))).* },
    };
    const right: ui.Sprite = .{ .columns = 2, .rows = 1, .column = 1, .row = 0 };
    const app: ui.App = .{
        .name = "Sheet",
        .show_name = false,
        .styles = &.{.{ .role = .app, .style = .{ .padding = 0 } }},
        .pages = &.{.{
            .title = "Home",
            .path = "/",
            .children = &.{
                ui.styled(.{ .padding = 0 }, .{ .image = .{ .src = "/assets/sheet.png", .alt = "", .width = 20, .height = 20, .sprite = right } }),
                ui.styled(.{ .padding = 0 }, .{ .figure = .{ .image = .{ .src = "/assets/sheet.png", .alt = "", .width = 20, .height = 20, .sprite = right } } }),
                ui.styled(.{ .padding = 0 }, .{ .image = .{ .src = "/assets/pair.png", .alt = "", .width = 20, .height = 20, .sprite = right } }),
                // Control: the whole sheet as an ordinary image keeps bilinear filtering.
                ui.styled(.{ .padding = 0 }, .{ .image = .{ .src = "/assets/sheet.png", .alt = "", .width = 20 } }),
            },
        }},
    };
    const vp = try viewport.ViewportMetrics.desktop(40, 200, 1);
    var buf: [64]ins.Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithImages(app, &.{}, vp, &b, &actions, null, &assets);

    const pixels = try t.allocator.alloc(u8, 40 * 200 * 4);
    defer t.allocator.free(pixels);
    var fb = raster.Framebuffer.init(40, 200, pixels);
    raster.rasterizeWithAtlases(&fb, b.slice(), .{ 1, 1, 1, 1 }, ga, img_atlas, null);
    const Probe = struct {
        fn at(frame_buffer: *const raster.Framebuffer, x: usize, y: usize) [4]u8 {
            return frame_buffer.pixels[(y * 40 + x) * 4 ..][0..4].*;
        }
    };

    var quads: usize = 0;
    for (b.slice()) |inst| {
        if (inst.kind != @backingInt(ins.Kind.image)) continue;
        const r = inst.rect;
        // Only fully covered pixel centers; the quad's edge pixels are included.
        const x0: usize = @intFromFloat(@ceil(r[0]));
        const y0: usize = @intFromFloat(@ceil(r[1]));
        const x1: usize = @intFromFloat(@floor(r[0] + r[2]));
        const y1: usize = @intFromFloat(@floor(r[1] + r[3]));
        try t.expectEqual(@as(usize, 20), x1 - x0);
        if (quads < 3) {
            try t.expect(y1 - y0 >= 19);
            for (y0..y1) |y| {
                for (x0..x1) |x| try t.expectEqual(blue, Probe.at(&fb, x, y));
            }
        } else {
            try t.expectEqual([4]f32{ 0, 0, 0, 0 }, inst.shadow_rgba);
            const mid = (y0 + y1) / 2;
            try t.expectEqual(red, Probe.at(&fb, x0, mid));
            try t.expectEqual(blue, Probe.at(&fb, x1 - 1, mid));
            // 40% of the way from the last red center to the first blue one.
            const blend = Probe.at(&fb, x0 + 9, mid);
            try t.expect(@abs(@as(i16, 153) - blend[0]) <= 1 and @abs(@as(i16, 102) - blend[2]) <= 1);
        }
        quads += 1;
    }
    try t.expectEqual(@as(usize, 4), quads);
}

test "late image geometry follows visible focus but respects manual scroll" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [256]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    const vp = try viewport.ViewportMetrics.desktop(400, 180, 1);
    const children = &[_]ui.Node{
        .{ .image = .{ .src = "/photo.webp", .alt = "", .width = 320 } },
        .{ .link = .{ .id = 1, .path = "/", .label = "Next" } },
        .{ .image = .{ .src = "/tail.webp", .alt = "", .height = 700 } },
    };
    const state: ui.State = .{ .focus = 1 };
    const assets = [_]ImageAsset{.{ .src = "/photo.webp", .entry = .{ .occupied = true, .w = 32, .h = 48 } }};
    for ([_]u32{ 0, 87 }) |id| {
        const app: ui.App = .{ .name = "Media", .show_name = false, .pages = &.{.{
            .title = "Media",
            .path = "/",
            .children = if (id == 0) children else &.{ui.arrange(.{ .height = .{ .fixed = 128 }, .scroll = true, .scroll_id = 87 }, .{ .column = children })},
        }} };
        var scrolls: ScrollState = .{};
        for ([_][]const ImageAsset{ &.{}, &assets, &.{} }) |table| {
            var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
            _ = try drawWithImages(app, &state, vp, &b, &actions, &scrolls, table);
            try t.expectEqual(1, actions.focused_action_id);
            try t.expectEqual(@as(f32, 44), actions.findById(1).?.rect[3]);
        }
        try t.expect(scrolls.scrollBy(id, 90));
        const manual = scrolls.get(id).?.offset;
        for (0..2) |_| {
            var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
            _ = try drawWithImages(app, &state, vp, &b, &actions, &scrolls, &assets);
            try t.expectEqual(manual, scrolls.get(id).?.offset);
            try t.expect(actions.findById(1) == null);
        }
    }
}

test "missing narrow image sizes to its alternative before the next link" {
    const t = std.testing;
    const ins = @import("instance.zig");
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [256]ins.Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    const vp = try viewport.ViewportMetrics.desktop(400, 180, 1);
    const app: ui.App = .{ .name = "Media", .show_name = false, .pages = &.{.{ .path = "/", .title = "Map", .children = &.{
        .{ .row = &.{
            ui.styled(.{ .weight = 700, .font_size = 20, .foreground = 0x123456ff }, .{ .image = .{ .src = "/map.webp", .alt = "Map", .width = 1 } }),
            .{ .link = .{ .id = 1, .path = "/", .label = "Next" } },
        } },
    } }} };
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &.{}, vp, &b, &actions);
    const measured = ga.measureWidthWeighted("Map", 20, .bold);
    const link = actions.findById(1).?.rect;
    const pad = dp(ui.resolve(app, .app, .{}).padding);
    const gap = dp(ui.resolve(app, .row, .{}).gap);
    try t.expectApproxEqAbs(pad + measured + gap, link[0], 0.01);
    var count: usize = 0;
    for (b.slice()) |inst| {
        if (inst.kind != @backingInt(ins.Kind.glyph) or !std.mem.eql(f32, &inst.fill_rgba, &rgba(0x123456ff))) continue;
        try t.expect(inst.clip_rect[2] >= measured - 0.01 and inst.rect[0] + inst.rect[2] <= link[0]);
        count += 1;
    }
    try t.expectEqual(@as(usize, 3), count);
}

test "component fonts choose caller TTFs by family and preserve an unbound fallback" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const fonts = try t.allocator.alloc(FontAsset, 5);
    defer t.allocator.free(fonts);
    var bytes: [512]u8 = undefined;
    const len = @import("ttf.zig").buildSyntheticTestTtf(&bytes);
    const app: ui.App = .{
        .name = "Test",
        .show_name = false,
        .font_faces = &.{
            .{ .family = "Book", .src = "/book.ttf" },
            .{ .family = "Book", .src = "/book-heavy.ttf", .weight = 800 },
            .{ .family = "Display", .src = "/display.woff2" },
            .{ .family = "Mono", .src = "/mono.ttf" },
            .{ .family = "Extra", .src = "/extra.ttf" },
        },
        .tokens = .{ .body_font = "Book", .display_font = "Display" },
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            .{ .text = "AV" },
            ui.styled(.{ .weight = 400, .font_size = 16 }, .{ .heading = "A" }),
            ui.styled(.{ .font_family = "System", .weight = 800 }, .{ .text = "V" }),
        } }},
    };
    for (app.font_faces, fonts) |face, *asset| try asset.initInPlace(face, bytes[0..len]);
    @memset(&bytes, 0);
    try t.expect(FontAsset.resolve(fonts, "book", 700) == &fonts[1].resident);
    try t.expect(FontAsset.resolve(fonts, "Book", 600) == &fonts[0].resident);
    try t.expect(FontAsset.resolve(fonts, null, 700) == null);
    try t.expect(FontAsset.resolve(fonts, "Extra", 400) == &fonts[4].resident);
    var storage: [256]@import("instance.zig").Instance = undefined;
    var b = kit.DrawBuilder.init(&storage, &theme.LIGHT, ga);
    var actions = a11y.ActionSurface.init(1);
    const vp = try viewport.ViewportMetrics.desktop(480, 400, 1);
    _ = try drawWithAssets(app, &.{}, vp, &b, &actions, null, &.{}, fonts);
    var body = false;
    var heading = false;
    var fallback = false;
    for (ga.entries[0..ga.entry_count]) |entry| {
        if (entry.key.codepoint == 'A') {
            if (entry.key.face_id == fonts[0].resident.id) body = true;
            if (entry.key.face_id == fonts[2].resident.id) heading = true;
        }
        if (entry.key.codepoint == 'V' and entry.key.weight == .bold and entry.key.face_id == 0) fallback = true;
    }
    try t.expect(body and heading and fallback);
}

test "native images propagate normal and multiply blend per instance while preserving order, fit, sprite, radius, and clip" {
    const t = std.testing;
    const inst_mod = @import("instance.zig");
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const img_atlas = try t.allocator.create(images.ImageAtlas);
    defer t.allocator.destroy(img_atlas);
    img_atlas.* = .{};
    const px_a: [32 * 16 * 4]u8 = @splat(0xcc);
    const px_b: [48 * 24 * 4]u8 = @splat(0x88);
    const entry_a = (try img_atlas.uploadRgba(32, 16, &px_a)).*;
    const entry_b = (try img_atlas.uploadRgba(48, 24, &px_b)).*;
    const assets = [_]ImageAsset{
        .{ .src = "/assets/a.png", .entry = entry_a },
        .{ .src = "/assets/b.png", .entry = entry_b },
    };
    const cell: ui.Sprite = .{ .columns = 4, .rows = 3, .column = 2, .row = 1, .cell_width = 12, .cell_height = 8 };
    const app: ui.App = .{
        .name = "Blend",
        .show_name = false,
        .styles = &.{.{ .role = .app, .style = .{ .padding = 0 } }},
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            ui.styled(.{ .radius = 4 }, .{ .image = .{ .src = "/assets/a.png", .alt = "First", .width = 64, .blend = .normal } }),
            ui.styled(.{ .radius = 8 }, .{ .figure = .{ .image = .{ .src = "/assets/b.png", .alt = "Second", .width = 96, .height = 32, .fit = .cover, .blend = .multiply, .sprite = cell }, .caption = "" } }),
            ui.styled(.{ .radius = 5 }, .{ .image = .{ .src = "/assets/b.png", .alt = "Third", .width = 96, .height = 32, .fit = .contain, .blend = .normal, .sprite = cell } }),
        } }},
    };
    const vp = try viewport.ViewportMetrics.desktop(320, 300, 1);
    var buf: [256]inst_mod.Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithImages(app, &.{}, vp, &b, &actions, null, &assets);

    var quads: [4]inst_mod.Instance = undefined;
    var quad_count: usize = 0;
    for (b.slice()) |inst| {
        if (inst.kind == @backingInt(inst_mod.Kind.image)) {
            quads[quad_count] = inst;
            quad_count += 1;
        }
    }
    try t.expectEqual(@as(usize, 3), quad_count);
    try t.expect(!quads[0].multiplyBlendEnabled());
    try t.expect(quads[1].multiplyBlendEnabled());
    try t.expect(!quads[2].multiplyBlendEnabled());

    // Preserve paint order, clip, radius, sprite UVs, and cover/contain fitting.
    try t.expect(quads[0].z_order < quads[1].z_order and quads[1].z_order < quads[2].z_order);
    try t.expect(quads[0].clipEnabled() and quads[1].clipEnabled() and quads[2].clipEnabled());
    try t.expectEqual(@as(f32, 4), quads[0].shadow_offset_x);
    try t.expectEqual(@as(f32, 8), quads[1].shadow_offset_x);
    try t.expectEqual(@as(f32, 5), quads[2].shadow_offset_x);

    const bx: f32 = @floatFromInt(entry_b.x);
    const by: f32 = @floatFromInt(entry_b.y);
    try t.expectEqual([4]f32{ bx + 24, by + 10, bx + 36, by + 14 }, quads[1].radii);
    try t.expectEqual([4]f32{ bx + 24, by + 8, bx + 36, by + 16 }, quads[2].radii);
    try t.expectEqual(@as(f32, 96), quads[1].rect[2]);
    try t.expectEqual(@as(f32, 48), quads[2].rect[2]);
}

test "viewport ranges omit side panes, gaps and actions at logical breakpoints" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const rail = comptime ui.arrange(.{ .visible_from = 600, .scroll = true, .scroll_id = 80 }, links(1));
    const inspector = comptime ui.arrange(.{ .visible_from = 900 }, .{ .column = &.{.{ .link = .{ .id = 7, .path = "/", .label = "Inspector" } }} });
    const app: ui.App = .{ .name = "Three panes", .show_name = false, .styles = &.{
        .{ .role = .app, .style = .{ .padding = 0 } },
        .{ .role = .row, .style = .{ .gap = 10 } },
    }, .pages = &.{.{ .title = "Main", .path = "/", .children = &.{
        ui.arrange(.{ .height = .viewport, .tracks = &.{ .{ .fixed = 140 }, .{ .weight = 1 }, .{ .weight = 1 } } }, .{ .row = &.{
            rail, .{ .link = .{ .id = 8, .label = "Content", .path = "/" } }, inspector,
        } }),
    } }} };
    var buf: [512]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var state: ui.State = .{ .focus = 7 };
    var scroll: ScrollState = .{};
    for ([_]u16{ 901, 900, 899, 601, 600, 599, 600, 900 }, 0..) |w, step| {
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        const width = dp(w);
        state.setViewportWidth(app, width);
        _ = try drawWithScroll(app, &state, try viewport.ViewportMetrics.desktop(width, 160, if (step % 2 == 0) 1 else 2), &b, &actions, &scroll);
        try t.expectEqual(w >= 600, actions.findById(1) != null);
        try t.expectEqual(w >= 900, actions.findById(7) != null);
        const expected = if (w < 600) width else if (w < 900) width - 150 else (width - 160) / 2;
        try t.expectApproxEqAbs(expected, actions.findById(8).?.rect[2], 0.01);
        if (step == 0) try t.expect(scroll.scrollBy(80, 10));
        if (step == 6) try t.expectEqual(10, scroll.get(80).?.offset);
        if (step >= 2) try t.expectEqual(0, state.focus);
    }
}

test "anonymous scroll offsets stay with their pane when an earlier pane is hidden" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const pane: ui.Layout = .{ .scroll = true, .height = .{ .fixed = 100 } };
    // Two anonymous panes share one hidden wrapper, so both precede the last.
    const wide = comptime ui.arrange(.{ .visible_from = 500 }, .{ .column = &.{ ui.arrange(pane, links(1)), ui.arrange(pane, links(11)) } });
    const app: ui.App = .{ .name = "Anonymous", .show_name = false, .pages = &.{.{ .title = "Main", .path = "/", .children = &.{
        wide, ui.arrange(pane, links(21)),
    } }} };
    var buf: [512]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var scrolls: ScrollState = .{};
    const Pass = struct {
        fn draw(application: ui.App, glyphs: *atlas.GlyphAtlas, instances: []@import("instance.zig").Instance, surface: *a11y.ActionSurface, retained: *ScrollState, width: f32) !void {
            var b = kit.DrawBuilder.init(instances, &theme.LIGHT, glyphs);
            _ = try drawWithScroll(application, &.{}, try viewport.ViewportMetrics.desktop(width, 600, 1), &b, surface, retained);
        }
        fn scroll(retained: *ScrollState, slot: usize, delta: f32) !void {
            const clip = retained.entries[slot].clip;
            try std.testing.expect(retained.scrollAt(clip[0] + 1, clip[1] + 1, delta));
        }
    };
    try Pass.draw(app, ga, &buf, &actions, &scrolls, 610);
    try t.expectEqual(3, scrolls.count);
    try Pass.scroll(&scrolls, 0, 54);
    try Pass.scroll(&scrolls, 1, 30);
    try Pass.draw(app, ga, &buf, &actions, &scrolls, 390);
    try t.expectEqual(1, scrolls.count);
    try t.expectEqual(2, scrolls.entries[0].ordinal);
    try t.expectEqual(0, scrolls.entries[0].scroll.offset);
    try Pass.scroll(&scrolls, 0, 20);
    try Pass.draw(app, ga, &buf, &actions, &scrolls, 390);
    try t.expectEqual(20, scrolls.entries[0].scroll.offset);
    try Pass.draw(app, ga, &buf, &actions, &scrolls, 610);
    for ([_]f32{ 54, 30, 20 }, scrolls.entries[0..3]) |want, e| try t.expectEqual(want, e.scroll.offset);
    try t.expectEqual(0, scrolls.dormant_count);
}

test "dormant scroll offsets survive a full set of active panes and evict the oldest" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const capacity = ScrollState.capacity;
    const Panes = struct {
        const items = blk: {
            var nodes: [capacity]ui.Node = undefined;
            for (&nodes, 0..) |*node, i| node.* = ui.arrange(.{ .scroll = true, .scroll_id = 1 + i, .height = .{ .fixed = 20 } }, .{ .column = &.{
                .{ .link = .{ .id = 100 + i, .path = "/", .label = "Open" } },
            } });
            break :blk nodes;
        };
    };
    const narrow = comptime ui.arrange(.{ .visible_below = 500, .scroll = true, .scroll_id = 500, .height = .{ .fixed = 100 } }, links(1));
    const app: ui.App = .{ .name = "Many", .show_name = false, .pages = &.{.{ .title = "Main", .path = "/", .children = &.{
        narrow, ui.arrange(.{ .visible_from = 500, .visible_below = 900 }, .{ .column = &Panes.items }),
    } }} };
    var buf: [512]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var scrolls: ScrollState = .{};
    for ([_]u16{ 400, 600, 400, 600, 900, 400, 600 }, 0..) |w, step| {
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        _ = try drawWithScroll(app, &.{}, try viewport.ViewportMetrics.desktop(dp(w), 300, 1), &b, &actions, &scrolls);
        switch (step) {
            0 => try t.expect(scrolls.scrollBy(500, 30)),
            1, 3 => {
                // The narrow pane is retained but is not an active scrollport.
                try t.expectEqual(capacity, scrolls.count);
                try t.expect(scrolls.get(500) == null);
                try t.expectEqual(1, scrolls.dormant_count);
                for (1..capacity + 1) |id| if (step == 3) try t.expect(scrolls.scrollBy(@intCast(id), 10));
            },
            2 => try t.expectEqual(30, scrolls.get(500).?.offset),
            4 => {
                // Every pane is dormant. The one that left view earliest is evicted.
                try t.expectEqual(0, scrolls.count);
                try t.expectEqual(capacity, scrolls.dormant_count);
                try t.expect(scrolls.retained(500, 0) == null);
            },
            5 => try t.expectEqual(0, scrolls.get(500).?.offset),
            6 => for (1..capacity + 1) |id| try t.expectEqual(10, scrolls.get(@intCast(id)).?.offset),
            else => unreachable,
        }
    }
}

test "dormant media in a form does not inflate a content track or shift the last cell" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const app: ui.App = .{ .name = "Test", .show_name = false, .styles = &.{
        .{ .role = .app, .style = .{ .padding = 0 } },
        .{ .role = .row, .style = .{ .gap = 10 } },
    }, .pages = &.{.{ .title = "Page", .path = "/", .children = &.{
        ui.arrange(.{ .tracks = &.{ .{}, .{ .weight = 1 }, .{ .fixed = 95 } } }, .{ .row = &.{
            .{ .form = .{ .action = "/", .children = &.{
                .{ .hidden = .{ .name = "key", .value = "value" } },
                .{ .input = .{ .id = 1, .label = "Field", .name = "field" } },
                ui.arrange(.{ .visible_from = 700 }, .{ .column = &.{
                    .{ .image = .{ .src = "/asset.png", .alt = "Media", .width = 410 } },
                } }),
            } } },
            ui.styled(.{}, ui.arrange(.{ .visible_from = 700 }, .{ .column = &.{
                .{ .link = .{ .id = 2, .label = "Middle", .path = "/" } },
            } })),
            .{ .link = .{ .id = 3, .label = "Last", .path = "/" } },
        } }),
    } }} };
    var actions = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var buf: [256]@import("instance.zig").Instance = undefined;
    for ([_]f32{ 700, 480, 700, 480 }) |w| {
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        state.setViewportWidth(app, w);
        try draw(app, &state, try viewport.ViewportMetrics.desktop(w, 500, 1), &b, &actions);
        const last = actions.findById(3).?.rect;
        try t.expectApproxEqAbs(@as(f32, 95), last[2], 0.01);
        try t.expectEqual(w >= 700, actions.findById(2) != null);
        if (w < 700) try t.expect(last[0] < 200);
    }
}

test "hidden form metadata leaves submit geometry and the editor budget intact" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const fields = try t.allocator.alloc(ui.Node, 2048 + ui.max_fields + 1);
    defer t.allocator.free(fields);
    @memset(fields[0..2048], .{ .hidden = .{ .name = "key", .value = "value" } });
    fields[2048] = .{ .submit = .{ .id = 1, .label = "Send", .name = "intent", .value = "send" } };
    var nodes = [_]ui.Node{.{ .form = .{ .action = "/", .children = fields[2048..2049] } }};
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Page", .path = "/", .children = &nodes }} };
    const vp = try viewport.ViewportMetrics.desktop(480, 500, 1);
    var actions = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    var buf: [512]@import("instance.zig").Instance = undefined;
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    const rect = actions.findById(1).?.rect;
    nodes[0].form.children = fields[0..2049];
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    try t.expectEqual(1, actions.count);
    try t.expectEqual(rect, actions.findById(1).?.rect);

    for (fields[2048..], 1..) |*field, id| {
        field.* = .{ .input = .{ .id = @intCast(id), .name = "field", .label = "Field" } };
    }
    nodes[0].form.children = fields[0 .. fields.len - 1];
    try state.edit(app, 1, "edited");
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    const count = actions.count;
    nodes[0].form.children = fields;
    try t.expectError(error.TooManyFields, draw(app, &state, vp, &b, &actions));
    try t.expectEqual(count, actions.count);
    try t.expectEqualStrings("edited", state.value(1));
}

test "canvas bounds explicit tracks and measured boxes independently" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const children = try t.allocator.alloc(ui.Node, 2049);
    defer t.allocator.free(children);
    @memset(children, .{ .hidden = .{ .name = "key", .value = "value" } });
    const tracks: [2049]ui.Track = @splat(.{ .weight = 1 });
    var column: ui.Node = .{ .column = children[0..2048] };
    var group = [_]ui.Node{ui.arrangeRuntime(.{ .tracks = tracks[0..2048] }, &column)};
    var nodes = [_]ui.Node{.{ .form = .{ .action = "/", .children = &group } }};
    const app: ui.App = .{ .name = "Test", .pages = &.{.{ .title = "Page", .path = "/", .children = &nodes }} };
    const vp = try viewport.ViewportMetrics.desktop(480, 500, 1);
    var actions = a11y.ActionSurface.init(1);
    const state: ui.State = .{};
    var buf: [512]@import("instance.zig").Instance = undefined;
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    column.column = children;
    group[0] = ui.arrangeRuntime(.{ .tracks = &tracks }, &column);
    try t.expectError(error.TooManyBoxes, draw(app, &state, vp, &b, &actions));

    // The page and form each consume one of the 2048 boxes.
    @memset(children[0..2046], .divider);
    nodes[0].form.children = children;
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    children[2048] = .divider;
    try t.expectError(error.TooManyBoxes, draw(app, &state, vp, &b, &actions));
    try t.expectEqual(0, b.clip_depth);
}

test "opt-in app name uses ordinary text before full-width navigation" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [256]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    const app: ui.App = .{
        .name = "Store",
        .show_name = true,
        .styles = &.{
            .{ .role = .app, .style = .{ .padding = 0, .gap = 0 } },
            .{ .role = .text, .style = .{ .min_height = 72 } },
        },
        .navigation = &.{.{ .id = 1, .label = "Home", .path = "/" }},
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{.{ .link = .{ .id = 2, .label = "Next", .path = "/" } }} }},
    };
    try draw(app, &.{}, try viewport.ViewportMetrics.desktop(900, 600, 1), &b, &actions);
    const nav = actions.findById(1).?.rect;
    try t.expectEqual(72, nav[1]);
    try t.expectEqual(0, nav[0]);
    try t.expectEqual(nav[1] + nav[3], actions.findById(2).?.rect[1]);
}

test "canvas select announces the displayed option across activation and redraw" {
    const t = std.testing;
    const app: ui.App = .{ .name = "Choices", .pages = &.{.{ .title = "Main", .path = "/", .children = &.{
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .select = .{ .id = 17, .name = "size", .label = "Size", .options = &.{
                .{ .value = "s", .label = "Small" },
                .{ .value = "l", .label = "Large", .selected = true },
            } } },
            .{ .select = .{ .id = 18, .name = "empty", .label = "Empty", .options = &.{} } },
        } } },
    } }} };
    try ui.validate(app);
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [512]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    const vp = try viewport.ViewportMetrics.desktop(800, 600, 1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    const before = actions.findById(17).?.*;
    const generation = actions.generation;
    try t.expectEqualStrings("Size: Large", before.labelSlice());
    try t.expectEqualStrings("Empty: ", actions.findById(18).?.labelSlice());
    try t.expectEqual(Item.DEFAULT_UI_BUTTON_CAPS | Item.CAP_SELECT, before.capabilities_mask);
    try t.expect(!before.checked and !before.focused);

    var inbox: a11y.ActionInbox(2) = .{};
    _ = try actions.invokeById(17, .uia_invoke, &inbox);
    const invocation = inbox.popValidated(&actions).?;
    try t.expectEqual(17, invocation.action_id);
    try t.expect(try state.activate(app, invocation.action_id) == .none);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    try draw(app, &state, vp, &b, &actions);
    const after = actions.findById(17).?;
    try t.expectEqualStrings("Size: Small", after.labelSlice());
    try t.expectEqualStrings("Empty: ", actions.findById(18).?.labelSlice());
    try t.expectEqual(17, actions.focused_action_id);
    try t.expect(after.focused and !after.checked);
    try t.expectEqual(before.capabilities_mask, after.capabilities_mask);
    try t.expectEqual(before.rect, after.rect);
    try t.expectEqual(before.node_incarnation, after.node_incarnation);
    try t.expectEqual(generation, actions.generation);
}

test "canvas select shares the action label budget at UTF-8 boundaries" {
    const t = std.testing;
    var buf: @FieldType(Item, "label") = undefined;
    const prefix: [30]u8 = @splat('x');
    const field = prefix ++ "猫" ++ prefix ++ "猫";
    const option = prefix ++ "🌊" ++ prefix ++ "🌊";
    try t.expectEqualStrings(prefix ++ "猫" ++ prefix[0..25] ++ ": 🌊", Frame.selectLabel(&buf, field, "🌊"));
    try t.expectEqualStrings("猫: " ++ prefix ++ "🌊" ++ prefix[0..25], Frame.selectLabel(&buf, "猫", option));
    const both = Frame.selectLabel(&buf, field, option);
    try t.expectEqualStrings(prefix ++ ": " ++ prefix, both);
    try t.expect(std.unicode.utf8ValidateSlice(both));
}

test "typed choice actions publish their real checked state and capabilities" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const toggle_caps = Item.DEFAULT_UI_TOGGLE_CAPS;
    const select_caps = Item.DEFAULT_UI_BUTTON_CAPS | Item.CAP_SELECT;
    const app: ui.App = .{ .name = "Choices", .show_name = false, .styles = &.{.{ .role = .app, .style = .{ .padding = 0 } }}, .pages = &.{.{ .title = "Main", .path = "/", .children = &.{.{ .form = .{ .action = "/save", .children = &.{
        .{ .checkbox = .{ .id = 1, .name = "a", .label = "A" } },
        .{ .checkbox = .{ .id = 2, .name = "b", .label = "B", .value = "yes", .checked = true } },
        .{ .select = .{ .id = 3, .name = "s", .label = "S", .options = &.{ .{ .value = "x", .label = "X" }, .{ .value = "y", .label = "Y" } } } },
        ui.arrange(.{ .visible_from = 600 }, .{ .column = &.{.{ .checkbox = .{ .id = 4, .name = "w", .label = "Wide", .checked = true } }} }),
        ui.arrange(.{ .scroll = true, .scroll_id = 9, .height = .{ .fixed = 90 } }, .{ .column = &.{
            .{ .text = "Spacer" },
            .{ .checkbox = .{ .id = 5, .name = "c", .label = "C" } },
        } }),
    } } }} }} };
    try ui.validate(app);
    var buf: [1024]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var scrolls: ScrollState = .{};
    var inbox: a11y.ActionInbox(8) = .{};
    var log: a11y.ActionLog(8) = .{};
    var state: ui.State = .{};
    const wide = try viewport.ViewportMetrics.desktop(800, 2000, 1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithScroll(app, &state, wide, &b, &actions, &scrolls);
    try t.expect(actions.findById(5).?.rect[3] < 44);
    const geometry = [_]Rect{ actions.findById(1).?.rect, actions.findById(2).?.rect, actions.findById(3).?.rect };
    const incarnation = actions.findById(1).?.node_incarnation;
    const generation = actions.generation;
    for ([_]u32{ 1, 2, 4, 5 }, [_]bool{ false, true, true, false }) |id, checked| {
        const item = actions.findById(id).?;
        try t.expectEqual(toggle_caps, item.capabilities_mask);
        try t.expectEqual(checked, item.checked);
        try t.expect(item.canFocus() and item.canInvoke());
    }
    // Activation cycles options; free text and toggling are not offered.
    const select = actions.findById(3).?;
    try t.expectEqual(select_caps, select.capabilities_mask);
    try t.expect(!select.checked);

    // Keyboard, pointer and replayed invocations all reach State.activate.
    log.record(try actions.invokeById(1, .keyboard, &inbox));
    const center = actions.findById(2).?.centerLogical();
    log.record(try actions.invokeAtPoint(center[0], center[1], &inbox));
    while (inbox.popValidated(&actions)) |inv| _ = try state.activate(app, inv.action_id);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithScroll(app, &state, wide, &b, &actions, &scrolls);
    try t.expect(actions.findById(1).?.checked and !actions.findById(2).?.checked);
    try t.expectEqual(2, actions.focused_action_id);
    try t.expectEqual(incarnation, actions.findById(1).?.node_incarnation);
    try t.expectEqual(generation, actions.generation);
    for (geometry, 1..) |rect, id| try t.expectEqual(rect, actions.findById(@intCast(id)).?.rect);
    log.rewind();
    while (try log.replayNext(&inbox)) {}
    while (inbox.popValidated(&actions)) |inv| _ = try state.activate(app, inv.action_id);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithScroll(app, &state, wide, &b, &actions, &scrolls);
    try t.expect(!actions.findById(1).?.checked and actions.findById(2).?.checked);

    // A clipped checkbox inside a scrolled port keeps its state.
    _ = try state.activate(app, 5);
    try t.expect(scrolls.scrollBy(9, 1e6));
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithScroll(app, &state, wide, &b, &actions, &scrolls);
    try t.expect(actions.findById(5).?.checked and actions.findById(5).?.focused);
    try t.expectEqual(44, actions.findById(5).?.rect[3]);
    try t.expectEqual(toggle_caps, actions.findById(5).?.capabilities_mask);

    // Hidden by width, then reshown with its edit intact.
    _ = try state.activate(app, 4);
    for ([_]f32{ 390, 800 }) |w| {
        state.setViewportWidth(app, w);
        b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        _ = try drawWithScroll(app, &state, try viewport.ViewportMetrics.desktop(w, 2000, 1), &b, &actions, &scrolls);
        try t.expectEqual(w >= 600, actions.findById(4) != null);
    }
    try t.expect(!actions.findById(4).?.checked);
    try t.expectEqual(toggle_caps, actions.findById(4).?.capabilities_mask);
}

test "disclosure renders right and down chevrons beside the same wrapped label" {
    const t = std.testing;
    const foreground = 0x123456ff;
    const app: ui.App = .{
        .name = "Example",
        .show_name = false,
        .styles = &.{.{ .role = .disclosure, .style = .{ .foreground = foreground, .alignment = .end } }},
        .pages = &.{.{ .title = "Home", .path = "/", .children = &.{
            .{ .disclosure = .{ .id = 1, .summary = "More details about this item", .children = &.{} } },
        } }},
    };
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    var buf: [256]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    for ([_]bool{ false, true }) |open| {
        if (open) _ = try state.activate(app, 1);
        var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
        try draw(app, &state, try viewport.ViewportMetrics.desktop(150, 600, 1), &b, &actions);
        var steps: [5]Rect = undefined;
        var count: usize = 0;
        var label_left: f32 = 150;
        for (b.slice()) |inst| {
            if (!std.mem.eql(f32, &inst.fill_rgba, &rgba(foreground))) continue;
            if (inst.kind == @backingInt(@import("instance.zig").Kind.rect)) {
                try t.expect(count < steps.len);
                try t.expectEqual(0, inst.node_id);
                steps[count] = inst.rect;
                count += 1;
            } else label_left = @min(label_left, inst.clip_rect[0]);
        }
        try t.expectEqual(steps.len, count);
        try t.expect(label_left < 150);
        for (steps) |r| try t.expect(r[2] > 0 and r[3] > 0 and r[0] + r[2] <= label_left);
        const axis: usize = if (open) 1 else 0;
        try t.expect(steps[2][axis] > steps[0][axis]);
        try t.expectEqual(steps[0][axis], steps[4][axis]);
        try t.expect(steps[0][1 - axis] < steps[4][1 - axis]);
    }
}

test "identified disclosures publish a summary toggle and only open children" {
    const t = std.testing;
    const ga = try t.allocator.create(atlas.GlyphAtlas);
    defer t.allocator.destroy(ga);
    ga.initInPlace();
    const app: ui.App = .{ .name = "Disclose", .show_name = false, .styles = &.{.{ .role = .app, .style = .{ .padding = 0 } }}, .pages = &.{.{ .title = "Main", .path = "/", .children = &.{
        links(20),
        .{ .form = .{ .action = "/save", .children = &.{
            .{ .disclosure = .{ .id = 1, .summary = "More", .children = &.{
                .{ .link = .{ .id = 2, .label = "Inner", .path = "/" } },
                .{ .checkbox = .{ .id = 3, .name = "c", .label = "C" } },
                .{ .disclosure = .{ .id = 5, .summary = "Nested", .open = true, .children = &.{.{ .link = .{ .id = 6, .label = "Deep", .path = "/" } }} } },
            } } },
            .{ .disclosure = .{ .summary = "Legacy", .children = &.{.{ .link = .{ .id = 4, .label = "Old", .path = "/" } }} } },
        } } },
    } }} };
    try ui.validate(app);
    var buf: [1024]@import("instance.zig").Instance = undefined;
    var actions = a11y.ActionSurface.init(1);
    var scrolls: ScrollState = .{};
    var inbox: a11y.ActionInbox(8) = .{};
    var state: ui.State = .{ .focus = 1 };
    const vp = try viewport.ViewportMetrics.desktop(500, 240, 1);
    var b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    // Focus reveals the summary below the fold.
    const root = try drawWithScroll(app, &state, vp, &b, &actions, &scrolls);
    try t.expect(root.offset > 0);
    const summary = actions.findById(1).?.*;
    try t.expectEqualStrings("More", summary.labelSlice());
    try t.expectEqual(Item.DEFAULT_UI_TOGGLE_CAPS, summary.capabilities_mask);
    try t.expect(!summary.checked and summary.focused);
    try t.expectEqual(44, summary.rect[3]);
    try t.expect(summary.rect[1] >= 0 and summary.rect[1] + 44 <= 240);
    for ([_]u32{ 2, 3, 5, 6 }) |id| try t.expect(actions.findById(id) == null);
    // The anonymous disclosure keeps its always-expanded legacy projection.
    try t.expect(actions.findById(4) != null);
    const closed = try t.allocator.dupe(@import("instance.zig").Instance, b.slice());
    defer t.allocator.free(closed);
    const generation = actions.generation;

    // An idle redraw replays the same frame and actions.
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithScroll(app, &state, vp, &b, &actions, &scrolls);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(closed), std.mem.sliceAsBytes(b.slice()));
    try t.expectEqual(generation, actions.generation);

    _ = try actions.invokeFocused(.keyboard, &inbox);
    while (inbox.popValidated(&actions)) |inv| _ = try state.activate(app, inv.action_id);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithScroll(app, &state, vp, &b, &actions, &scrolls);
    try t.expect(actions.findById(1).?.checked and actions.focused_action_id == 1);
    try t.expectEqual(summary.node_incarnation, actions.findById(1).?.node_incarnation);
    try t.expect(actions.generation != generation);
    // Children appear below the summary once scrolled into view.
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawScrolled(app, &state, try viewport.ViewportMetrics.desktop(500, 2000, 1), &b, &actions, 0);
    for ([_]u32{ 2, 3, 5, 6 }) |id| try t.expect(actions.findById(id).?.rect[1] > actions.findById(1).?.rect[1]);
    try t.expect(actions.findById(5).?.checked);

    // A queued action from an open child goes stale once the summary closes.
    _ = try actions.invokeById(2, .keyboard, &inbox);
    _ = try state.activate(app, 1);
    b = kit.DrawBuilder.init(&buf, &theme.LIGHT, ga);
    _ = try drawWithScroll(app, &state, vp, &b, &actions, &scrolls);
    try t.expect(inbox.popValidated(&actions) == null);
    try t.expectError(error.UnknownControl, state.activate(app, 2));
    try t.expect(!actions.findById(1).?.checked and actions.findById(2) == null);
    // Toggled twice, the frame is the original one again.
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(closed), std.mem.sliceAsBytes(b.slice()));
}

test "canvas draws an embed as a link and leaves no room for an action" {
    const t = std.testing;
    const alloc = t.allocator;
    const ga = try alloc.create(atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.initInPlace();
    const buf = try alloc.alloc(@import("instance.zig").Instance, 1024);
    defer alloc.free(buf);
    var actions = a11y.ActionSurface.init(1);
    var state: ui.State = .{};
    const embed: ui.Node = ui.styled(.{ .min_height = 600 }, .{ .embed = .{ .id = 2, .src = "/signal", .title = "Signal" } });
    const action: ui.Node = .{ .action = .{ .id = 1, .label = "Lock", .does = .{ .pointer_lock = .{ .embed = 2 } } } };
    var tops: [2]f32 = undefined;
    for ([_][]const ui.Node{ &.{embed}, &.{ action, embed } }, &tops) |children, *top| {
        const page = [_]ui.Page{.{ .path = "/", .title = "Station", .children = children }};
        var b = kit.DrawBuilder.init(buf, &theme.DARK, ga);
        try draw(.{ .name = "Station", .pages = &page }, &state, try viewport.ViewportMetrics.desktop(800, 600, 1), &b, &actions);
        try t.expectEqual(1, actions.count);
        const link = actions.findById(2).?;
        try t.expectEqual(Item.DEFAULT_UI_LINK_CAPS, link.capabilities_mask);
        try t.expect(link.rect[3] < 60);
        top.* = link.rect[1];
    }
    try t.expectEqual(tops[0], tops[1]);
}

test "canvas names a video, draws code and omits copy and toggle" {
    const t = std.testing;
    const alloc = t.allocator;
    const ga = try alloc.create(atlas.GlyphAtlas);
    defer alloc.destroy(ga);
    ga.initInPlace();
    const buf = try alloc.alloc(@import("instance.zig").Instance, 1024);
    defer alloc.free(buf);
    var actions = a11y.ActionSurface.init(1);
    // The link below moves with the height that each node takes.
    const link: ui.Node = .{ .link = .{ .id = 9, .label = "Next", .path = "/" } };
    const box: ui.Node = .{ .disclosure = .{ .id = 3, .summary = "More", .overlay = true, .children = &.{.{ .link = .{ .id = 4, .label = "Inner", .path = "/" } }} } };
    const copy: ui.Node = .{ .action = .{ .id = 1, .label = "Copy", .does = .{ .copy = .{ .text = "a" } } } };
    const toggle: ui.Node = .{ .action = .{ .id = 2, .label = "More", .does = .{ .toggle = .{ .disclosure = 3 } } } };
    var tops: [6]f32 = undefined;
    for ([_][]const ui.Node{
        &.{ box, link },
        &.{ copy, toggle, box, link },
        &.{ box, .{ .code = .{ .text = "a" } }, link },
        &.{ box, .{ .code = .{ .text = "a\nb\nc" } }, link },
        &.{ box, .{ .video = .{ .src = "/a.mp4", .label = "Tour" } }, link },
        &.{ box, .{ .row = &.{ .{ .video = .{ .src = "/a.mp4", .label = "Tour", .caption = "Long" } }, .{ .code = .{ .text = "a\nbb" } } } }, link },
    }, &tops) |children, *top| {
        var state: ui.State = .{};
        const page = [_]ui.Page{.{ .path = "/", .title = "Media", .children = children }};
        const app: ui.App = .{ .name = "Media", .pages = &page };
        var b = kit.DrawBuilder.init(buf, &theme.DARK, ga);
        const size = try viewport.ViewportMetrics.desktop(800, 600, 1);
        try draw(app, &state, size, &b, &actions);
        try t.expectEqual(2, actions.count);
        top.* = actions.findById(9).?.rect[1];
        // The summary opens the box in place.
        _ = try state.activate(app, 3);
        b = kit.DrawBuilder.init(buf, &theme.DARK, ga);
        try draw(app, &state, size, &b, &actions);
        try t.expect(actions.findById(4) != null);
    }
    try t.expectEqual(tops[0], tops[1]);
    try t.expect(tops[2] > tops[0] and tops[3] > tops[2] + 20);
    try t.expect(tops[4] > tops[0] and tops[5] > tops[4]);
}
