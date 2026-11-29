const std = @import("std");
const assert = std.debug.assert;
const spring = @import("spring.zig");

pub const MAX_SCROLL_VIEWPORTS: u32 = 64;

pub const AxisLock = enum(u8) {
    unlocked = 0,
    horizontal = 1,
    vertical = 2,
};

/// Single retained scroll viewport with momentum decay and spring rubber-banding.
pub const ScrollViewport = struct {
    occupied: bool = false,
    node_id: u32 = 0,
    viewport_w: f32 = 0.0,
    viewport_h: f32 = 0.0,
    content_w: f32 = 0.0,
    content_h: f32 = 0.0,

    offset_x: f32 = 0.0,
    offset_y: f32 = 0.0,
    vel_x: f32 = 0.0,
    vel_y: f32 = 0.0,

    spring_x: spring.SpringTrack = .{},
    spring_y: spring.SpringTrack = .{},
    rubber_x: bool = false,
    rubber_y: bool = false,
    axis_lock: AxisLock = .unlocked,

    /// Exponential decay rate (1/s) during inertial glide.
    decel_rate: f32 = 5.5,
    /// Minimum velocity (px/s) before snapping to rest.
    stop_vel_eps: f32 = 4.0,

    pub fn maxOffsetX(self: *const ScrollViewport) f32 {
        return @max(0.0, self.content_w - self.viewport_w);
    }

    pub fn maxOffsetY(self: *const ScrollViewport) f32 {
        return @max(0.0, self.content_h - self.viewport_h);
    }

    pub fn assertValid(self: *const ScrollViewport) void {
        assert(std.math.isFinite(self.viewport_w) and self.viewport_w >= 0.0);
        assert(std.math.isFinite(self.viewport_h) and self.viewport_h >= 0.0);
        assert(std.math.isFinite(self.content_w) and self.content_w >= 0.0);
        assert(std.math.isFinite(self.content_h) and self.content_h >= 0.0);
        assert(std.math.isFinite(self.offset_x));
        assert(std.math.isFinite(self.offset_y));
        assert(std.math.isFinite(self.vel_x));
        assert(std.math.isFinite(self.vel_y));
    }

    /// Applies a wheel or trackpad scroll delta + optional momentum impulse.
    pub fn applyImpulse(self: *ScrollViewport, dx: f32, dy: f32, impulse_vx: f32, impulse_vy: f32) void {
        assert(std.math.isFinite(dx) and std.math.isFinite(dy));
        assert(std.math.isFinite(impulse_vx) and std.math.isFinite(impulse_vy));

        if (self.axis_lock == .unlocked) {
            if (@abs(dy) > @abs(dx) * 1.5 and @abs(dy) > 1.0) {
                self.axis_lock = .vertical;
            } else if (@abs(dx) > @abs(dy) * 1.5 and @abs(dx) > 1.0) {
                self.axis_lock = .horizontal;
            }
        }

        const eff_dx = if (self.axis_lock == .vertical) 0.0 else dx;
        const eff_dy = if (self.axis_lock == .horizontal) 0.0 else dy;
        const eff_vx = if (self.axis_lock == .vertical) 0.0 else impulse_vx;
        const eff_vy = if (self.axis_lock == .horizontal) 0.0 else impulse_vy;

        const max_x = self.maxOffsetX();
        const max_y = self.maxOffsetY();
        const resist_x: f32 = if (self.offset_x < 0.0 or self.offset_x > max_x) 0.35 else 1.0;
        const resist_y: f32 = if (self.offset_y < 0.0 or self.offset_y > max_y) 0.35 else 1.0;

        self.offset_x += eff_dx * resist_x;
        self.offset_y += eff_dy * resist_y;
        self.vel_x += eff_vx;
        self.vel_y += eff_vy;
        self.rubber_x = false;
        self.rubber_y = false;
        self.assertValid();
    }

    /// Smoothly scrolls to a target offset using an analytic spring.
    pub fn scrollTo(self: *ScrollViewport, target_x: f32, target_y: f32) void {
        const cx = std.math.clamp(target_x, 0.0, self.maxOffsetX());
        const cy = std.math.clamp(target_y, 0.0, self.maxOffsetY());
        self.spring_x = spring.SpringTrack.initSettled(self.offset_x, .SMOOTH);
        self.spring_x.velocity = self.vel_x;
        self.spring_x.retarget(cx, .SMOOTH);
        self.rubber_x = true;

        self.spring_y = spring.SpringTrack.initSettled(self.offset_y, .SMOOTH);
        self.spring_y.velocity = self.vel_y;
        self.spring_y.retarget(cy, .SMOOTH);
        self.rubber_y = true;
    }

    /// Steps scroll momentum and rubber-band springs by dt_ns nanoseconds.
    pub fn step(self: *ScrollViewport, dt_ns: u64) bool {
        if (!self.occupied) return false;
        if (dt_ns == 0) return self.isAnimating();

        const clamped_ns: u64 = @min(dt_ns, 250_000_000);
        const dt: f32 = @as(f32, @floatFromInt(clamped_ns)) / 1_000_000_000.0;

        stepAxis(
            &self.offset_x,
            &self.vel_x,
            &self.spring_x,
            &self.rubber_x,
            self.maxOffsetX(),
            self.decel_rate,
            self.stop_vel_eps,
            dt,
            clamped_ns,
        );
        stepAxis(
            &self.offset_y,
            &self.vel_y,
            &self.spring_y,
            &self.rubber_y,
            self.maxOffsetY(),
            self.decel_rate,
            self.stop_vel_eps,
            dt,
            clamped_ns,
        );

        const moving = self.isAnimating();
        if (!moving) self.axis_lock = .unlocked;
        self.assertValid();
        return moving;
    }

    pub fn isAnimating(self: *const ScrollViewport) bool {
        return self.rubber_x or self.rubber_y or
            @abs(self.vel_x) > self.stop_vel_eps or
            @abs(self.vel_y) > self.stop_vel_eps;
    }
};

