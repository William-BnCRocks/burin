const std = @import("std");
const assert = std.debug.assert;
const spring = @import("spring.zig");

pub const MAX_SCROLL_VIEWPORTS: u32 = 64;
const DEFAULT_DECEL_RATE: f32 = 5.5;
const MIN_DECEL_RATE: f32 = 0.05;
const DEFAULT_STOP_VEL_EPS: f32 = 4.0;
const MIN_STOP_VEL_EPS: f32 = 1e-3;

pub const AxisLock = enum(u8) {
    unlocked = 0,
    horizontal = 1,
    vertical = 2,
};

fn effectiveDecelRate(decel_rate: f32) f32 {
    if (!std.math.isFinite(decel_rate) or decel_rate <= 0.0) return DEFAULT_DECEL_RATE;
    return @max(decel_rate, MIN_DECEL_RATE);
}

fn effectiveStopEps(stop_vel_eps: f32) f32 {
    if (!std.math.isFinite(stop_vel_eps) or stop_vel_eps <= 0.0) return DEFAULT_STOP_VEL_EPS;
    return @max(stop_vel_eps, MIN_STOP_VEL_EPS);
}

/// Pure hyperbolic rubber-band curve: maps arbitrary signed overscroll `raw_overscroll`
/// asymptotically into `(-dimension, +dimension)` with initial slope `coeff` at 0.
pub fn rubberBandOffset(raw_overscroll: f32, dimension: f32, coeff: f32) f32 {
    if (!std.math.isFinite(raw_overscroll) or raw_overscroll == 0.0) return 0.0;
    const d = @max(1.0, if (std.math.isFinite(dimension)) dimension else 1.0);
    const c = std.math.clamp(if (std.math.isFinite(coeff)) coeff else 0.55, 0.05, 1.0);
    const x = @abs(raw_overscroll);
    const mag = (1.0 - (1.0 / ((x * c / d) + 1.0))) * d;
    return if (raw_overscroll < 0.0) -mag else mag;
}

/// Exact inverse of `rubberBandOffset` so catching a viewport mid-overscroll in `beginDrag`
/// preserves the displayed offset on a zero-distance `dragBy`.
pub fn inverseRubberBandOffset(displayed_overscroll: f32, dimension: f32, coeff: f32) f32 {
    if (!std.math.isFinite(displayed_overscroll) or displayed_overscroll == 0.0) return 0.0;
    const d = @max(1.0, if (std.math.isFinite(dimension)) dimension else 1.0);
    const c = std.math.clamp(if (std.math.isFinite(coeff)) coeff else 0.55, 0.05, 1.0);
    const y = @min(@abs(displayed_overscroll), d * 0.999);
    const raw = (d * y) / (c * (d - y));
    return if (displayed_overscroll < 0.0) -raw else raw;
}

/// Closed-form resting-position projection for exponential inertial glide (`v(t) = v0 * exp(-decel_rate * t)`)
/// terminating when `|v(t)| <= stop_vel_eps`. Computed in f64 to avoid f32 division overflow.
pub fn projectRestOffset(offset: f32, vel: f32, decel_rate: f32, stop_vel_eps: f32) f32 {
    if (!std.math.isFinite(offset) or !std.math.isFinite(vel)) return 0.0;
    const decel: f64 = @as(f64, effectiveDecelRate(decel_rate));
    const eps: f64 = @as(f64, effectiveStopEps(stop_vel_eps));
    const mag: f64 = @abs(@as(f64, vel));
    if (mag <= eps) return offset;
    const sign: f64 = if (vel < 0.0) -1.0 else 1.0;
    const proj: f64 = @as(f64, offset) + sign * ((mag - eps) / decel);
    if (proj > std.math.floatMax(f32)) return std.math.inf(f32);
    if (proj < -std.math.floatMax(f32)) return -std.math.inf(f32);
    return @floatCast(proj);
}

