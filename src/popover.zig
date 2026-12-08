const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");
const spring = @import("spring.zig");
const mobile = @import("mobile.zig");

pub const AnchorPlacement = enum(u8) {
    top_start,
    top_center,
    top_end,
    bottom_start,
    bottom_center,
    bottom_end,
    left_start,
    left_center,
    left_end,
    right_start,
    right_center,
    right_end,

    pub fn flipped(self: AnchorPlacement) AnchorPlacement {
        return switch (self) {
            .top_start => .bottom_start,
            .top_center => .bottom_center,
            .top_end => .bottom_end,
            .bottom_start => .top_start,
            .bottom_center => .top_center,
            .bottom_end => .top_end,
            .left_start => .right_start,
            .left_center => .right_center,
            .left_end => .right_end,
            .right_start => .left_start,
            .right_center => .left_center,
            .right_end => .left_end,
        };
    }

    pub fn isVertical(self: AnchorPlacement) bool {
        return switch (self) {
            .top_start, .top_center, .top_end, .bottom_start, .bottom_center, .bottom_end => true,
            .left_start, .left_center, .left_end, .right_start, .right_center, .right_end => false,
        };
    }
};

pub const AnchorFlipPolicy = enum(u8) {
    flip_and_clamp,
    flip_only,
    clamp_only,
    none,
};

pub const AnchorBounds = struct {
    viewport_w: f32,
    viewport_h: f32,
    /// [top, right, bottom, left] safe-area insets matching `ui_verifier.MotionPolicy.safe_area`.
    safe_area: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },
    margin: f32 = 8.0,

    pub fn fromSafeAreaInsets(
        viewport_w: f32,
        viewport_h: f32,
        insets: mobile.SafeAreaInsets,
        margin: f32,
    ) AnchorBounds {
        return .{
            .viewport_w = viewport_w,
            .viewport_h = viewport_h,
            .safe_area = .{ insets.top, insets.right, insets.bottom, insets.left },
            .margin = margin,
        };
    }

    /// Returns the usable `[min_x, min_y, max_w, max_h]` box inside viewport, safe-area insets, and margin.
    pub fn safeRect(self: AnchorBounds) [4]f32 {
        const vw = if (std.math.isFinite(self.viewport_w) and self.viewport_w > 0.0) self.viewport_w else 0.0;
        const vh = if (std.math.isFinite(self.viewport_h) and self.viewport_h > 0.0) self.viewport_h else 0.0;
        const m = if (std.math.isFinite(self.margin) and self.margin > 0.0) self.margin else 0.0;
        const top = if (std.math.isFinite(self.safe_area[0]) and self.safe_area[0] > 0.0) self.safe_area[0] else 0.0;
        const right = if (std.math.isFinite(self.safe_area[1]) and self.safe_area[1] > 0.0) self.safe_area[1] else 0.0;
        const bottom = if (std.math.isFinite(self.safe_area[2]) and self.safe_area[2] > 0.0) self.safe_area[2] else 0.0;
        const left = if (std.math.isFinite(self.safe_area[3]) and self.safe_area[3] > 0.0) self.safe_area[3] else 0.0;

        const min_x = @min(vw, left + m);
        const min_y = @min(vh, top + m);
        const max_x = @max(min_x, vw - right - m);
        const max_y = @max(min_y, vh - bottom - m);
        return .{ min_x, min_y, max_x - min_x, max_y - min_y };
    }
};

pub const AnchoredOverlay = struct {
    rect: [4]f32,
    resolved_placement: AnchorPlacement,
    flipped_x: bool,
    flipped_y: bool,
    clamped_x: bool,
    clamped_y: bool,
    fits_safe_bounds: bool,
};

