const std = @import("std");
const assert = std.debug.assert;

pub const max_dimension: u32 = 8192;
pub const min_scale_factor: f32 = 0.5;
pub const max_scale_factor: f32 = 4;

pub const SafeAreaInsets = extern struct {
    top: f32 = 0,
    right: f32 = 0,
    bottom: f32 = 0,
    left: f32 = 0,

    pub fn isValid(self: SafeAreaInsets) bool {
        inline for (.{ self.top, self.right, self.bottom, self.left }) |v| {
            if (!std.math.isFinite(v) or v < 0) return false;
        }
        return true;
    }
};

pub const SizeClass = enum(u8) {
    compact,
    medium,
    expanded,

    pub fn fromWidth(dp: f32) SizeClass {
        return if (dp < 600) .compact else if (dp < 840) .medium else .expanded;
    }

    pub fn fromHeight(dp: f32) SizeClass {
        return if (dp < 480) .compact else if (dp < 900) .medium else .expanded;
    }
};

pub const FoldPosture = enum(u8) { flat, book, tabletop, _ };
const Rect = [4]f32;

/// Logical dp snapshot. Only the renderer uses scale_factor. Use zero for a
/// hidden keyboard and a zero hinge_rect for flat displays.
pub const ViewportMetrics = extern struct {
    width_dp: f32,
    height_dp: f32,
    scale_factor: f32 = 1,
    font_scale: f32 = 1,
    safe_area: SafeAreaInsets = .{},
    keyboard_inset: f32 = 0,
    hinge_rect: Rect = @splat(0),
    fold_posture: FoldPosture = .flat,
    _reserved: [11]u8 = @splat(0),

    pub const Error = error{ InvalidViewport, InvalidScale, InvalidInsets, InvalidHinge };

    pub fn desktop(width_dp: f32, height_dp: f32, scale_factor: f32) Error!ViewportMetrics {
        const vp: ViewportMetrics = .{ .width_dp = width_dp, .height_dp = height_dp, .scale_factor = scale_factor };
        try vp.validate();
        return vp;
    }

    pub fn validate(self: ViewportMetrics) Error!void {
        _ = try self.usableRect();
    }

    fn secondPaneOrigin(self: ViewportMetrics, axis: usize) f32 {
        const end = @as(f64, self.hinge_rect[axis]) + self.hinge_rect[axis + 2];
        const rounded: f32 = @floatCast(end);
        return if (rounded < end) std.math.nextAfter(f32, rounded, std.math.inf(f32)) else rounded;
    }

    // When the keyboard hides the lower pane, reserve the remaining
    // hinge strip too. Unsplit callers must stop at the same edge.
    fn upperPaneOnly(self: ViewportMetrics) bool {
        const s = self.safe_area;
        if (self.fold_posture != .tabletop or self.keyboard_inset <= 0 or self.keyboard_inset < s.bottom) return false;
        const h = self.hinge_rect;
        const keyboard_top = @as(f64, self.height_dp) - self.keyboard_inset;
        const lower = self.secondPaneOrigin(1);
        return h[1] > s.top and keyboard_top >= h[1] and keyboard_top <= lower and
            @as(f64, h[0]) + h[2] > s.left and h[0] < @as(f64, self.width_dp) - s.right;
    }

    /// Also supports transient mobile states where a resize consumes all content.
    pub fn clampedRect(self: ViewportMetrics) Rect {
        const s = self.safe_area;
        const bottom = if (self.keyboard_inset > s.bottom) self.keyboard_inset else s.bottom;
        const w = self.width_dp - s.left - s.right;
        const h = if (self.upperPaneOnly()) self.hinge_rect[1] - s.top else self.height_dp - s.top - bottom;
        return .{ s.left, s.top, if (w > 0) w else 0, if (h > 0) h else 0 };
    }

    /// [x, y, width, height] after insets, before any hinge split.
    /// A tabletop keyboard covering the lower pane also reserves the hinge.
    pub fn usableRect(self: ViewportMetrics) Error!Rect {
        const u = try self.bounds();
        _ = try self.split(u);
        return u;
    }

    fn bounds(self: ViewportMetrics) Error!Rect {
        inline for (.{ self.width_dp, self.height_dp }) |d| {
            if (!(d > 0 and d <= max_dimension)) return error.InvalidViewport;
        }
        if (!(self.scale_factor >= min_scale_factor and self.scale_factor <= max_scale_factor and
            self.font_scale >= 0.75 and self.font_scale <= 2)) return error.InvalidScale;
        const s = self.safe_area;
        if (!s.isValid() or !(self.keyboard_inset >= 0 and self.keyboard_inset < self.height_dp) or
            @as(f64, s.left) + s.right >= self.width_dp or
            @as(f64, s.top) + @max(s.bottom, self.keyboard_inset) >= self.height_dp) return error.InvalidInsets;
        const u = self.clampedRect();
        if (u[2] <= 0 or u[3] <= 0) return error.InvalidInsets;
        return u;
    }

    /// A hinge hidden behind insets does not split content. A partial intersection
    /// reserves its entire strip so both rectangular panes stay clear of the fold.
    pub fn foldPanes(self: ViewportMetrics) Error!?[2]Rect {
        return self.split(try self.bounds());
    }

    fn split(self: ViewportMetrics, u: Rect) Error!?[2]Rect {
        const h = self.hinge_rect;
        const axis: usize = switch (self.fold_posture) {
            .flat => {
                for (h) |v| if (v != 0) return error.InvalidHinge;
                return null;
            },
            .book => 0,
            .tabletop => 1,
            _ => return error.InvalidHinge,
        };
        // Adding a rounded extent back to a fractional inset can turn
        // exact contact with a keyboard or safe edge into overlap.
        const far = [2]f64{
            @as(f64, self.width_dp) - self.safe_area.right,
            @as(f64, self.height_dp) - @max(self.keyboard_inset, self.safe_area.bottom),
        };
        var intersects = true;
        for ([_]f32{ self.width_dp, self.height_dp }, 0..) |limit, i| {
            const end = @as(f64, h[i]) + h[i + 2];
            if (!(h[i] >= 0 and h[i] + h[i + 2] > h[i] and end <= limit)) return error.InvalidHinge;
            if (end <= u[i] or h[i] >= far[i]) intersects = false;
        }
        if (!intersects or self.upperPaneOnly()) return null;

        var panes = [2]Rect{ u, u };
        panes[0][axis + 2] = h[axis] - u[axis];
        panes[1][axis] = self.secondPaneOrigin(axis);
        panes[1][axis + 2] = @floatCast(far[axis] - panes[1][axis]);
        if (panes[0][axis + 2] <= 0 or panes[1][axis + 2] <= 0) return error.InvalidHinge;
        return panes;
    }

    pub fn widthClass(self: ViewportMetrics) Error!SizeClass {
        return SizeClass.fromWidth((try self.usableRect())[2]);
    }

    pub fn heightClass(self: ViewportMetrics) Error!SizeClass {
        return SizeClass.fromHeight((try self.usableRect())[3]);
    }

    /// Apply dynamic type once, rounding to a logical font height in 8...96.
    pub fn scaleFontPx(self: ViewportMetrics, base_px: u16) Error!u16 {
        try self.validate();
        const px = @round(@as(f32, @floatFromInt(base_px)) * self.font_scale);
        return @intFromFloat(std.math.clamp(px, 8, 96));
    }
};