/// Rounds a projected offset to the nearest snap point (`k * snap_step` or `max_offset` itself)
/// before clamping to `[0, max_offset]`, saturating infinite projections by sign.
pub fn nearestSnapOffset(projected: f32, snap_step: f32, max_offset: f32) f32 {
    const clamped_max: f64 = @max(0.0, if (std.math.isFinite(max_offset)) @as(f64, max_offset) else 0.0);
    if (std.math.isNan(projected)) return 0.0;
    if (std.math.isPositiveInf(projected)) return @floatCast(clamped_max);
    if (std.math.isNegativeInf(projected)) return 0.0;

    const proj: f64 = @as(f64, projected);
    if (proj <= 0.0) return 0.0;
    if (proj >= clamped_max) return @floatCast(clamped_max);
    if (!std.math.isFinite(snap_step) or snap_step <= 0.0) return @floatCast(proj);

    const step64: f64 = @as(f64, snap_step);
    const ratio: f64 = proj / step64;
    if (!std.math.isFinite(ratio)) return @floatCast(proj);

    const snapped = std.math.clamp(@round(ratio) * step64, 0.0, clamped_max);
    // Treat `clamped_max` as a valid terminal snap point when `clamped_max` is not a multiple of `snap_step`.
    if (@abs(proj - clamped_max) < @abs(proj - snapped)) {
        return @floatCast(clamped_max);
    }
    return @floatCast(snapped);
}

