const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");

pub const MAX_SHARDS: u32 = 256;
pub const MAX_GRID_DIM: u32 = 11; // 11 * 11 * 2 = 242 <= MAX_SHARDS

comptime {
    assert(MAX_GRID_DIM >= 1);
    assert(MAX_GRID_DIM * MAX_GRID_DIM * 2 <= MAX_SHARDS);
}

fn sanitizeUnit(v: f32) f32 {
    if (!std.math.isFinite(v)) return 0.0;
    return std.math.clamp(v, 0.0, 1.0);
}

/// Deterministic SplitMix64 PRNG for reproducible shatter geometry and kinematics.
pub const SplitMix64 = struct {
    state: u64,

    pub fn init(seed: u64) SplitMix64 {
        return .{ .state = seed };
    }

    pub fn nextU64(self: *SplitMix64) u64 {
        self.state +%= 0x9e3779b97f4a7c15;
        var z = self.state;
        z = (z ^ (z >> 30)) *% 0xbf58476d1ce4e5b9;
        z = (z ^ (z >> 27)) *% 0x94d049bb133111eb;
        return z ^ (z >> 31);
    }

    /// Returns a deterministic float uniformly distributed in [0.0, 1.0).
    pub fn nextF32(self: *SplitMix64) f32 {
        const bits: u32 = @truncate(self.nextU64() >> 40); // 24-bit mantissa precision
        return @as(f32, @floatFromInt(bits)) / 16_777_216.0;
    }

    /// Returns a deterministic float in [min_val, max_val).
    pub fn rangeF32(self: *SplitMix64, min_val: f32, max_val: f32) f32 {
        return min_val + (max_val - min_val) * self.nextF32();
    }
};

/// Single triangular shatter fragment with local vertices relative to its centroid.
pub const Shard = struct {
    alive: bool = false,
    cx: f32 = 0.0,
    cy: f32 = 0.0,
    vx: f32 = 0.0,
    vy: f32 = 0.0,
    angle: f32 = 0.0,
    ang_vel: f32 = 0.0,
    /// Local triangle vertices relative to `(cx, cy)`.
    lx: [3]f32 = .{ 0.0, 0.0, 0.0 },
    ly: [3]f32 = .{ 0.0, 0.0, 0.0 },
    age_s: f32 = 0.0,
    lifetime_s: f32 = 0.65,
    fill_rgba: [4]f32 = .{ 1.0, 1.0, 1.0, 1.0 },
    border_rgba: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },
    border_width: f32 = 0.0,
    node_id: u32 = 0,
};

