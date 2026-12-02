const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const kit = @import("kit.zig");

pub const MAX_PARTICLES: u32 = 256;

pub const Particle = struct {
    alive: bool = false,
    x: f32 = 0.0,
    y: f32 = 0.0,
    vx: f32 = 0.0,
    vy: f32 = 0.0,
    age_s: f32 = 0.0,
    life_s: f32 = 1.0,
    radius: f32 = 4.0,
    color: theme.Color = .{ 0.22, 0.74, 0.97, 1.0 },
};

/// Static-capacity deterministic particle and ambient field emitter.
/// Uses SplitMix64 seeded PRNG so every burst and frame step is bit-exact and reproducible.
/// Zero recursion, zero heap allocations.
pub const ParticleField = struct {
    particles: [MAX_PARTICLES]Particle = @splat(.{}),
    active_count: u32 = 0,
    rng_state: u64 = 0x9E3779B97F4A7C15,
    drag: f32 = 1.8,
    gravity_y: f32 = -18.0,

    pub fn reset(self: *ParticleField, seed: u64) void {
        for (&self.particles) |*p| p.* = .{};
        self.active_count = 0;
        self.rng_state = if (seed == 0) 0x9E3779B97F4A7C15 else seed;
    }

    pub fn spawnBurst(
        self: *ParticleField,
        cx: f32,
        cy: f32,
        count: u32,
        min_speed: f32,
        max_speed: f32,
        base_radius: f32,
        life_s: f32,
        palette: []const theme.Color,
    ) u32 {
        assert(palette.len >= 1);
        assert(life_s > 0.0);
        var spawned: u32 = 0;
        var i: u32 = 0;
        while (i < MAX_PARTICLES and spawned < count) : (i += 1) {
            if (!self.particles[i].alive) {
                const angle = self.nextFloat01() * std.math.pi * 2.0;
                const speed = min_speed + self.nextFloat01() * (max_speed - min_speed);
                const jitter_r = base_radius * (0.7 + 0.6 * self.nextFloat01());
                const jitter_life = life_s * (0.75 + 0.5 * self.nextFloat01());
                const col_idx = @as(usize, @intCast(self.nextU64() % palette.len));

                self.particles[i] = .{
                    .alive = true,
                    .x = cx + (self.nextFloat01() - 0.5) * 14.0,
                    .y = cy + (self.nextFloat01() - 0.5) * 14.0,
                    .vx = @cos(angle) * speed,
                    .vy = @sin(angle) * speed,
                    .age_s = 0.0,
                    .life_s = jitter_life,
                    .radius = jitter_r,
                    .color = palette[col_idx],
                };
                self.active_count += 1;
                spawned += 1;
            }
        }
        return spawned;
    }

    pub fn step(self: *ParticleField, dt_s: f32) void {
        assert(std.math.isFinite(dt_s) and dt_s >= 0.0);
        const damp = @max(0.0, 1.0 - self.drag * dt_s);
        var alive: u32 = 0;
        var i: u32 = 0;
        while (i < MAX_PARTICLES) : (i += 1) {
            var p = &self.particles[i];
            if (!p.alive) continue;
            p.age_s += dt_s;
            if (p.age_s >= p.life_s) {
                p.alive = false;
                continue;
            }
            p.vy += self.gravity_y * dt_s;
            p.vx *= damp;
            p.vy *= damp;
            p.x += p.vx * dt_s;
            p.y += p.vy * dt_s;
            alive += 1;
        }
        self.active_count = alive;
    }

    pub fn emit(self: *const ParticleField, ui: *kit.DrawBuilder) !void {
        var i: u32 = 0;
        while (i < MAX_PARTICLES) : (i += 1) {
            const p = &self.particles[i];
            if (!p.alive) continue;
            const u = std.math.clamp(p.age_s / p.life_s, 0.0, 1.0);
            const alpha = @sin(u * std.math.pi); // Smooth fade-in and fade-out
            const r = p.radius * (1.0 - 0.35 * u);

            // Soft additive halo + crisp core dot.
            const halo_r = r * 3.8;
            try ui.push(.{
                .rect = .{ p.x - halo_r, p.y - halo_r, halo_r * 2.0, halo_r * 2.0 },
                .radii = .{ r * 0.9, r * 2.4, 0.0, 0.0 },
                .fill_rgba = .{ p.color[0], p.color[1], p.color[2], alpha * 0.34 },
                .kind = @backingInt(instance.Kind.glow),
            });
            try ui.push(.{
                .rect = .{ p.x - r, p.y - r, r * 2.0, r * 2.0 },
                .radii = .{ r, r, r, r },
                .fill_rgba = .{ p.color[0], p.color[1], p.color[2], alpha * 0.92 },
            });
        }
    }

    fn nextU64(self: *ParticleField) u64 {
        self.rng_state +%= 0x9E3779B97F4A7C15;
        var z = self.rng_state;
        z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
        z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
        return z ^ (z >> 31);
    }

    fn nextFloat01(self: *ParticleField) f32 {
        const v = self.nextU64() >> 40; // 24 bits
        return @as(f32, @floatFromInt(v)) / 16777216.0;
    }
};

test "particle field spawns deterministic bursts, steps kinematics, and expires particles" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.* = .{};
    ga.reset();

    const dark = theme.resolve(true);
    const pal = [_]theme.Color{ dark.accent, dark.success };

    var pf1: ParticleField = .{};
    pf1.reset(42);
    _ = pf1.spawnBurst(200, 150, 16, 20.0, 80.0, 4.0, 1.0, &pal);
    pf1.step(0.25);

    var pf2: ParticleField = .{};
    pf2.reset(42);
    _ = pf2.spawnBurst(200, 150, 16, 20.0, 80.0, 4.0, 1.0, &pal);
    pf2.step(0.25);

    try std.testing.expectEqual(@as(u32, 16), pf1.active_count);
    try std.testing.expectEqual(pf1.particles[0].x, pf2.particles[0].x);
    try std.testing.expectEqual(pf1.particles[0].y, pf2.particles[0].y);

    var buf: [128]instance.Instance = @splat(.{});
    var ui = kit.DrawBuilder.init(&buf, dark, ga);
    try pf1.emit(&ui);
    try std.testing.expectEqual(@as(usize, 32), ui.slice().len);

    pf1.step(2.0);
    try std.testing.expectEqual(@as(u32, 0), pf1.active_count);
}

test "particle field halo glow instances carry centered non-zero rectangle bounds" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.* = .{};
    ga.reset();

    const dark = theme.resolve(true);
    const pal = [_]theme.Color{dark.accent};
    var pf: ParticleField = .{};
    pf.reset(77);
    _ = pf.spawnBurst(100, 100, 4, 10.0, 20.0, 4.0, 1.0, &pal);
    pf.step(0.25);

    var buf: [32]instance.Instance = @splat(.{});
    var ui = kit.DrawBuilder.init(&buf, dark, ga);
    try pf.emit(&ui);

    var glow_count: usize = 0;
    for (ui.slice()) |inst| {
        if (inst.kind == @backingInt(instance.Kind.glow)) {
            glow_count += 1;
            try std.testing.expect(inst.rect[2] > 0.0);
            try std.testing.expect(inst.rect[3] > 0.0);
        }
    }
    try std.testing.expect(glow_count == 4);
}