/// Single retained scroll viewport with momentum decay, asymptotic rubber-banding, and snap projection.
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
    dragging: bool = false,
    drag_raw_x: f32 = 0.0,
    drag_raw_y: f32 = 0.0,
    drag_origin_raw_x: f32 = 0.0,
    drag_origin_raw_y: f32 = 0.0,
    drag_accum_x: f32 = 0.0,
    drag_accum_y: f32 = 0.0,
    axis_lock: AxisLock = .unlocked,

    /// Exponential decay rate (1/s) during inertial glide.
    decel_rate: f32 = DEFAULT_DECEL_RATE,
    /// Minimum velocity (px/s) before snapping to rest.
    stop_vel_eps: f32 = 4.0,
    /// Hyperbolic overscroll resistance coefficient (initial slope at boundary).
    rubber_coeff: f32 = 0.55,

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

    /// Re-clamps active spring targets and out-of-bounds offsets when viewport or content dimensions shrink.
    pub fn reclampAfterResize(self: *ScrollViewport) void {
        const max_x = self.maxOffsetX();
        const max_y = self.maxOffsetY();
        if (self.rubber_x) {
            const clamped_tx = std.math.clamp(self.spring_x.target, 0.0, max_x);
            if (clamped_tx != self.spring_x.target) {
                self.spring_x.retarget(clamped_tx, self.spring_x.config);
                if (!self.spring_x.active) {
                    self.offset_x = clamped_tx;
                    self.vel_x = 0.0;
                    self.rubber_x = false;
                }
            }
        } else if (!self.dragging and (self.offset_x < 0.0 or self.offset_x > max_x)) {
            self.offset_x = std.math.clamp(self.offset_x, 0.0, max_x);
            self.vel_x = 0.0;
        }

        if (self.rubber_y) {
            const clamped_ty = std.math.clamp(self.spring_y.target, 0.0, max_y);
            if (clamped_ty != self.spring_y.target) {
                self.spring_y.retarget(clamped_ty, self.spring_y.config);
                if (!self.spring_y.active) {
                    self.offset_y = clamped_ty;
                    self.vel_y = 0.0;
                    self.rubber_y = false;
                }
            }
        } else if (!self.dragging and (self.offset_y < 0.0 or self.offset_y > max_y)) {
            self.offset_y = std.math.clamp(self.offset_y, 0.0, max_y);
            self.vel_y = 0.0;
        }
        self.assertValid();
    }

    /// Starts an interactive pointer/touch drag, capturing current offsets and cancelling active glides.
    pub fn beginDrag(self: *ScrollViewport) void {
        self.dragging = true;
        const raw_x = unmapDragFromRubberBand(self.offset_x, self.maxOffsetX(), self.viewport_w, self.rubber_coeff);
        const raw_y = unmapDragFromRubberBand(self.offset_y, self.maxOffsetY(), self.viewport_h, self.rubber_coeff);
        self.drag_raw_x = raw_x;
        self.drag_raw_y = raw_y;
        self.drag_origin_raw_x = raw_x;
        self.drag_origin_raw_y = raw_y;
        self.drag_accum_x = 0.0;
        self.drag_accum_y = 0.0;
        self.vel_x = 0.0;
        self.vel_y = 0.0;
        self.rubber_x = false;
        self.rubber_y = false;
        self.axis_lock = .unlocked;
        self.assertValid();
    }

    /// Applies an incremental pointer/touch drag delta with cumulative axis locking and asymptotic overscroll.
    pub fn dragBy(self: *ScrollViewport, dx: f32, dy: f32) void {
        assert(std.math.isFinite(dx) and std.math.isFinite(dy));
        if (!self.dragging) self.beginDrag();

        if (self.axis_lock == .unlocked) {
            self.drag_accum_x += dx;
            self.drag_accum_y += dy;
            if (@abs(self.drag_accum_y) > @abs(self.drag_accum_x) * 1.5 and @abs(self.drag_accum_y) > 1.0) {
                self.axis_lock = .vertical;
                self.drag_raw_x = self.drag_origin_raw_x;
                self.drag_raw_y = self.drag_origin_raw_y + self.drag_accum_y;
            } else if (@abs(self.drag_accum_x) > @abs(self.drag_accum_y) * 1.5 and @abs(self.drag_accum_x) > 1.0) {
                self.axis_lock = .horizontal;
                self.drag_raw_x = self.drag_origin_raw_x + self.drag_accum_x;
                self.drag_raw_y = self.drag_origin_raw_y;
            } else {
                self.drag_raw_x += dx;
                self.drag_raw_y += dy;
            }
        } else {
            const eff_dx = if (self.axis_lock == .vertical) 0.0 else dx;
            const eff_dy = if (self.axis_lock == .horizontal) 0.0 else dy;
            self.drag_raw_x += eff_dx;
            self.drag_raw_y += eff_dy;
        }

        self.offset_x = mapDragWithRubberBand(self.drag_raw_x, self.maxOffsetX(), self.viewport_w, self.rubber_coeff);
        self.offset_y = mapDragWithRubberBand(self.drag_raw_y, self.maxOffsetY(), self.viewport_h, self.rubber_coeff);
        self.assertValid();
    }

    /// Ends an active drag with velocity-preserving handoff into inertial glide or bounce-back spring.
    pub fn endDrag(self: *ScrollViewport, release_vx: f32, release_vy: f32) void {
        assert(std.math.isFinite(release_vx) and std.math.isFinite(release_vy));
        self.dragging = false;
        const eff_vx = if (self.axis_lock == .vertical) 0.0 else release_vx;
        const eff_vy = if (self.axis_lock == .horizontal) 0.0 else release_vy;
        self.vel_x = eff_vx;
        self.vel_y = eff_vy;

        const max_x = self.maxOffsetX();
        const max_y = self.maxOffsetY();
        if (self.offset_x < 0.0 or self.offset_x > max_x) {
            const clamped_x = std.math.clamp(self.offset_x, 0.0, max_x);
            self.spring_x = spring.SpringTrack.initSettled(self.offset_x, .SNAPPY);
            self.spring_x.velocity = self.vel_x * 0.4;
            self.spring_x.retarget(clamped_x, .{ .duration_s = 0.28, .bounce = 0.0 });
            self.rubber_x = self.spring_x.active;
            if (!self.rubber_x) {
                self.offset_x = self.spring_x.value;
                self.vel_x = 0.0;
            }
        }
        if (self.offset_y < 0.0 or self.offset_y > max_y) {
            const clamped_y = std.math.clamp(self.offset_y, 0.0, max_y);
            self.spring_y = spring.SpringTrack.initSettled(self.offset_y, .SNAPPY);
            self.spring_y.velocity = self.vel_y * 0.4;
            self.spring_y.retarget(clamped_y, .{ .duration_s = 0.28, .bounce = 0.0 });
            self.rubber_y = self.spring_y.active;
            if (!self.rubber_y) {
                self.offset_y = self.spring_y.value;
                self.vel_y = 0.0;
            }
        }
        if (!self.isAnimating()) self.axis_lock = .unlocked;
        self.assertValid();
    }

    /// Ends an active drag and projects the resting position onto the nearest snap grid interval,
    /// smoothly retargeting via velocity-preserving analytic springs without mid-flight braking.
    pub fn endDragWithSnap(
        self: *ScrollViewport,
        release_vx: f32,
        release_vy: f32,
        snap_step_x: f32,
        snap_step_y: f32,
    ) void {
        assert(std.math.isFinite(release_vx) and std.math.isFinite(release_vy));
        assert(std.math.isFinite(snap_step_x) and std.math.isFinite(snap_step_y));
        self.dragging = false;

        const eff_vx = if (self.axis_lock == .vertical) 0.0 else release_vx;
        const eff_vy = if (self.axis_lock == .horizontal) 0.0 else release_vy;
        self.vel_x = eff_vx;
        self.vel_y = eff_vy;

        const decel = effectiveDecelRate(self.decel_rate);
        const eps = effectiveStopEps(self.stop_vel_eps);
        const proj_x = projectRestOffset(self.offset_x, eff_vx, decel, eps);
        const proj_y = projectRestOffset(self.offset_y, eff_vy, decel, eps);

        const target_x = if (snap_step_x > 0.0)
            nearestSnapOffset(proj_x, snap_step_x, self.maxOffsetX())
        else
            std.math.clamp(self.offset_x, 0.0, self.maxOffsetX());
        const target_y = if (snap_step_y > 0.0)
            nearestSnapOffset(proj_y, snap_step_y, self.maxOffsetY())
        else
            std.math.clamp(self.offset_y, 0.0, self.maxOffsetY());

        if (snap_step_x > 0.0 or self.offset_x < 0.0 or self.offset_x > self.maxOffsetX()) {
            self.spring_x = spring.SpringTrack.initSettled(self.offset_x, .SMOOTH);
            self.spring_x.velocity = self.vel_x;
            self.spring_x.retarget(target_x, .SMOOTH);
            self.rubber_x = self.spring_x.active;
            if (!self.rubber_x) {
                self.offset_x = self.spring_x.value;
                self.vel_x = 0.0;
            }
        }
        if (snap_step_y > 0.0 or self.offset_y < 0.0 or self.offset_y > self.maxOffsetY()) {
            self.spring_y = spring.SpringTrack.initSettled(self.offset_y, .SMOOTH);
            self.spring_y.velocity = self.vel_y;
            self.spring_y.retarget(target_y, .SMOOTH);
            self.rubber_y = self.spring_y.active;
            if (!self.rubber_y) {
                self.offset_y = self.spring_y.value;
                self.vel_y = 0.0;
            }
        }
        if (!self.isAnimating()) self.axis_lock = .unlocked;
        self.assertValid();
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
        self.dragging = false;
        if (self.offset_x < 0.0 or self.offset_x > max_x) {
            const clamped_x = std.math.clamp(self.offset_x, 0.0, max_x);
            self.spring_x = spring.SpringTrack.initSettled(self.offset_x, .SNAPPY);
            self.spring_x.velocity = self.vel_x * 0.4;
            self.spring_x.retarget(clamped_x, .{ .duration_s = 0.28, .bounce = 0.0 });
            self.rubber_x = self.spring_x.active;
            if (!self.rubber_x) {
                self.offset_x = self.spring_x.value;
                self.vel_x = 0.0;
            }
        }
        if (self.offset_y < 0.0 or self.offset_y > max_y) {
            const clamped_y = std.math.clamp(self.offset_y, 0.0, max_y);
            self.spring_y = spring.SpringTrack.initSettled(self.offset_y, .SNAPPY);
            self.spring_y.velocity = self.vel_y * 0.4;
            self.spring_y.retarget(clamped_y, .{ .duration_s = 0.28, .bounce = 0.0 });
            self.rubber_y = self.spring_y.active;
            if (!self.rubber_y) {
                self.offset_y = self.spring_y.value;
                self.vel_y = 0.0;
            }
        }
        if (!self.isAnimating()) self.axis_lock = .unlocked;
        self.assertValid();
    }

    /// Smoothly scrolls to a target offset using an analytic spring.
    pub fn scrollTo(self: *ScrollViewport, target_x: f32, target_y: f32) void {
        const cx = std.math.clamp(target_x, 0.0, self.maxOffsetX());
        const cy = std.math.clamp(target_y, 0.0, self.maxOffsetY());
        self.dragging = false;
        self.spring_x = spring.SpringTrack.initSettled(self.offset_x, .SMOOTH);
        self.spring_x.velocity = self.vel_x;
        self.spring_x.retarget(cx, .SMOOTH);
        self.rubber_x = self.spring_x.active;
        if (!self.rubber_x) {
            self.offset_x = self.spring_x.value;
            self.vel_x = 0.0;
        }

        self.spring_y = spring.SpringTrack.initSettled(self.offset_y, .SMOOTH);
        self.spring_y.velocity = self.vel_y;
        self.spring_y.retarget(cy, .SMOOTH);
        self.rubber_y = self.spring_y.active;
        if (!self.rubber_y) {
            self.offset_y = self.spring_y.value;
            self.vel_y = 0.0;
        }
        if (!self.isAnimating()) self.axis_lock = .unlocked;
        self.assertValid();
    }

    /// Steps scroll momentum and rubber-band springs by dt_ns nanoseconds.
    pub fn step(self: *ScrollViewport, dt_ns: u64) bool {
        if (!self.occupied) return false;
        if (self.dragging) return false;
        if (dt_ns == 0) return self.isAnimating();

        const clamped_ns: u64 = @min(dt_ns, 250_000_000);
        const dt: f32 = @as(f32, @floatFromInt(clamped_ns)) / 1_000_000_000.0;
        const decel = effectiveDecelRate(self.decel_rate);
        const eps = effectiveStopEps(self.stop_vel_eps);

        stepAxis(
            &self.offset_x,
            &self.vel_x,
            &self.spring_x,
            &self.rubber_x,
            self.maxOffsetX(),
            decel,
            eps,
            dt,
            clamped_ns,
        );
        stepAxis(
            &self.offset_y,
            &self.vel_y,
            &self.spring_y,
            &self.rubber_y,
            self.maxOffsetY(),
            decel,
            eps,
            dt,
            clamped_ns,
        );

        const moving = self.isAnimating();
        if (!moving) self.axis_lock = .unlocked;
        self.assertValid();
        return moving;
    }

    pub fn isAnimating(self: *const ScrollViewport) bool {
        const eps = effectiveStopEps(self.stop_vel_eps);
        return self.rubber_x or self.rubber_y or
            @abs(self.vel_x) > eps or
            @abs(self.vel_y) > eps;
    }
};