/// Static-capacity deterministic 2D polygonal shatter solver emitting `Kind.shard` instances.
pub const ShatterBurst = struct {
    shards: [MAX_SHARDS]Shard = @splat(.{}),
    count: u32 = 0,
    gravity: f32 = 920.0,
    drag: f32 = 1.8,

    pub fn reset(self: *ShatterBurst) void {
        for (&self.shards) |*s| s.alive = false;
        self.count = 0;
    }

    /// Subdivides a rectangle into a jittered triangular mesh and launches fragments radially
    /// from the impact point `(impact_x, impact_y)` using `SplitMix64(seed)`.
    /// Clamps `cols`/`rows` to `1..MAX_GRID_DIM` at runtime and sanitizes non-finite inputs.
    pub fn spawnRect(
        self: *ShatterBurst,
        rect_x: f32,
        rect_y: f32,
        rect_w: f32,
        rect_h: f32,
        cols: u32,
        rows: u32,
        impact_x: f32,
        impact_y: f32,
        seed: u64,
        fill_rgba: [4]f32,
        border_rgba: [4]f32,
        border_width: f32,
    ) u32 {
        self.reset();
        const rect_x1 = rect_x + rect_w;
        const rect_y1 = rect_y + rect_h;
        if (!std.math.isFinite(rect_x) or !std.math.isFinite(rect_y) or
            !std.math.isFinite(rect_w) or !std.math.isFinite(rect_h) or
            !std.math.isFinite(rect_x1) or !std.math.isFinite(rect_y1) or
            rect_w <= 1.0 or rect_h <= 1.0)
        {
            return 0;
        }

        const safe_cols: u32 = std.math.clamp(cols, 1, MAX_GRID_DIM);
        const safe_rows: u32 = std.math.clamp(rows, 1, MAX_GRID_DIM);
        const safe_impact_x: f32 = if (std.math.isFinite(impact_x)) impact_x else rect_x + rect_w * 0.5;
        const safe_impact_y: f32 = if (std.math.isFinite(impact_y)) impact_y else rect_y + rect_h * 0.5;
        const safe_fill: [4]f32 = .{
            sanitizeUnit(fill_rgba[0]),
            sanitizeUnit(fill_rgba[1]),
            sanitizeUnit(fill_rgba[2]),
            sanitizeUnit(fill_rgba[3]),
        };
        const safe_border: [4]f32 = .{
            sanitizeUnit(border_rgba[0]),
            sanitizeUnit(border_rgba[1]),
            sanitizeUnit(border_rgba[2]),
            sanitizeUnit(border_rgba[3]),
        };
        const safe_border_width: f32 = if (std.math.isFinite(border_width) and border_width > 0.0) border_width else 0.0;

        var rng = SplitMix64.init(seed);

        // Build jittered interior lattice points on the stack (max 12x12 = 144 points).
        var gx: [(MAX_GRID_DIM + 1) * (MAX_GRID_DIM + 1)]f32 = @splat(0.0);
        var gy: [(MAX_GRID_DIM + 1) * (MAX_GRID_DIM + 1)]f32 = @splat(0.0);
        const stride: u32 = safe_cols + 1;
        const cell_w = rect_w / @as(f32, @floatFromInt(safe_cols));
        const cell_h = rect_h / @as(f32, @floatFromInt(safe_rows));

        var r: u32 = 0;
        while (r <= safe_rows) : (r += 1) {
            var c: u32 = 0;
            while (c <= safe_cols) : (c += 1) {
                var px = if (c == safe_cols) rect_x1 else rect_x + @as(f32, @floatFromInt(c)) * cell_w;
                var py = if (r == safe_rows) rect_y1 else rect_y + @as(f32, @floatFromInt(r)) * cell_h;
                if (c > 0 and c < safe_cols) {
                    px += rng.rangeF32(-cell_w * 0.28, cell_w * 0.28);
                }
                if (r > 0 and r < safe_rows) {
                    py += rng.rangeF32(-cell_h * 0.28, cell_h * 0.28);
                }
                const idx = r * stride + c;
                gx[idx] = px;
                gy[idx] = py;
            }
        }

        const raw_radius_ref = std.math.hypot(rect_w, rect_h) * 0.5;
        const radius_ref = if (std.math.isFinite(raw_radius_ref)) @max(12.0, raw_radius_ref) else 12.0;

        r = 0;
        while (r < safe_rows) : (r += 1) {
            var c: u32 = 0;
            while (c < safe_cols) : (c += 1) {
                const idx00 = r * stride + c;
                const idx10 = r * stride + (c + 1);
                const idx01 = (r + 1) * stride + c;
                const idx11 = (r + 1) * stride + (c + 1);

                const rand_diag = (rng.nextU64() & 1) != 0;
                const diag_flip = chooseQuadDiagonal(
                    gx[idx00],
                    gy[idx00],
                    gx[idx10],
                    gy[idx10],
                    gx[idx11],
                    gy[idx11],
                    gx[idx01],
                    gy[idx01],
                    rand_diag,
                );
                const tris: [2][3]u32 = if (diag_flip)
                    .{ .{ idx00, idx10, idx11 }, .{ idx00, idx11, idx01 } }
                else
                    .{ .{ idx00, idx10, idx01 }, .{ idx10, idx11, idx01 } };

                for (tris) |tri| {
                    if (self.count >= MAX_SHARDS) break;
                    const x0 = gx[tri[0]];
                    const y0 = gy[tri[0]];
                    const x1 = gx[tri[1]];
                    const y1 = gy[tri[1]];
                    const x2 = gx[tri[2]];
                    const y2 = gy[tri[2]];

                    const cx = x0 / 3.0 + x1 / 3.0 + x2 / 3.0;
                    const cy = y0 / 3.0 + y1 / 3.0 + y2 / 3.0;
                    if (!std.math.isFinite(cx) or !std.math.isFinite(cy)) continue;

                    const dx = cx - safe_impact_x;
                    const dy = cy - safe_impact_y;
                    const dist = if (std.math.isFinite(dx) and std.math.isFinite(dy))
                        std.math.hypot(dx, dy)
                    else
                        0.0;
                    const valid_dir = std.math.isFinite(dist) and dist > 1e-3;
                    const dir_x = if (valid_dir) dx / dist else rng.rangeF32(-1.0, 1.0);
                    const dir_y = if (valid_dir) dy / dist else rng.rangeF32(-1.0, 1.0);
                    const proximity = if (std.math.isFinite(dist))
                        std.math.clamp(1.25 - (dist / radius_ref) * 0.65, 0.35, 1.25)
                    else
                        0.35;
                    const speed = rng.rangeF32(160.0, 420.0) * proximity;

                    // Subtle deterministic tint variation per shard for faceted sparkle.
                    const lum_delta = rng.rangeF32(-0.08, 0.08);
                    const shard_fill: [4]f32 = .{
                        std.math.clamp(safe_fill[0] + lum_delta, 0.0, 1.0),
                        std.math.clamp(safe_fill[1] + lum_delta, 0.0, 1.0),
                        std.math.clamp(safe_fill[2] + lum_delta, 0.0, 1.0),
                        safe_fill[3],
                    };

                    self.shards[self.count] = .{
                        .alive = true,
                        .cx = cx,
                        .cy = cy,
                        .vx = dir_x * speed + rng.rangeF32(-45.0, 45.0),
                        .vy = dir_y * speed - rng.rangeF32(60.0, 170.0),
                        .angle = 0.0,
                        .ang_vel = rng.rangeF32(-11.0, 11.0),
                        .lx = .{ x0 - cx, x1 - cx, x2 - cx },
                        .ly = .{ y0 - cy, y1 - cy, y2 - cy },
                        .age_s = 0.0,
                        .lifetime_s = rng.rangeF32(0.48, 0.88),
                        .fill_rgba = shard_fill,
                        .border_rgba = safe_border,
                        .border_width = safe_border_width,
                        .node_id = self.count + 1,
                    };
                    self.count += 1;
                }
            }
        }
        return self.count;
    }

    /// Advances all alive shards deterministically by `dt_ns` nanoseconds.
    /// Returns `true` if at least one shard remains active.
    pub fn step(self: *ShatterBurst, dt_ns: u64) bool {
        if (self.count == 0) return false;
        const clamped_ns: u64 = @min(dt_ns, 100_000_000);
        const dt: f32 = @as(f32, @floatFromInt(clamped_ns)) / 1_000_000_000.0;
        const safe_drag: f32 = if (std.math.isFinite(self.drag) and self.drag > 0.0) self.drag else 0.0;
        const safe_gravity: f32 = if (std.math.isFinite(self.gravity)) self.gravity else 0.0;
        const damp: f32 = if (dt > 0.0) @exp(-safe_drag * dt) else 1.0;

        var any_alive = false;
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            const s = &self.shards[i];
            if (!s.alive) continue;
            s.age_s += dt;
            if (s.age_s >= s.lifetime_s) {
                s.alive = false;
                continue;
            }
            s.vx *= damp;
            s.vy = s.vy * damp + safe_gravity * dt;
            s.cx += s.vx * dt;
            s.cy += s.vy * dt;
            s.angle += s.ang_vel * dt;
            any_alive = true;
        }
        return any_alive;
    }

    pub fn activeCount(self: *const ShatterBurst) u32 {
        var n: u32 = 0;
        var i: u32 = 0;
        while (i < self.count) : (i += 1) {
            if (self.shards[i].alive) n += 1;
        }
        return n;
    }

    /// Emits `Kind.shard` instances for all currently alive shards into `out`.
    pub fn emitInstances(self: *const ShatterBurst, out: []instance.Instance, z_base: u32) usize {
        var written: usize = 0;
        var i: u32 = 0;
        while (i < self.count and written < out.len) : (i += 1) {
            const s = &self.shards[i];
            if (!s.alive) continue;

            const t = std.math.clamp(s.age_s / @max(0.01, s.lifetime_s), 0.0, 1.0);
            const alpha_scale = (1.0 - t) * (1.0 - t);
            if (alpha_scale <= 0.002) continue;

            const ca = @cos(s.angle);
            const sa = @sin(s.angle);
            const x0 = s.cx + s.lx[0] * ca - s.ly[0] * sa;
            const y0 = s.cy + s.lx[0] * sa + s.ly[0] * ca;
            const x1 = s.cx + s.lx[1] * ca - s.ly[1] * sa;
            const y1 = s.cy + s.lx[1] * sa + s.ly[1] * ca;
            const x2 = s.cx + s.lx[2] * ca - s.ly[2] * sa;
            const y2 = s.cy + s.lx[2] * sa + s.ly[2] * ca;
            if (!std.math.isFinite(x0) or !std.math.isFinite(y0) or
                !std.math.isFinite(x1) or !std.math.isFinite(y1) or
                !std.math.isFinite(x2) or !std.math.isFinite(y2))
            {
                continue;
            }

            out[written] = .{
                .rect = .{ x0, y0, x1, y1 },
                .radii = .{ x2, y2, 0.0, 0.0 },
                .fill_rgba = .{
                    s.fill_rgba[0],
                    s.fill_rgba[1],
                    s.fill_rgba[2],
                    std.math.clamp(s.fill_rgba[3] * alpha_scale, 0.0, 1.0),
                },
                .border_rgba = .{
                    s.border_rgba[0],
                    s.border_rgba[1],
                    s.border_rgba[2],
                    std.math.clamp(s.border_rgba[3] * alpha_scale, 0.0, 1.0),
                },
                .border_width = s.border_width,
                .kind = @backingInt(instance.Kind.shard),
                .node_id = s.node_id,
                .z_order = z_base + @as(u32, @intCast(written)),
            };
            out[written].assertValid();
            written += 1;
        }
        return written;
    }
};