fn stepAxis(
    offset: *f32,
    vel: *f32,
    track: *spring.SpringTrack,
    rubber: *bool,
    max_offset: f32,
    decel_rate: f32,
    stop_eps: f32,
    dt: f32,
    dt_ns: u64,
) void {
    if (rubber.*) {
        _ = track.step(dt_ns);
        offset.* = track.value;
        vel.* = track.velocity;
        if (!track.active) {
            rubber.* = false;
            vel.* = 0.0;
        }
        return;
    }

    if (@abs(vel.*) > stop_eps) {
        const decay = @exp(-decel_rate * dt);
        offset.* += vel.* * ((1.0 - decay) / decel_rate);
        vel.* *= decay;
        if (@abs(vel.*) <= stop_eps) vel.* = 0.0;
    }

    if (offset.* < 0.0 or offset.* > max_offset) {
        const clamped = std.math.clamp(offset.*, 0.0, max_offset);
        track.* = spring.SpringTrack.initSettled(offset.*, .SNAPPY);
        track.velocity = vel.* * 0.4;
        track.retarget(clamped, .{ .duration_s = 0.28, .bounce = 0.0 });
        rubber.* = true;
    }
}

/// Static-capacity table of retained scroll viewports.
pub const ScrollTable = struct {
    entries: [MAX_SCROLL_VIEWPORTS]ScrollViewport = @splat(.{}),
    count: u32 = 0,

    pub fn reset(self: *ScrollTable) void {
        for (&self.entries) |*e| e.occupied = false;
        self.count = 0;
    }

    pub fn find(self: *ScrollTable, node_id: u32) ?*ScrollViewport {
        var i: u32 = 0;
        while (i < MAX_SCROLL_VIEWPORTS) : (i += 1) {
            if (self.entries[i].occupied and self.entries[i].node_id == node_id) {
                return &self.entries[i];
            }
        }
        return null;
    }

    pub fn upsert(
        self: *ScrollTable,
        node_id: u32,
        viewport_w: f32,
        viewport_h: f32,
        content_w: f32,
        content_h: f32,
    ) !*ScrollViewport {
        assert(node_id != 0);
        if (self.find(node_id)) |vp| {
            vp.viewport_w = viewport_w;
            vp.viewport_h = viewport_h;
            vp.content_w = content_w;
            vp.content_h = content_h;
            vp.assertValid();
            return vp;
        }
        if (self.count >= MAX_SCROLL_VIEWPORTS) return error.ScrollTableFull;
        var i: u32 = 0;
        while (i < MAX_SCROLL_VIEWPORTS) : (i += 1) {
            if (!self.entries[i].occupied) {
                self.entries[i] = .{
                    .occupied = true,
                    .node_id = node_id,
                    .viewport_w = viewport_w,
                    .viewport_h = viewport_h,
                    .content_w = content_w,
                    .content_h = content_h,
                };
                self.count += 1;
                return &self.entries[i];
            }
        }
        return error.ScrollTableFull;
    }

    pub fn stepAll(self: *ScrollTable, dt_ns: u64) u32 {
        var active: u32 = 0;
        var i: u32 = 0;
        while (i < MAX_SCROLL_VIEWPORTS) : (i += 1) {
            if (self.entries[i].occupied and self.entries[i].step(dt_ns)) {
                active += 1;
            }
        }
        return active;
    }
};

test "scroll viewport glides with momentum and rubber-bands back to bounds" {
    var table: ScrollTable = .{};
    const vp = try table.upsert(10, 300, 200, 300, 800);
    vp.applyImpulse(0, 580, 0, 1200);
    try std.testing.expectEqual(AxisLock.vertical, vp.axis_lock);

    var i: u32 = 0;
    while (i < 400) : (i += 1) {
        _ = vp.step(8_333_333);
    }
    try std.testing.expect(!vp.isAnimating());
    try std.testing.expectApproxEqAbs(@as(f32, 600.0), vp.offset_y, 0.2);
    try std.testing.expectEqual(AxisLock.unlocked, vp.axis_lock);
}
