const std = @import("std");
const assert = std.debug.assert;

/// Analytic spring parameters modeled on duration + bounce.
/// bounce in (-1.0, 1.0): 0.0 = critically damped, > 0.0 = underdamped, < 0.0 = overdamped.
pub const SpringConfig = struct {
    duration_s: f32 = 0.28,
    bounce: f32 = 0.0,
    settle_pos_eps: f32 = 0.05,
    settle_vel_eps: f32 = 0.05,

    pub const SNAPPY: SpringConfig = .{
        .duration_s = 0.24,
        .bounce = 0.12,
        .settle_pos_eps = 0.05,
        .settle_vel_eps = 0.05,
    };

    pub const SMOOTH: SpringConfig = .{
        .duration_s = 0.35,
        .bounce = 0.0,
        .settle_pos_eps = 0.05,
        .settle_vel_eps = 0.05,
    };

    pub const INSTANT: SpringConfig = .{
        .duration_s = 0.001,
        .bounce = 0.0,
        .settle_pos_eps = 0.05,
        .settle_vel_eps = 0.05,
    };

    pub fn assertValid(self: SpringConfig) void {
        assert(std.math.isFinite(self.duration_s) and self.duration_s > 0.0);
        assert(std.math.isFinite(self.bounce) and self.bounce > -1.0 and self.bounce < 1.0);
        assert(std.math.isFinite(self.settle_pos_eps) and self.settle_pos_eps > 0.0);
        assert(std.math.isFinite(self.settle_vel_eps) and self.settle_vel_eps > 0.0);
    }
};

/// Single-scalar analytic spring track that retargets with preserved velocity.
pub const SpringTrack = struct {
    value: f32 = 0.0,
    velocity: f32 = 0.0,
    target: f32 = 0.0,
    config: SpringConfig = .SNAPPY,
    active: bool = false,
    rel_pos: f64 = 0.0,

    pub fn initSettled(initial: f32, config: SpringConfig) SpringTrack {
        assert(std.math.isFinite(initial));
        config.assertValid();
        return .{
            .value = initial,
            .velocity = 0.0,
            .target = initial,
            .config = config,
            .active = false,
        };
    }

    pub fn snap(self: *SpringTrack, value: f32) void {
        assert(std.math.isFinite(value));
        self.value = value;
        self.target = value;
        self.velocity = 0.0;
        self.active = false;
        self.rel_pos = 0.0;
    }

    /// Retargets the spring while preserving current value and velocity.
    pub fn retarget(self: *SpringTrack, new_target: f32, config: SpringConfig) void {
        assert(std.math.isFinite(new_target));
        config.assertValid();
        self.target = new_target;
        self.config = config;
        const pos_eps = @max(config.settle_pos_eps, @abs(new_target) * std.math.floatEps(f32));
        self.rel_pos = @as(f64, self.value) - @as(f64, new_target);
        if (@abs(self.rel_pos) <= @as(f64, pos_eps) and
            @abs(self.velocity) <= config.settle_vel_eps)
        {
            self.value = new_target;
            self.velocity = 0.0;
            self.rel_pos = 0.0;
            self.active = false;
        } else {
            self.active = true;
        }
    }

    /// Advances the spring analytically by dt_ns nanoseconds.
    /// Returns true if the track settled on this step.
    pub fn step(self: *SpringTrack, dt_ns: u64) bool {
        if (!self.active) return false;
        if (dt_ns == 0) return false;

        self.config.assertValid();
        assert(std.math.isFinite(self.value));
        assert(std.math.isFinite(self.velocity));
        assert(std.math.isFinite(self.target));

        // Clamp large pauses to 250ms to prevent numerical blowup while remaining deterministic.
        const clamped_ns: u64 = @min(dt_ns, 250_000_000);
        const dt: f64 = @as(f64, @floatFromInt(clamped_ns)) / 1_000_000_000.0;

        const duration: f64 = @as(f64, self.config.duration_s);
        const bounce: f64 = @as(f64, self.config.bounce);

        // Undamped angular frequency: 2*pi / duration.
        const omega: f64 = (2.0 * std.math.pi) / duration;
        // Damping ratio zeta: 1 - bounce for bounce >= 0, 1 / (1 + bounce) for bounce < 0.
        const zeta: f64 = if (bounce >= 0.0)
            @max(0.05, 1.0 - bounce)
        else
            1.0 / @max(0.05, 1.0 + bounce);

        if (@as(f32, @floatCast(@as(f64, self.target) + self.rel_pos)) != self.value) {
            self.rel_pos = @as(f64, self.value) - @as(f64, self.target);
        }
        const x0: f64 = self.rel_pos;
        const v0: f64 = @as(f64, self.velocity);

        var x1: f64 = 0.0;
        var v1: f64 = 0.0;

        if (@abs(zeta - 1.0) < 1e-4) {
            // Critically damped.
            const exp_term = @exp(-omega * dt);
            const c1 = x0;
            const c2 = v0 + omega * x0;
            x1 = (c1 + c2 * dt) * exp_term;
            v1 = (c2 - omega * (c1 + c2 * dt)) * exp_term;
        } else if (zeta < 1.0) {
            // Underdamped.
            const omega_d = omega * @sqrt(1.0 - zeta * zeta);
            const exp_term = @exp(-zeta * omega * dt);
            const cos_t = @cos(omega_d * dt);
            const sin_t = @sin(omega_d * dt);
            const c1 = x0;
            const c2 = (v0 + zeta * omega * x0) / omega_d;
            x1 = exp_term * (c1 * cos_t + c2 * sin_t);
            v1 = exp_term * ((-zeta * omega * c1 + omega_d * c2) * cos_t +
                (-zeta * omega * c2 - omega_d * c1) * sin_t);
        } else {
            // Overdamped.
            const s = @sqrt(zeta * zeta - 1.0);
            const r1 = -omega * (zeta - s);
            const r2 = -omega * (zeta + s);
            const c1 = (v0 - r2 * x0) / (r1 - r2);
            const c2 = x0 - c1;
            const e1 = @exp(r1 * dt);
            const e2 = @exp(r2 * dt);
            x1 = c1 * e1 + c2 * e2;
            v1 = c1 * r1 * e1 + c2 * r2 * e2;
        }

        const next_val: f32 = @floatCast(@as(f64, self.target) + x1);
        const next_vel: f32 = @floatCast(v1);
        assert(std.math.isFinite(next_val));
        assert(std.math.isFinite(next_vel));

        const pos_eps: f64 = @max(
            @as(f64, self.config.settle_pos_eps),
            @abs(@as(f64, self.target)) * @as(f64, std.math.floatEps(f32)),
        );
        if (@abs(x1) <= pos_eps and @abs(v1) <= @as(f64, self.config.settle_vel_eps)) {
            self.value = self.target;
            self.velocity = 0.0;
            self.rel_pos = 0.0;
            self.active = false;
            return true;
        }

        self.rel_pos = x1;
        self.value = next_val;
        self.velocity = next_vel;
        return false;
    }
};

