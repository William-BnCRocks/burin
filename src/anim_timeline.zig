const std = @import("std");
const assert = std.debug.assert;

pub const MAX_KEYFRAMES: u32 = 16;
pub const MAX_TRACKS: u32 = 32;

pub const Ease = enum(u8) {
    linear,
    quad_out,
    cubic_in_out,
    expo_out,
    back_out,

    pub fn eval(self: Ease, raw_t: f32) f32 {
        const t = std.math.clamp(raw_t, 0.0, 1.0);
        return switch (self) {
            .linear => t,
            .quad_out => 1.0 - (1.0 - t) * (1.0 - t),
            .cubic_in_out => if (t < 0.5)
                4.0 * t * t * t
            else
                1.0 - std.math.pow(f32, -2.0 * t + 2.0, 3.0) * 0.5,
            .expo_out => if (t >= 1.0) 1.0 else 1.0 - std.math.pow(f32, 2.0, -10.0 * t),
            .back_out => blk: {
                const c1: f32 = 1.70158;
                const c3: f32 = c1 + 1.0;
                const u = t - 1.0;
                break :blk 1.0 + c3 * u * u * u + c1 * u * u;
            },
        };
    }
};

pub const Keyframe = struct {
    time_s: f32 = 0.0,
    value: f32 = 0.0,
    ease: Ease = .cubic_in_out,
};

pub const Track = struct {
    id: u32 = 0,
    occupied: bool = false,
    frames: [MAX_KEYFRAMES]Keyframe = @splat(.{}),
    count: u32 = 0,

    pub fn addKeyframe(self: *Track, time_s: f32, value: f32, ease: Ease) error{KeyframesFull}!void {
        assert(std.math.isFinite(time_s) and time_s >= 0.0);
        assert(std.math.isFinite(value));
        if (self.count >= MAX_KEYFRAMES) return error.KeyframesFull;
        if (self.count > 0) {
            assert(time_s >= self.frames[self.count - 1].time_s);
        }
        self.frames[self.count] = .{ .time_s = time_s, .value = value, .ease = ease };
        self.count += 1;
    }

    pub fn sample(self: *const Track, time_s: f32) f32 {
        if (self.count == 0) return 0.0;
        if (time_s <= self.frames[0].time_s) return self.frames[0].value;
        const last = self.frames[self.count - 1];
        if (time_s >= last.time_s) return last.value;

        var i: u32 = 0;
        while (i + 1 < self.count) : (i += 1) {
            const a = self.frames[i];
            const b = self.frames[i + 1];
            if (time_s >= a.time_s and time_s <= b.time_s) {
                const span = b.time_s - a.time_s;
                if (span <= 1e-6) return b.value;
                const u = (time_s - a.time_s) / span;
                const e = b.ease.eval(u);
                return a.value + (b.value - a.value) * e;
            }
        }
        return last.value;
    }
};

/// Static-capacity deterministic keyframe choreography timeline.
/// Zero heap allocations, bounded track and keyframe counts, exact f32 playback.
pub const Timeline = struct {
    tracks: [MAX_TRACKS]Track = @splat(.{}),
    track_count: u32 = 0,
    duration_s: f32 = 1.0,
    loop: bool = false,
    cursor_s: f32 = 0.0,

    pub fn reset(self: *Timeline, duration_s: f32, loop: bool) void {
        assert(std.math.isFinite(duration_s) and duration_s > 0.0);
        for (&self.tracks) |*t| t.* = .{};
        self.track_count = 0;
        self.duration_s = duration_s;
        self.loop = loop;
        self.cursor_s = 0.0;
    }

    pub fn addTrack(self: *Timeline, id: u32) error{TracksFull}!*Track {
        if (self.track_count >= MAX_TRACKS) return error.TracksFull;
        const idx = self.track_count;
        self.tracks[idx] = .{ .id = id, .occupied = true };
        self.track_count += 1;
        return &self.tracks[idx];
    }

    pub fn advance(self: *Timeline, dt_s: f32) void {
        assert(std.math.isFinite(dt_s) and dt_s >= 0.0);
        self.cursor_s += dt_s;
        if (self.loop) {
            self.cursor_s = @mod(self.cursor_s, self.duration_s);
        } else if (self.cursor_s > self.duration_s) {
            self.cursor_s = self.duration_s;
        }
    }

    pub fn sample(self: *const Timeline, id: u32) f32 {
        var i: u32 = 0;
        while (i < self.track_count) : (i += 1) {
            if (self.tracks[i].occupied and self.tracks[i].id == id) {
                return self.tracks[i].sample(self.cursor_s);
            }
        }
        return 0.0;
    }
};

test "timeline evaluates eased keyframes deterministically and loops cleanly" {
    var tl: Timeline = .{};
    tl.reset(2.0, true);
    const tr = try tl.addTrack(1);
    try tr.addKeyframe(0.0, 0.0, .linear);
    try tr.addKeyframe(1.0, 100.0, .cubic_in_out);
    try tr.addKeyframe(2.0, 0.0, .expo_out);

    try std.testing.expectApproxEqAbs(@as(f32, 0.0), tl.sample(1), 0.001);
    tl.advance(0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), tl.sample(1), 0.01);
    tl.advance(0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), tl.sample(1), 0.01);
    tl.advance(1.5); // wraps to 0.5s
    try std.testing.expectApproxEqAbs(@as(f32, 50.0), tl.sample(1), 0.01);
}