fn rawAnchoredPosition(
    anchor_rect: [4]f32,
    overlay_w: f32,
    overlay_h: f32,
    placement: AnchorPlacement,
    gap: f32,
) [2]f32 {
    const ax = anchor_rect[0];
    const ay = anchor_rect[1];
    const aw = anchor_rect[2];
    const ah = anchor_rect[3];
    return switch (placement) {
        .top_start => .{ ax, ay - gap - overlay_h },
        .top_center => .{ ax + (aw - overlay_w) * 0.5, ay - gap - overlay_h },
        .top_end => .{ ax + aw - overlay_w, ay - gap - overlay_h },
        .bottom_start => .{ ax, ay + ah + gap },
        .bottom_center => .{ ax + (aw - overlay_w) * 0.5, ay + ah + gap },
        .bottom_end => .{ ax + aw - overlay_w, ay + ah + gap },
        .left_start => .{ ax - gap - overlay_w, ay },
        .left_center => .{ ax - gap - overlay_w, ay + (ah - overlay_h) * 0.5 },
        .left_end => .{ ax - gap - overlay_w, ay + ah - overlay_h },
        .right_start => .{ ax + aw + gap, ay },
        .right_center => .{ ax + aw + gap, ay + (ah - overlay_h) * 0.5 },
        .right_end => .{ ax + aw + gap, ay + ah - overlay_h },
    };
}

/// Deterministic, zero-allocation overflow-safe overlay positioning for tooltips,
/// popovers, and dropdowns. Flips across the anchor edge and/or clamps inside
/// `bounds.safeRect()` according to `flip_policy`.
pub fn anchored(
    anchor_rect: [4]f32,
    overlay_w: f32,
    overlay_h: f32,
    bounds: AnchorBounds,
    placement: AnchorPlacement,
    flip_policy: AnchorFlipPolicy,
    gap: f32,
) AnchoredOverlay {
    const safe = bounds.safeRect();
    const min_x = safe[0];
    const min_y = safe[1];
    const max_x = safe[0] + safe[2];
    const max_y = safe[1] + safe[3];

    const w = if (std.math.isFinite(overlay_w) and overlay_w > 0.0) overlay_w else 0.0;
    const h = if (std.math.isFinite(overlay_h) and overlay_h > 0.0) overlay_h else 0.0;
    const g = if (std.math.isFinite(gap) and gap >= 0.0) gap else 0.0;
    const clean_anchor: [4]f32 = .{
        if (std.math.isFinite(anchor_rect[0])) anchor_rect[0] else min_x,
        if (std.math.isFinite(anchor_rect[1])) anchor_rect[1] else min_y,
        if (std.math.isFinite(anchor_rect[2]) and anchor_rect[2] >= 0.0) anchor_rect[2] else 0.0,
        if (std.math.isFinite(anchor_rect[3]) and anchor_rect[3] >= 0.0) anchor_rect[3] else 0.0,
    };

    var resolved = placement;
    var pos = rawAnchoredPosition(clean_anchor, w, h, resolved, g);
    var flipped_x = false;
    var flipped_y = false;

    if (flip_policy == .flip_and_clamp or flip_policy == .flip_only) {
        if (placement.isVertical()) {
            const overflows_top = pos[1] < min_y;
            const overflows_bottom = pos[1] + h > max_y;
            if (overflows_top or overflows_bottom) {
                const alt = placement.flipped();
                const alt_pos = rawAnchoredPosition(clean_anchor, w, h, alt, g);
                const cur_overflow = @max(0.0, min_y - pos[1]) + @max(0.0, (pos[1] + h) - max_y);
                const alt_overflow = @max(0.0, min_y - alt_pos[1]) + @max(0.0, (alt_pos[1] + h) - max_y);
                if (alt_overflow < cur_overflow) {
                    resolved = alt;
                    pos = alt_pos;
                    flipped_y = true;
                }
            }
        } else {
            const overflows_left = pos[0] < min_x;
            const overflows_right = pos[0] + w > max_x;
            if (overflows_left or overflows_right) {
                const alt = placement.flipped();
                const alt_pos = rawAnchoredPosition(clean_anchor, w, h, alt, g);
                const cur_overflow = @max(0.0, min_x - pos[0]) + @max(0.0, (pos[0] + w) - max_x);
                const alt_overflow = @max(0.0, min_x - alt_pos[0]) + @max(0.0, (alt_pos[0] + w) - max_x);
                if (alt_overflow < cur_overflow) {
                    resolved = alt;
                    pos = alt_pos;
                    flipped_x = true;
                }
            }
        }
    }

    var clamped_x = false;
    var clamped_y = false;
    if (flip_policy == .flip_and_clamp or flip_policy == .clamp_only) {
        if (pos[0] + w > max_x) {
            pos[0] = @max(min_x, max_x - w);
            clamped_x = true;
        }
        if (pos[0] < min_x) {
            pos[0] = min_x;
            clamped_x = true;
        }
        if (pos[1] + h > max_y) {
            pos[1] = @max(min_y, max_y - h);
            clamped_y = true;
        }
        if (pos[1] < min_y) {
            pos[1] = min_y;
            clamped_y = true;
        }
    }

    const eps_x = @max(@as(f32, 1e-4), @max(@abs(min_x), @abs(max_x)) * 1e-6);
    const eps_y = @max(@as(f32, 1e-4), @max(@abs(min_y), @abs(max_y)) * 1e-6);
    const fits = pos[0] >= min_x - eps_x and
        pos[1] >= min_y - eps_y and
        pos[0] + w <= max_x + eps_x and
        pos[1] + h <= max_y + eps_y;

    return .{
        .rect = .{ pos[0], pos[1], w, h },
        .resolved_placement = resolved,
        .flipped_x = flipped_x,
        .flipped_y = flipped_y,
        .clamped_x = clamped_x,
        .clamped_y = clamped_y,
        .fits_safe_bounds = fits,
    };
}