fn triCross2D(ax: f32, ay: f32, bx: f32, by: f32, cx: f32, cy: f32) f32 {
    return (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);
}

/// Picks the interior diagonal for concave jittered quads while preserving `rand_diag`
/// when both diagonals produce positively oriented screen-space triangles (convex quads).
fn chooseQuadDiagonal(
    x00: f32,
    y00: f32,
    x10: f32,
    y10: f32,
    x11: f32,
    y11: f32,
    x01: f32,
    y01: f32,
    rand_diag: bool,
) bool {
    const diag_a_valid = triCross2D(x00, y00, x10, y10, x11, y11) > 0.0 and
        triCross2D(x00, y00, x11, y11, x01, y01) > 0.0;
    const diag_b_valid = triCross2D(x00, y00, x10, y10, x01, y01) > 0.0 and
        triCross2D(x10, y10, x11, y11, x01, y01) > 0.0;
    if (diag_a_valid and !diag_b_valid) return true;
    if (diag_b_valid and !diag_a_valid) return false;
    return rand_diag;
}

test "ShatterBurst is bit-deterministic for identical seeds and settles cleanly" {
    var a: ShatterBurst = .{};
    var b: ShatterBurst = .{};

    const na = a.spawnRect(40, 40, 80, 80, 4, 4, 80, 80, 0xCAFE_BABE_1234_5678, .{ 0.9, 0.4, 0.2, 1.0 }, .{ 1.0, 0.9, 0.7, 0.8 }, 1.0);
    const nb = b.spawnRect(40, 40, 80, 80, 4, 4, 80, 80, 0xCAFE_BABE_1234_5678, .{ 0.9, 0.4, 0.2, 1.0 }, .{ 1.0, 0.9, 0.7, 0.8 }, 1.0);
    try std.testing.expectEqual(@as(u32, 32), na);
    try std.testing.expectEqual(na, nb);

    var frame: u32 = 0;
    while (frame < 12) : (frame += 1) {
        try std.testing.expect(a.step(16_666_666));
        try std.testing.expect(b.step(16_666_666));
    }

    var inst_a: [64]instance.Instance = @splat(.{});
    var inst_b: [64]instance.Instance = @splat(.{});
    const ca = a.emitInstances(&inst_a, 10);
    const cb = b.emitInstances(&inst_b, 10);
    try std.testing.expectEqual(ca, cb);
    try std.testing.expect(ca == 32);
    try std.testing.expectEqualSlices(u8, std.mem.sliceAsBytes(inst_a[0..ca]), std.mem.sliceAsBytes(inst_b[0..cb]));

    // Advance past max lifetime (0.88s) and verify clean idle termination.
    var tail: u32 = 0;
    while (tail < 80) : (tail += 1) {
        _ = a.step(16_666_666);
    }
    try std.testing.expectEqual(@as(u32, 0), a.activeCount());
    try std.testing.expect(!a.step(16_666_666));
}