fn mapDragWithRubberBand(raw: f32, max_offset: f32, dimension: f32, coeff: f32) f32 {
    if (raw < 0.0) {
        return rubberBandOffset(raw, dimension, coeff);
    }
    if (raw > max_offset) {
        return max_offset + rubberBandOffset(raw - max_offset, dimension, coeff);
    }
    return raw;
}

fn unmapDragFromRubberBand(displayed: f32, max_offset: f32, dimension: f32, coeff: f32) f32 {
    if (displayed < 0.0) {
        return inverseRubberBandOffset(displayed, dimension, coeff);
    }
    if (displayed > max_offset) {
        return max_offset + inverseRubberBandOffset(displayed - max_offset, dimension, coeff);
    }
    return displayed;
}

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
        } else {
            return;
        }
    } else if (@abs(vel.*) > stop_eps) {
        const decel64: f64 = @as(f64, decel_rate);
        const dt64: f64 = @as(f64, dt);
        const decay: f64 = @exp(-decel64 * dt64);
        const vel64: f64 = @as(f64, vel.*);
        offset.* = @floatCast(@as(f64, offset.*) + vel64 * ((1.0 - decay) / decel64));
        vel.* = @floatCast(vel64 * decay);
        if (@abs(vel.*) <= stop_eps) vel.* = 0.0;
    }

    if (offset.* < 0.0 or offset.* > max_offset) {
        const clamped = std.math.clamp(offset.*, 0.0, max_offset);
        track.* = spring.SpringTrack.initSettled(offset.*, .SNAPPY);
        track.velocity = vel.* * 0.4;
        track.retarget(clamped, .{ .duration_s = 0.28, .bounce = 0.0 });
        rubber.* = track.active;
        if (!rubber.*) {
            offset.* = clamped;
            vel.* = 0.0;
        }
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
            const changed = vp.viewport_w != viewport_w or
                vp.viewport_h != viewport_h or
                vp.content_w != content_w or
                vp.content_h != content_h;
            vp.viewport_w = viewport_w;
            vp.viewport_h = viewport_h;
            vp.content_w = content_w;
            vp.content_h = content_h;
            if (changed) vp.reclampAfterResize();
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

test "asymptotic rubber-band drag stays strictly bounded and snaps back on release" {
    var table: ScrollTable = .{};
    const vp = try table.upsert(20, 320, 400, 320, 1600);

    vp.beginDrag();
    vp.dragBy(0, -100);
    const small_pull = vp.offset_y;
    try std.testing.expect(small_pull < 0.0 and small_pull > -60.0);

    vp.dragBy(0, -4000);
    const huge_pull = vp.offset_y;
    try std.testing.expect(huge_pull < small_pull);
    try std.testing.expect(huge_pull > -vp.viewport_h);

    // Stepping while actively dragging must not fight the pointer.
    try std.testing.expect(!vp.step(16_666_666));
    try std.testing.expectEqual(huge_pull, vp.offset_y);

    vp.endDrag(0, 0);
    try std.testing.expect(vp.rubber_y);
    var i: u32 = 0;
    while (i < 300) : (i += 1) {
        _ = vp.step(8_333_333);
    }
    try std.testing.expect(!vp.isAnimating());
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), vp.offset_y, 0.2);
}