pub const MAX_POPOVER_ITEMS: u32 = 16;

pub const PopoverPlacement = enum(u8) {
    bottom_start,
    top_start,
    right_start,
    left_start,
};

pub const MenuItem = struct {
    id: u32 = 0,
    label: [32]u8 = @splat(0),
    label_len: u8 = 0,
    shortcut: [12]u8 = @splat(0),
    shortcut_len: u8 = 0,
    danger: bool = false,
    separator_after: bool = false,

    pub fn init(id: u32, label_str: []const u8, shortcut_str: []const u8, danger: bool, separator_after: bool) MenuItem {
        var m: MenuItem = .{
            .id = id,
            .danger = danger,
            .separator_after = separator_after,
        };
        const ll: u8 = @intCast(@min(label_str.len, m.label.len));
        @memcpy(m.label[0..ll], label_str[0..ll]);
        m.label_len = ll;

        const sl: u8 = @intCast(@min(shortcut_str.len, m.shortcut.len));
        @memcpy(m.shortcut[0..sl], shortcut_str[0..sl]);
        m.shortcut_len = sl;
        return m;
    }

    pub fn labelSlice(self: *const MenuItem) []const u8 {
        return self.label[0..self.label_len];
    }

    pub fn shortcutSlice(self: *const MenuItem) []const u8 {
        return self.shortcut[0..self.shortcut_len];
    }
};

pub const SolvedPopover = struct {
    rect: [4]f32,
    flipped_x: bool,
    flipped_y: bool,
};