test "ShatterBurst clamps zero and oversized grid dimensions at runtime" {
    var burst: ShatterBurst = .{};
    var out: [MAX_SHARDS]instance.Instance = @splat(.{});

    // Oversized dimensions (11x12 would index 155 > 144 without runtime clamping).
    const n_over = burst.spawnRect(10, 10, 120, 120, 11, 12, 70, 70, 0x1234, .{ 0.8, 0.3, 0.2, 1.0 }, .{ 1, 1, 1, 0.5 }, 1.0);
    try std.testing.expectEqual(MAX_GRID_DIM * MAX_GRID_DIM * 2, n_over);
    try std.testing.expect(burst.step(16_666_666));
    try std.testing.expectEqual(@as(usize, MAX_GRID_DIM * MAX_GRID_DIM * 2), burst.emitInstances(&out, 0));

    // Zero dimensions clamp to 1x1 (2 shards) without dividing by zero.
    const n_zero = burst.spawnRect(10, 10, 120, 120, 0, 0, 70, 70, 0x5678, .{ 0.2, 0.8, 0.4, 1.0 }, .{ 0, 0, 0, 0 }, 0.0);
    try std.testing.expectEqual(@as(u32, 2), n_zero);
    try std.testing.expect(burst.step(16_666_666));
    try std.testing.expectEqual(@as(usize, 2), burst.emitInstances(&out, 0));
}

