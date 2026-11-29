const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");
const spring = @import("spring.zig");

pub const MAX_TOASTS: u32 = 8;

pub const Severity = enum(u8) {
    info,
    success,
    alert,

    pub fn color(self: Severity) theme.Color {
        return switch (self) {
            .info => .{ 0.22, 0.74, 0.97, 1.0 },
            .success => .{ 0.20, 0.83, 0.60, 1.0 },
            .alert => .{ 0.96, 0.45, 0.71, 1.0 },
        };
    }

    pub fn tag(self: Severity) []const u8 {
        return switch (self) {
            .info => "INFO",
            .success => "OK",
            .alert => "WARN",
        };
    }
};

pub const ToastItem = struct {
    alive: bool = false,
    id: u32 = 0,
    severity: Severity = .info,
    title: [36]u8 = @splat(0),
    title_len: u8 = 0,
    detail: [48]u8 = @splat(0),
    detail_len: u8 = 0,
    age_s: f32 = 0.0,
    ttl_s: f32 = 3.0,
    y_spring: spring.SpringTrack = .{},

    pub fn titleSlice(self: *const ToastItem) []const u8 {
        return self.title[0..self.title_len];
    }

    pub fn detailSlice(self: *const ToastItem) []const u8 {
        return self.detail[0..self.detail_len];
    }
};

/// Static-capacity spring-animated notification toast stack.
/// Newly pushed toasts spring smoothly into vertical slots and expire after `ttl_s`.
/// Zero recursion, zero heap allocations.
pub const ToastStack = struct {
    items: [MAX_TOASTS]ToastItem = @splat(.{}),
    active_count: u32 = 0,

    pub fn reset(self: *ToastStack) void {
        for (&self.items) |*it| it.* = .{};
        self.active_count = 0;
    }

    pub fn push(
        self: *ToastStack,
        id: u32,
        severity: Severity,
        title_str: []const u8,
        detail_str: []const u8,
        ttl_s: f32,
    ) error{ToastsFull}!void {
        assert(std.math.isFinite(ttl_s) and ttl_s > 0.0);
        if (self.active_count >= MAX_TOASTS) return error.ToastsFull;

        // Shift existing active toasts down one slot so newest toast is at slot 0.
        var i: u32 = self.active_count;
        while (i > 0) {
            self.items[i] = self.items[i - 1];
            const target_y = @as(f32, @floatFromInt(i)) * 66.0;
            self.items[i].y_spring.retarget(target_y, .SNAPPY);
            i -= 1;
        }

        var t: ToastItem = .{
            .alive = true,
            .id = id,
            .severity = severity,
            .age_s = 0.0,
            .ttl_s = ttl_s,
            .y_spring = spring.SpringTrack.initSettled(-40.0, .SNAPPY),
        };
        t.y_spring.retarget(0.0, .SNAPPY);

        const tl: u8 = @intCast(@min(title_str.len, t.title.len));
        @memcpy(t.title[0..tl], title_str[0..tl]);
        t.title_len = tl;

        const dl: u8 = @intCast(@min(detail_str.len, t.detail.len));
        @memcpy(t.detail[0..dl], detail_str[0..dl]);
        t.detail_len = dl;

        self.items[0] = t;
        self.active_count += 1;
    }

    pub fn step(self: *ToastStack, dt_s: f32) void {
        assert(std.math.isFinite(dt_s) and dt_s >= 0.0);
        const dt_ns: u64 = @intFromFloat(@round(dt_s * 1_000_000_000.0));
        var write_idx: u32 = 0;
        var read_idx: u32 = 0;
        while (read_idx < self.active_count) : (read_idx += 1) {
            var it = self.items[read_idx];
            it.age_s += dt_s;
            if (it.age_s >= it.ttl_s) continue;
            const slot_y = @as(f32, @floatFromInt(write_idx)) * 66.0;
            if (@abs(it.y_spring.target - slot_y) > 0.5) {
                it.y_spring.retarget(slot_y, .SNAPPY);
            }
            _ = it.y_spring.step(dt_ns);
            self.items[write_idx] = it;
            write_idx += 1;
        }
        self.active_count = write_idx;
    }

    pub fn emit(
        self: *const ToastStack,
        ui: *kit.DrawBuilder,
        ga: *atlas_mod.GlyphAtlas,
        anchor_x: f32,
        anchor_y: f32,
        toast_w: f32,
    ) !void {
        var i: u32 = 0;
        while (i < self.active_count) : (i += 1) {
            const it = &self.items[i];
            const ty = anchor_y + it.y_spring.value;
            const accent = it.severity.color();
            const life_rem = std.math.clamp(1.0 - (it.age_s / it.ttl_s), 0.0, 1.0);

            try ui.push(.{
                .rect = .{ anchor_x, ty, toast_w, 56.0 },
                .radii = .{ 12, 12, 12, 12 },
                .fill_rgba = .{ 0.06, 0.09, 0.17, 0.88 },
                .border_rgba = .{ accent[0], accent[1], accent[2], 0.78 },
                .shadow_rgba = .{ 0.0, 0.0, 0.0, 0.65 },
                .border_width = 1.4,
                .shadow_blur = 14.0,
                .shadow_offset_y = 4.0,
                .kind = @intFromEnum(instance.Kind.backdrop_blur),
                .flags = instance.Instance.FLAG_SPECULAR_RIM,
            });

            // Left severity pill bar.
            try ui.push(.{
                .rect = .{ anchor_x + 8.0, ty + 10.0, 4.0, 36.0 },
                .radii = .{ 2, 2, 2, 2 },
                .fill_rgba = accent,
            });

            try ga.emitText(ui.buf, &ui.len, it.titleSlice(), anchor_x + 20.0, ty + 11.0, 11, .{ 0.96, 0.98, 1.0, 1.0 }, null);
            try ga.emitText(ui.buf, &ui.len, it.detailSlice(), anchor_x + 20.0, ty + 29.0, 10, .{ 0.72, 0.79, 0.89, 1.0 }, null);

            // Bottom TTL countdown bar.
            const bar_w = (toast_w - 24.0) * life_rem;
            if (bar_w > 2.0) {
                try ui.push(.{
                    .rect = .{ anchor_x + 12.0, ty + 50.0, bar_w, 2.5 },
                    .radii = .{ 1.2, 1.2, 1.2, 1.2 },
                    .fill_rgba = accent,
                });
            }
        }
    }
};

test "toast stack springs new toasts into slots and expires old toasts cleanly" {
    var ts: ToastStack = .{};
    ts.reset();
    try ts.push(1, .info, "BUILD STARTED", "COMPILING 30 ZIG MODULES", 1.0);
    try ts.push(2, .success, "TESTS PASSED", "41/41 GREEN IN 44 MS", 2.0);

    try std.testing.expectEqual(@as(u32, 2), ts.active_count);
    // Newest toast is at index 0.
    try std.testing.expectEqual(@as(u32, 2), ts.items[0].id);

    ts.step(0.5);
    try std.testing.expectEqual(@as(u32, 2), ts.active_count);
    try std.testing.expect(ts.items[1].y_spring.value > 20.0);

    // After another 0.6s (total 1.1s), toast 1 (ttl 1.0s) expires while toast 2 remains.
    ts.step(0.6);
    try std.testing.expectEqual(@as(u32, 1), ts.active_count);
    try std.testing.expectEqual(@as(u32, 2), ts.items[0].id);
}