/// Static-capacity anchor-positioned popover and context menu engine.
/// Automatically flips placement across anchor edges when near viewport bounds
/// and clamps to a safe viewport margin. Zero recursion, zero heap allocations.
pub const PopoverMenu = struct {
    items: [MAX_POPOVER_ITEMS]MenuItem = @splat(.{}),
    item_count: u32 = 0,
    hovered_index: ?u32 = null,
    open_spring: spring.SpringTrack = .{},
    is_open: bool = false,

    pub fn reset(self: *PopoverMenu) void {
        self.item_count = 0;
        self.hovered_index = null;
        self.open_spring = spring.SpringTrack.initSettled(0.0, .SNAPPY);
        self.is_open = false;
    }

    pub fn addItem(self: *PopoverMenu, item: MenuItem) error{MenuFull}!void {
        if (self.item_count >= MAX_POPOVER_ITEMS) return error.MenuFull;
        self.items[self.item_count] = item;
        self.item_count += 1;
    }

    pub fn open(self: *PopoverMenu) void {
        self.is_open = true;
        self.open_spring.retarget(1.0, .SNAPPY);
    }

    pub fn close(self: *PopoverMenu) void {
        self.is_open = false;
        self.open_spring.retarget(0.0, .SNAPPY);
    }

    pub fn step(self: *PopoverMenu, dt_s: f32) void {
        const dt_ns: u64 = @intFromFloat(@round(dt_s * 1_000_000_000.0));
        _ = self.open_spring.step(dt_ns);
    }

    pub fn intrinsicSize(self: *const PopoverMenu, width: f32) [2]f32 {
        assert(width >= 100.0);
        var h: f32 = 16.0; // Top + bottom padding
        var i: u32 = 0;
        while (i < self.item_count) : (i += 1) {
            h += 30.0;
            if (self.items[i].separator_after) h += 8.0;
        }
        return .{ width, h };
    }

    pub fn solveAnchor(
        anchor_rect: [4]f32,
        menu_w: f32,
        menu_h: f32,
        viewport_w: f32,
        viewport_h: f32,
        preferred: PopoverPlacement,
        gap: f32,
    ) SolvedPopover {
        assert(menu_w > 0.0 and menu_h > 0.0);
        const margin: f32 = 10.0;
        var x: f32 = anchor_rect[0];
        var y: f32 = anchor_rect[1];
        var flipped_x = false;
        var flipped_y = false;

        switch (preferred) {
            .bottom_start => {
                x = anchor_rect[0];
                y = anchor_rect[1] + anchor_rect[3] + gap;
                if (y + menu_h > viewport_h - margin and anchor_rect[1] - gap - menu_h >= margin) {
                    y = anchor_rect[1] - gap - menu_h;
                    flipped_y = true;
                }
            },
            .top_start => {
                x = anchor_rect[0];
                y = anchor_rect[1] - gap - menu_h;
                if (y < margin and anchor_rect[1] + anchor_rect[3] + gap + menu_h <= viewport_h - margin) {
                    y = anchor_rect[1] + anchor_rect[3] + gap;
                    flipped_y = true;
                }
            },
            .right_start => {
                x = anchor_rect[0] + anchor_rect[2] + gap;
                y = anchor_rect[1];
                if (x + menu_w > viewport_w - margin and anchor_rect[0] - gap - menu_w >= margin) {
                    x = anchor_rect[0] - gap - menu_w;
                    flipped_x = true;
                }
            },
            .left_start => {
                x = anchor_rect[0] - gap - menu_w;
                y = anchor_rect[1];
                if (x < margin and anchor_rect[0] + anchor_rect[2] + gap + menu_w <= viewport_w - margin) {
                    x = anchor_rect[0] + anchor_rect[2] + gap;
                    flipped_x = true;
                }
            },
        }

        if (x + menu_w > viewport_w - margin) {
            x = @max(margin, viewport_w - margin - menu_w);
            flipped_x = true;
        }
        if (x < margin) x = margin;
        if (y + menu_h > viewport_h - margin) {
            y = @max(margin, viewport_h - margin - menu_h);
            flipped_y = true;
        }
        if (y < margin) y = margin;

        return .{
            .rect = .{ x, y, menu_w, menu_h },
            .flipped_x = flipped_x,
            .flipped_y = flipped_y,
        };
    }

    pub fn emit(
        self: *const PopoverMenu,
        ui: *kit.DrawBuilder,
        ga: *atlas_mod.GlyphAtlas,
        solved: SolvedPopover,
    ) !void {
        _ = ga;
        const r = solved.rect;
        try ui.push(.{
            .rect = r,
            .radii = .{ 14, 14, 14, 14 },
            .fill_rgba = .{ 0.06, 0.09, 0.17, 0.90 },
            .border_rgba = .{ 0.45, 0.78, 0.98, 0.75 },
            .shadow_rgba = .{ 0.0, 0.0, 0.0, 0.78 },
            .border_width = 1.4,
            .shadow_blur = 20.0,
            .shadow_offset_y = 6.0,
            .kind = @backingInt(instance.Kind.backdrop_blur),
            .flags = instance.Instance.FLAG_SPECULAR_RIM,
        });

        var cy: f32 = r[1] + 8.0;
        var i: u32 = 0;
        while (i < self.item_count) : (i += 1) {
            const it = &self.items[i];
            const is_hov = if (self.hovered_index) |hi| (hi == i) else false;
            if (is_hov) {
                const h_col: theme.Color = if (it.danger)
                    .{ 0.55, 0.14, 0.28, 0.85 }
                else
                    .{ 0.12, 0.25, 0.52, 0.85 };
                const b_col: theme.Color = if (it.danger)
                    .{ 0.96, 0.45, 0.71, 0.85 }
                else
                    .{ 0.22, 0.74, 0.97, 0.85 };
                try ui.push(.{
                    .rect = .{ r[0] + 8.0, cy, r[2] - 16.0, 28.0 },
                    .radii = .{ 8, 8, 8, 8 },
                    .fill_rgba = h_col,
                    .border_rgba = b_col,
                    .border_width = 1.0,
                });
            }

            const t_col: theme.Color = if (it.danger)
                .{ 0.98, 0.55, 0.75, 1.0 }
            else if (is_hov)
                .{ 1.0, 1.0, 1.0, 1.0 }
            else
                .{ 0.86, 0.90, 0.96, 1.0 };

            try ui.emitText(it.labelSlice(), r[0] + 18.0, cy + 8.0, 11, t_col, null);
            const sc = it.shortcutSlice();
            if (sc.len > 0) {
                const sc_w = atlas_mod.GlyphAtlas.measureWidth(sc, 10);
                try ui.emitText(sc, r[0] + r[2] - 18.0 - sc_w, cy + 9.0, 10, .{ 0.55, 0.65, 0.78, 1.0 }, null);
            }
            cy += 30.0;

            if (it.separator_after) {
                try ui.push(.{
                    .rect = .{ r[0] + 12.0, cy + 3.0, r[2] - 24.0, 1.0 },
                    .fill_rgba = .{ 1.0, 1.0, 1.0, 0.12 },
                });
                cy += 8.0;
            }
        }
    }
};