test "ShatterBurst sanitizes non-finite impact coordinates, border width, and colors" {
    const inf = std.math.inf(f32);
    const nan = std.math.nan(f32);

    var burst: ShatterBurst = .{};
    var out: [32]instance.Instance = @splat(.{});

    // Non-finite rect returns 0 shards cleanly.
    try std.testing.expectEqual(
        @as(u32, 0),
        burst.spawnRect(nan, 10, 80, 80, 2, 2, 50, 50, 1, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0),
    );

    // Infinite / NaN impact, border_width, and color channels produce valid finite shards.
    const count = burst.spawnRect(
        20,
        20,
        80,
        60,
        3,
        3,
        inf,
        -inf,
        0xDEAD_BEEF,
        .{ nan, 1.5, -0.5, 1.0 },
        .{ inf, nan, 0.5, -1.0 },
        inf,
    );
    try std.testing.expectEqual(@as(u32, 18), count);
    try std.testing.expect(burst.step(16_666_666));
    const emitted = burst.emitInstances(&out, 0);
    try std.testing.expectEqual(@as(usize, 18), emitted);
    for (out[0..emitted]) |inst| {
        try std.testing.expect(inst.isValid());
        try std.testing.expectEqual(@as(f32, 0.0), inst.border_width);
    }
}

test "chooseQuadDiagonal picks interior diagonal for concave quads and preserves rand_diag for convex" {
    // Convex unit square: preserves seeded random choice.
    try std.testing.expect(chooseQuadDiagonal(0, 0, 1, 0, 1, 1, 0, 1, true));
    try std.testing.expect(!chooseQuadDiagonal(0, 0, 1, 0, 1, 1, 0, 1, false));

    // Concave quad with reflex corner at p11=(0.2, 0.2): must split along p00-p11 (true).
    try std.testing.expect(chooseQuadDiagonal(0, 0, 1, 0, 0.2, 0.2, 0, 1, false));
    try std.testing.expect(chooseQuadDiagonal(0, 0, 1, 0, 0.2, 0.2, 0, 1, true));

    // Concave quad with reflex corner at p10=(0.2, 0.8): must split along p10-p01 (false).
    try std.testing.expect(!chooseQuadDiagonal(0, 0, 0.2, 0.8, 1, 1, 0, 1, true));
    try std.testing.expect(!chooseQuadDiagonal(0, 0, 0.2, 0.8, 1, 1, 0, 1, false));
}

test "ShatterBurst rejects overflowing rectangle extents and guards huge-coordinate centroids" {
    var burst: ShatterBurst = .{};
    var out: [32]instance.Instance = @splat(.{});

    // Individually finite extents whose sum overflows f32 must return 0 cleanly.
    try std.testing.expectEqual(
        @as(u32, 0),
        burst.spawnRect(1.0e38, 10.0, 3.0e38, 80.0, 3, 3, 50.0, 50.0, 1, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0),
    );
    try std.testing.expectEqual(
        @as(u32, 0),
        burst.spawnRect(10.0, 1.0e38, 80.0, 3.0e38, 3, 3, 50.0, 50.0, 2, .{ 1, 1, 1, 1 }, .{ 0, 0, 0, 0 }, 0),
    );

    // Large finite extents where x0 + x1 + x2 would overflow f32 must still emit only valid finite shards.
    const count = burst.spawnRect(
        2.0e38,
        2.0e38,
        1.0e38,
        1.0e38,
        2,
        2,
        2.5e38,
        2.5e38,
        0x1234_5678,
        .{ 0.8, 0.5, 0.2, 1.0 },
        .{ 1.0, 1.0, 1.0, 0.5 },
        1.0,
    );
    try std.testing.expectEqual(@as(u32, 8), count);
    try std.testing.expect(burst.step(16_666_666));
    const emitted = burst.emitInstances(&out, 0);
    for (out[0..emitted]) |inst| {
        try std.testing.expect(inst.isValid());
    }
}