comptime {
    assert(@sizeOf(SafeAreaInsets) == 16);
    assert(@sizeOf(ViewportMetrics) == 64);
    assert(@offsetOf(ViewportMetrics, "width_dp") == 0);
    assert(@offsetOf(ViewportMetrics, "height_dp") == 4);
    assert(@offsetOf(ViewportMetrics, "scale_factor") == 8);
    assert(@offsetOf(ViewportMetrics, "font_scale") == 12);
    assert(@offsetOf(ViewportMetrics, "safe_area") == 16);
    assert(@offsetOf(ViewportMetrics, "keyboard_inset") == 32);
    assert(@offsetOf(ViewportMetrics, "hinge_rect") == 36);
    assert(@offsetOf(ViewportMetrics, "fold_posture") == 52);
    assert(@offsetOf(ViewportMetrics, "_reserved") == 53);
}

test "size classes use fractional logical bounds and font scaling ignores density" {
    var vp = try ViewportMetrics.desktop(840, 900, 4);
    try std.testing.expectEqual(.expanded, try vp.widthClass());
    try std.testing.expectEqual(.expanded, try vp.heightClass());
    vp.safe_area = .{ .left = 0.25, .top = 0.5 };
    try std.testing.expectEqual(.medium, try vp.widthClass());
    try std.testing.expectEqual(.medium, try vp.heightClass());
    vp.safe_area = .{ .left = 240, .top = 420 };
    try std.testing.expectEqual(.medium, try vp.widthClass());
    try std.testing.expectEqual(.medium, try vp.heightClass());
    vp.safe_area.right = 0.25;
    vp.keyboard_inset = 0.25;
    try std.testing.expectEqual(.compact, try vp.widthClass());
    try std.testing.expectEqual(.compact, try vp.heightClass());
    try std.testing.expectEqual(15, try vp.scaleFontPx(15));
    vp.font_scale = 1.5;
    try std.testing.expectEqual(23, try vp.scaleFontPx(15));
    vp.font_scale = 2;
    try std.testing.expectEqual(96, try vp.scaleFontPx(65535));
}