test "popover menu flips above anchor when near bottom viewport edge" {
    var pm: PopoverMenu = .{};
    pm.reset();
    try pm.addItem(MenuItem.init(1, "INSPECT NODE", "CTRL+I", false, false));
    try pm.addItem(MenuItem.init(2, "COPY 128B RECORD", "CTRL+C", false, true));
    try pm.addItem(MenuItem.init(3, "DELETE SUBTREE", "DEL", true, false));
    pm.open();
    pm.step(0.1);

    const sz = pm.intrinsicSize(220.0);
    // Anchor near bottom of 960x540 viewport -> bottom_start should flip upward.
    const solved = PopoverMenu.solveAnchor(.{ 780.0, 460.0, 120.0, 32.0 }, sz[0], sz[1], 960.0, 540.0, .bottom_start, 6.0);
    try std.testing.expect(solved.flipped_y);
    try std.testing.expect(solved.flipped_x);
    try std.testing.expect(solved.rect[0] + solved.rect[2] <= 950.0);
    try std.testing.expect(solved.rect[1] < 460.0);
}

test "PopoverMenu.emit respects DrawBuilder.initTruncating without returning InstanceBufferFull" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.initInPlace();

    var pm: PopoverMenu = .{};
    pm.reset();
    try pm.addItem(MenuItem.init(1, "COPY", "CTRL+C", false, false));
    try pm.addItem(MenuItem.init(2, "PASTE", "CTRL+V", false, false));
    pm.open();
    pm.step(0.1);

    var tiny_buf: [2]instance.Instance = @splat(.{});
    var ui = kit.DrawBuilder.initTruncating(&tiny_buf, theme.resolve(true), ga);
    try pm.emit(&ui, ga, .{ .rect = .{ 40, 40, 180, 96 }, .flipped_x = false, .flipped_y = false });
    try std.testing.expectEqual(@as(u32, 2), ui.len);
    try std.testing.expect(ui.truncated);
    try std.testing.expect(ui.dropped_instances > 0);
}