test "spring converges smoothly across damping regimes" {
    const configs = [_]SpringConfig{
        .{ .duration_s = 0.25, .bounce = 0.0 },
        .{ .duration_s = 0.25, .bounce = 0.25 },
        .{ .duration_s = 0.25, .bounce = -0.35 },
    };
    const frame_ns: u64 = 8_333_333; // ~120 Hz

    for (configs) |cfg| {
        var track = SpringTrack.initSettled(0.0, cfg);
        track.retarget(100.0, cfg);
        try std.testing.expect(track.active);

        var settled = false;
        var i: u32 = 0;
        while (i < 600) : (i += 1) {
            if (track.step(frame_ns)) {
                settled = true;
                break;
            }
        }
        try std.testing.expect(settled);
        try std.testing.expectEqual(@as(f32, 100.0), track.value);
        try std.testing.expectEqual(@as(f32, 0.0), track.velocity);
        try std.testing.expect(!track.active);
    }
}

test "spring retarget preserves velocity" {
    var track = SpringTrack.initSettled(0.0, .SNAPPY);
    track.retarget(100.0, .SNAPPY);
    _ = track.step(16_666_666);
    const vel_before = track.velocity;
    try std.testing.expect(vel_before > 0.0);

    track.retarget(20.0, .SNAPPY);
    try std.testing.expectEqual(vel_before, track.velocity);
    try std.testing.expect(track.active);
}

test "spring settles cleanly at large offsets above 65536 without f32 ULP stalling" {
    var track = SpringTrack.initSettled(80_001.0, .SMOOTH);
    track.retarget(80_000.0, .SMOOTH);
    try std.testing.expect(track.active);

    var settled = false;
    var i: u32 = 0;
    while (i < 300) : (i += 1) {
        if (track.step(16_666_666)) {
            settled = true;
            break;
        }
    }
    try std.testing.expect(settled);
    try std.testing.expectEqual(@as(f32, 80_000.0), track.value);
    try std.testing.expect(!track.active);
}