test "projectRestOffset matches simulated inertial glide and endDragWithSnap targets literal card slot" {
    var table: ScrollTable = .{};
    const vp_glide = try table.upsert(30, 320, 400, 320, 2000);
    const predicted = projectRestOffset(100.0, 1100.0, vp_glide.decel_rate, vp_glide.stop_vel_eps);
    // Independently: 100 + (1100 - 4) / 5.5 = 299.2727...
    try std.testing.expectApproxEqAbs(@as(f32, 299.2727), predicted, 0.05);
    vp_glide.offset_y = 100.0;
    vp_glide.vel_y = 1100.0;
    var i: u32 = 0;
    while (i < 500) : (i += 1) {
        _ = vp_glide.step(4_000_000);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 299.2727), vp_glide.offset_y, 1.0);

    const vp_snap = try table.upsert(31, 320, 400, 320, 2000);
    vp_snap.offset_y = 100.0;
    vp_snap.beginDrag();
    vp_snap.dragBy(0, 20.0);
    // Independently: 120 + (1200 - 4) / 5.5 = 337.4545 -> nearest 160.0 multiple is 320.0.
    vp_snap.endDragWithSnap(0, 1200.0, 0.0, 160.0);
    i = 0;
    while (i < 500) : (i += 1) {
        _ = vp_snap.step(8_333_333);
    }
    try std.testing.expect(!vp_snap.isAnimating());
    try std.testing.expectApproxEqAbs(@as(f32, 320.0), vp_snap.offset_y, 0.2);
}