test "partial hinges reserve a strip only when they intersect usable content" {
    var vp: ViewportMetrics = .{
        .width_dp = 720.5,
        .height_dp = 800,
        .safe_area = .{ .top = 25, .left = 12.5, .right = 8 },
        .keyboard_inset = 300,
        .fold_posture = .book,
        .hinge_rect = .{ 350.25, 0, 20.25, 800 },
    };
    try std.testing.expectEqual([2]Rect{ .{ 12.5, 25, 337.75, 475 }, .{ 370.5, 25, 342, 475 } }, (try vp.foldPanes()).?);
    vp.fold_posture = .tabletop;
    vp.hinge_rect = .{ 0, 320.25, 400, 12.5 };
    try std.testing.expectEqual([2]Rect{ .{ 12.5, 25, 700, 295.25 }, .{ 12.5, 332.75, 700, 167.25 } }, (try vp.foldPanes()).?);
    vp.hinge_rect[1] = 500;
    try std.testing.expect(try vp.foldPanes() == null);
    vp.hinge_rect = .{ 0, 300, 12.5, 20 };
    try std.testing.expect(try vp.foldPanes() == null);
    vp.hinge_rect = .{ 0, 20, 100, 20 };
    try std.testing.expectError(error.InvalidHinge, vp.usableRect());
}

test "invalid geometry never reaches font conversion or pane arithmetic" {
    const base = try ViewportMetrics.desktop(640, 480, 1);
    for ([_]f32{ std.math.nan(f32), std.math.inf(f32), -1, std.math.floatMax(f32) }) |bad| {
        inline for (.{ "width_dp", "height_dp", "font_scale", "scale_factor", "keyboard_inset" }) |field| {
            var vp = base;
            @field(vp, field) = bad;
            try std.testing.expect(std.meta.isError(vp.scaleFontPx(14)));
        }
        inline for (.{ "left", "top", "right", "bottom" }) |field| {
            var vp = base;
            @field(vp.safe_area, field) = bad;
            try std.testing.expectError(error.InvalidInsets, vp.validate());
        }
        for (0..4) |i| {
            var vp = base;
            vp.fold_posture = .book;
            vp.hinge_rect = .{ 300, 0, 16, 480 };
            vp.hinge_rect[i] = bad;
            try std.testing.expectError(error.InvalidHinge, vp.validate());
        }
    }
    try std.testing.expectError(error.InvalidViewport, ViewportMetrics.desktop(0, 480, 1));
    try std.testing.expectError(error.InvalidViewport, ViewportMetrics.desktop(8192.5, 480, 1));
    try std.testing.expectError(error.InvalidScale, ViewportMetrics.desktop(640, 480, 0.49));
    var vp = base;
    vp.font_scale = 2.01;
    try std.testing.expectError(error.InvalidScale, vp.scaleFontPx(14));
    vp = base;
    vp.fold_posture = @fromBackingInt(@intCast(255));
    try std.testing.expectError(error.InvalidHinge, vp.validate());
    vp.fold_posture = .book;
    for ([_]Rect{ .{ 320, 0, 0, 480 }, .{ 630, 0, 16, 480 }, .{ 320, 0, 1e-20, 480 } }) |h| {
        vp.hinge_rect = h;
        try std.testing.expectError(error.InvalidHinge, vp.foldPanes());
    }
    vp.fold_posture = .flat;
    try std.testing.expectError(error.InvalidHinge, vp.validate());
}

