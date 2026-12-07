const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");
const spring = @import("spring.zig");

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