test "anchored() flips and clamps across safe-area insets and matches ui_verifier bounds" {
    const ui_verifier = @import("ui_verifier.zig");
    const bounds = AnchorBounds.fromSafeAreaInsets(
        390.0,
        844.0,
        .{ .top = 59.0, .right = 0.0, .bottom = 34.0, .left = 0.0 },
        8.0,
    );

    // Near bottom-right safe edge: bottom_start should flip upward to top_start and clamp X inside right margin.
    const bottom_right = anchored(.{ 310.0, 760.0, 64.0, 32.0 }, 160.0, 96.0, bounds, .bottom_start, .flip_and_clamp, 6.0);
    try std.testing.expect(bottom_right.flipped_y);
    try std.testing.expect(bottom_right.clamped_x);
    try std.testing.expectEqual(AnchorPlacement.top_start, bottom_right.resolved_placement);
    try std.testing.expect(bottom_right.fits_safe_bounds);
    try std.testing.expect(bottom_right.rect[0] + bottom_right.rect[2] <= 382.0);
    try std.testing.expect(bottom_right.rect[1] >= 67.0);

    // Near top safe notch: top_center should flip downward to bottom_center.
    const top_notch = anchored(.{ 160.0, 70.0, 70.0, 28.0 }, 140.0, 64.0, bounds, .top_center, .flip_and_clamp, 6.0);
    try std.testing.expect(top_notch.flipped_y);
    try std.testing.expectEqual(AnchorPlacement.bottom_center, top_notch.resolved_placement);
    try std.testing.expect(top_notch.fits_safe_bounds);

    // Near right edge: right_center flips to left_center.
    const right_edge = anchored(.{ 320.0, 400.0, 50.0, 32.0 }, 120.0, 48.0, bounds, .right_center, .flip_and_clamp, 8.0);
    try std.testing.expect(right_edge.flipped_x);
    try std.testing.expectEqual(AnchorPlacement.left_center, right_edge.resolved_placement);
    try std.testing.expect(right_edge.fits_safe_bounds);

    // clamp_only never flips, only clamps.
    const clamped = anchored(.{ 310.0, 760.0, 64.0, 32.0 }, 160.0, 96.0, bounds, .bottom_start, .clamp_only, 6.0);
    try std.testing.expect(!clamped.flipped_y);
    try std.testing.expect(clamped.clamped_y);
    try std.testing.expect(clamped.fits_safe_bounds);

    // Oversized overlay reports fits_safe_bounds = false cleanly.
    const oversized = anchored(.{ 20.0, 100.0, 40.0, 24.0 }, 500.0, 900.0, bounds, .bottom_start, .flip_and_clamp, 4.0);
    try std.testing.expect(!oversized.fits_safe_bounds);

    // Large 4K coordinate scale clamping must account for f32 rounding in fits_safe_bounds.
    const bounds_4k: AnchorBounds = .{ .viewport_w = 3840.0, .viewport_h = 2160.0, .margin = 8.2 };
    const clamped_4k = anchored(.{ 3700.0, 100.0, 20.0, 20.0 }, 512.1, 100.0, bounds_4k, .bottom_start, .flip_and_clamp, 6.0);
    try std.testing.expect(clamped_4k.clamped_x);
    try std.testing.expect(clamped_4k.fits_safe_bounds);

    // Verify all fitted overlays pass ui_verifier safe-area enforcement with 0 violations.
    const OverlayScene = struct {
        buf: [3]instance.Instance,
        pub fn renderFrame(self: *@This(), _: u32) !ui_verifier.MotionFrame {
            return .{
                .instances = self.buf[0..3],
                .tracked_node_id = 1,
                .is_animating = false,
            };
        }
    };
    var scene: OverlayScene = .{
        .buf = .{
            .{ .rect = bottom_right.rect, .fill_rgba = .{ 0.12, 0.18, 0.30, 1.0 }, .node_id = 1 },
            .{ .rect = top_notch.rect, .fill_rgba = .{ 0.12, 0.18, 0.30, 1.0 }, .node_id = 2 },
            .{ .rect = right_edge.rect, .fill_rgba = .{ 0.12, 0.18, 0.30, 1.0 }, .node_id = 3 },
        },
    };
    const rep = try ui_verifier.verifyMotionSequence(&scene, 1, 390.0, 844.0, .{ 0.04, 0.06, 0.11, 1.0 }, .{
        .min_aa_ratio = 1.0,
        .safe_area = bounds.safe_area,
        .density = .{ .min_glyphs = 0, .max_empty_area_ratio = 1.0 },
    });
    try std.testing.expectEqual(@as(u32, 0), rep.safe_area_violations);
}