test "beginDrag mid-overscroll preserves displayed offset on zero-distance dragBy" {
    var table: ScrollTable = .{};
    const vp = try table.upsert(40, 320, 400, 320, 1600);
    vp.beginDrag();
    vp.dragBy(0, -180);
    const caught_y = vp.offset_y;
    vp.endDrag(0, 0);

    // Re-catch mid-overscroll before it settles back to 0.
    vp.beginDrag();
    vp.dragBy(0, 0);
    try std.testing.expectApproxEqAbs(caught_y, vp.offset_y, 0.01);
}

test "snap projection reaches non-multiple bounds, handles large offsets, resize clamping, and edge cases" {
    // Non-multiple max_offset (240 with step 100): flick past end must land on 240, not bounce to 200.
    try std.testing.expectEqual(@as(f32, 240.0), nearestSnapOffset(340.0, 100.0, 240.0));
    try std.testing.expectEqual(@as(f32, 900.0), nearestSnapOffset(900.0, 80.0, 900.0));
    // Infinite projections saturate by sign and projectRestOffset honors the same decay/stop floors.
    try std.testing.expectEqual(@as(f32, 240.0), nearestSnapOffset(std.math.inf(f32), 100.0, 240.0));
    try std.testing.expectEqual(@as(f32, 0.0), nearestSnapOffset(-std.math.inf(f32), 100.0, 240.0));
    try std.testing.expectEqual(@as(f32, 50.0), nearestSnapOffset(50.0, 1e-38, 100.0));
    try std.testing.expectApproxEqAbs(@as(f32, 19_920.0), projectRestOffset(0.0, 1000.0, 1e-6, 4.0), 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 181.09), projectRestOffset(0.0, 1000.0, 0.0, 4.0), 0.1);
    try std.testing.expectEqual(@as(f32, 0.0), projectRestOffset(0.0, 3.0, 5.5, 0.0));

    var table: ScrollTable = .{};

    // Large offset (> 65536 px) snap spring settles cleanly without stalling.
    const vp_big = try table.upsert(50, 320, 400, 320, 100_400);
    vp_big.offset_y = 80_000.0;
    vp_big.beginDrag();
    vp_big.dragBy(0, 1.0);
    vp_big.endDragWithSnap(0, 0.0, 0.0, 100.0);
    var i: u32 = 0;
    while (i < 400) : (i += 1) {
        _ = vp_big.step(16_666_666);
    }
    try std.testing.expect(!vp_big.isAnimating());
    try std.testing.expectEqual(@as(f32, 80_000.0), vp_big.offset_y);

    // Resizing via upsert while a snap spring is active clamps target into new bounds.
    const vp_resize = try table.upsert(51, 320, 400, 320, 900);
    vp_resize.offset_y = 100.0;
    vp_resize.endDragWithSnap(0, 1650.0, 0.0, 100.0);
    _ = try table.upsert(51, 320, 400, 320, 600); // maxOffsetY shrinks from 500 -> 200
    i = 0;
    while (i < 400) : (i += 1) {
        _ = vp_resize.step(8_333_333);
    }
    try std.testing.expect(!vp_resize.isAnimating());
    try std.testing.expectApproxEqAbs(@as(f32, 200.0), vp_resize.offset_y, 0.2);

    // Non-positive decel_rate/stop_vel_eps and tiny positive decel_rate settle naturally without stalling.
    const vp_bad = try table.upsert(52, 320, 400, 320, 1200);
    vp_bad.decel_rate = 0.0;
    vp_bad.stop_vel_eps = -1.0;
    vp_bad.endDrag(0.0, 1000.0);
    i = 0;
    while (i < 400) : (i += 1) {
        _ = vp_bad.step(16_666_666);
    }
    try std.testing.expect(std.math.isFinite(vp_bad.offset_y));
    try std.testing.expect(!vp_bad.isAnimating());

    const vp_tiny = try table.upsert(54, 320, 400, 320, 50_000);
    vp_tiny.decel_rate = 1e-6;
    vp_tiny.stop_vel_eps = 4.0;
    vp_tiny.endDrag(0.0, 1000.0);
    _ = vp_tiny.step(16_666_666);
    try std.testing.expect(vp_tiny.offset_y > 10.0);
    try std.testing.expect(vp_tiny.vel_y < 1000.0);

    // Sub-epsilon overscroll endDrag and scrollTo immediately publish clamped offsets.
    const vp_sub = try table.upsert(55, 320, 400, 320, 1200);
    vp_sub.beginDrag();
    vp_sub.dragBy(0.0, -0.03);
    vp_sub.endDrag(0.0, 0.0);
    try std.testing.expect(!vp_sub.isAnimating());
    try std.testing.expectEqual(@as(f32, 0.0), vp_sub.offset_y);
    vp_sub.scrollTo(0.0, 0.0005);
    try std.testing.expect(!vp_sub.isAnimating());
    try std.testing.expectEqual(@as(f32, 0.0005), vp_sub.offset_y);

    // Idle applyImpulse and scrollTo clear stale axis locks, and unchanged upsert preserves bounce.
    const vp_slow = try table.upsert(53, 320, 400, 800, 1200);
    vp_slow.beginDrag();
    i = 0;
    while (i < 24) : (i += 1) {
        vp_slow.dragBy(0.5, 1.0);
    }
    try std.testing.expectEqual(AxisLock.vertical, vp_slow.axis_lock);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), vp_slow.offset_x, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 24.0), vp_slow.offset_y, 0.01);
    vp_slow.endDrag(0.0, 0.0);
    try std.testing.expectEqual(AxisLock.unlocked, vp_slow.axis_lock);

    vp_slow.applyImpulse(0.0, 50.0, 0.0, 0.0);
    try std.testing.expectEqual(AxisLock.unlocked, vp_slow.axis_lock);
    vp_slow.applyImpulse(50.0, 0.0, 200.0, 0.0);
    try std.testing.expect(vp_slow.offset_x > 0.0);
    vp_slow.vel_x = 0.0;
    vp_slow.scrollTo(vp_slow.offset_x, vp_slow.offset_y);
    try std.testing.expectEqual(AxisLock.unlocked, vp_slow.axis_lock);

    const vp_unchanged = try table.upsert(56, 320, 400, 320, 1200);
    vp_unchanged.applyImpulse(0.0, -40.0, 0.0, 0.0);
    try std.testing.expect(vp_unchanged.isAnimating());
    try std.testing.expect(vp_unchanged.rubber_y);
    _ = try table.upsert(56, 320, 400, 320, 1200);
    try std.testing.expectEqual(@as(f32, -40.0), vp_unchanged.offset_y);
    try std.testing.expect(vp_unchanged.rubber_y);
    i = 0;
    while (i < 300) : (i += 1) {
        _ = vp_unchanged.step(8_333_333);
    }
    try std.testing.expect(!vp_unchanged.isAnimating());
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), vp_unchanged.offset_y, 0.2);
}