test "fractional near insets do not extend content across the far edge" {
    var vp: ViewportMetrics = .{
        .width_dp = 800,
        .height_dp = 800,
        .safe_area = .{ .top = 20.1, .left = 20.1, .right = 336 },
        .keyboard_inset = 336,
        .fold_posture = .book,
    };
    for ([_]FoldPosture{ .book, .tabletop }) |posture| {
        vp.fold_posture = posture;
        vp.hinge_rect = .{ 350, 464, 20, 45 };
        try std.testing.expect(try vp.foldPanes() == null);
        vp.hinge_rect = .{ 464, 350, 45, 20 };
        try std.testing.expect(try vp.foldPanes() == null);
        vp.hinge_rect = .{ 350, 350, 20, 20 };
        const panes = (try vp.foldPanes()).?;
        try std.testing.expectEqual(94, panes[1][if (posture == .book) @as(usize, 2) else 3]);
    }
}

test "tabletop keyboard leaves only the upper pane when flush with or inside the hinge" {
    var vp: ViewportMetrics = .{
        .width_dp = 820,
        .height_dp = 900,
        .safe_area = .{ .top = 20.25, .left = 10 },
        .fold_posture = .tabletop,
        .hinge_rect = .{ 0, 438, 820, 24 },
    };
    vp.keyboard_inset = 437.75;
    try std.testing.expectEqual(0.25, (try vp.foldPanes()).?[1][3]);
    for ([_]f32{ 438, 450, 462 }) |inset| {
        vp.keyboard_inset = inset;
        try std.testing.expect(try vp.foldPanes() == null);
        try std.testing.expectEqual(Rect{ 10, 20.25, 810, 417.75 }, try vp.usableRect());
        try std.testing.expectEqual(try vp.usableRect(), vp.clampedRect());
    }
    vp.keyboard_inset = 463;
    try std.testing.expectEqual(416.75, (try vp.usableRect())[3]);
    vp.keyboard_inset = 450;
    vp.hinge_rect[2] = 10;
    try std.testing.expectEqual(429.75, (try vp.usableRect())[3]);
    vp.hinge_rect[2] = 821;
    try std.testing.expectError(error.InvalidHinge, vp.validate());
}

test "the second pane starts at the first representable coordinate beyond the hinge" {
    var vp = try ViewportMetrics.desktop(800, 800, 1);
    vp.hinge_rect = .{ 350, 350, 20.3, 20.3 };
    for ([_]FoldPosture{ .book, .tabletop }, 0..) |posture, axis| {
        vp.fold_posture = posture;
        const end = @as(f64, vp.hinge_rect[axis]) + vp.hinge_rect[axis + 2];
        const second = (try vp.foldPanes()).?[1];
        try std.testing.expect(second[axis] >= end);
        try std.testing.expect(std.math.nextAfter(f32, second[axis], 0) < end);
        try std.testing.expectEqual(800, second[axis] + second[axis + 2]);
    }
}
