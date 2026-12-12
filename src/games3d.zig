//! Deterministic 3D game simulation kernel for Burin:
//! 0. Aether Ball 3D — 4P lockstep Mediterranean marble sky-island knock-off + orb arena
//! 1. Pixel Chase 3D — Neon city-block arcade car chase with pellets, Power Pellets & 3 AI Voxel Ghosts
//! 2. Sanctum Arena FPS — First-person arena shooter vs 3 AI combatants with jump, mouse-look & pause
//! Fixed-step physics, zero heap allocations, zero recursion, bit-exact replay parity.

const std = @import("std");
const assert = std.debug.assert;

pub const PLAYER_COUNT: usize = 4;
pub const STATE_F32_LEN: usize = 64;

pub const GameKind = enum(u8) {
    aether_ball = 0,
    pixel_chase = 1,
    sanctum_fps = 2,
};

/// Fixed-width input bitmask per tick.
pub const InputBits = packed struct(u8) {
    left: bool = false,
    right: bool = false,
    up: bool = false,
    down: bool = false,
    action: bool = false, // Turbo Slam / Nitro Boost / Fire Weapon
    turn_left: bool = false,
    turn_right: bool = false,
    jump: bool = false, // Space Jump in FPS
};

pub const PlayerState = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    vx: f32 = 0,
    vy: f32 = 0,
    vz: f32 = 0,
    angle: f32 = 0,
    boost: f32 = 1.0,
    action_ttl: f32 = 0.0, // Slam flash / Invuln / Hit-flash
    fire_cd: f32 = 0.0,
    hp: f32 = 100.0,
    last_hitter: i8 = -1,
    score: u32 = 0,
};

pub const GameSim = struct {
    kind: GameKind = .sanctum_fps,
    tick: u32 = 0,
    time_s: f32 = 0.0,
    paused: bool = false,
    players: [PLAYER_COUNT]PlayerState = @splat(.{}),
    // Shared objective / chase / arena state:
    obj_x: f32 = 0.0,
    obj_y: f32 = 0.0,
    obj_z: f32 = 0.0,
    // Mode-specific scalars:
    // Aether: aux0=island_r
    // Pixel Chase: aux0=power_timer, aux1=wave, pellet_mask=25-bit grid
    aux0: f32 = 0.0,
    aux1: f32 = 0.0,
    pellet_mask: u32 = 0x1FFFFFF,
    pellets_left: u32 = 25,
    chase_lives: u32 = 3,
    chase_wave: u32 = 1,
    // Arena FPS state:
    fps_x: f32 = 0.0,
    fps_y: f32 = 0.0,
    fps_vy: f32 = 0.0,
    fps_z: f32 = -10.5,
    fps_yaw: f32 = 0.0,
    fps_pitch: f32 = 0.0,
    fps_recoil: f32 = 0.0,
    fps_muzzle: f32 = 0.0,
    fps_hit_ttl: f32 = 0.0,
    fps_hurt_ttl: f32 = 0.0,
    fps_fire_cd: f32 = 0.0,
    fps_hp: f32 = 100.0,
    fps_kills: u32 = 0,
    fps_deaths: u32 = 0,
    fps_score: u32 = 0,
    fps_bob: f32 = 0.0,
    /// Packed flat f32 uniform array exported directly to WebGL2 shaders (uS[0..7]).
    gpu_uniforms: [STATE_F32_LEN]f32 = @splat(0.0),

    pub fn reset(self: *GameSim, kind: GameKind) void {
        self.kind = kind;
        self.tick = 0;
        self.time_s = 0.0;
        self.paused = false;
        self.aux0 = 0.0;
        self.aux1 = 0.0;
        self.obj_x = 0.0;
        self.obj_y = 0.0;
        self.obj_z = 0.0;
        self.pellet_mask = 0x1FFFFFF;
        self.pellets_left = 25;
        self.chase_lives = 3;
        self.chase_wave = 1;
        self.fps_x = 0.0;
        self.fps_y = 0.0;
        self.fps_vy = 0.0;
        self.fps_z = -10.5;
        self.fps_yaw = 0.0;
        self.fps_pitch = 0.0;
        self.fps_recoil = 0.0;
        self.fps_muzzle = 0.0;
        self.fps_hit_ttl = 0.0;
        self.fps_hurt_ttl = 0.0;
        self.fps_fire_cd = 0.0;
        self.fps_hp = 100.0;
        self.fps_kills = 0;
        self.fps_deaths = 0;
        self.fps_score = 0;
        self.fps_bob = 0.0;

        switch (kind) {
            .aether_ball => {
                self.aux0 = 6.8;
                const sp = [4][2]f32{ .{ -3.0, 2.2 }, .{ 3.0, 2.2 }, .{ -3.0, -2.2 }, .{ 3.0, -2.2 } };
                var i: usize = 0;
                while (i < PLAYER_COUNT) : (i += 1) {
                    self.players[i] = .{
                        .x = sp[i][0],
                        .y = 0.62,
                        .z = sp[i][1],
                        .boost = 1.0,
                        .last_hitter = -1,
                    };
                }
                self.obj_x = 0.0;
                self.obj_y = 0.82;
                self.obj_z = 0.0;
            },
            .pixel_chase => {
                // Player 0 = Turbo Sports Car on central south avenue facing north (+Z)
                self.players[0] = .{
                    .x = 0.0,
                    .y = 0.38,
                    .z = -6.4,
                    .vx = 0.0,
                    .angle = 0.0, // 0 = +Z
                    .boost = 1.0,
                    .hp = 3.0,
                    .score = 0,
                };
                // 3 AI Voxel Ghosts patrolling upper neon city avenues
                const g_sp = [3][2]f32{ .{ -6.4, 6.4 }, .{ 6.4, 6.4 }, .{ 0.0, 12.8 } };
                const g_ang = [3]f32{ 1.57, -1.57, 3.14 };
                var i: usize = 0;
                while (i < 3) : (i += 1) {
                    self.players[i + 1] = .{
                        .x = g_sp[i][0],
                        .y = 0.95,
                        .z = g_sp[i][1],
                        .angle = g_ang[i],
                        .boost = 1.0,
                        .hp = 100.0,
                    };
                }
                self.pellet_mask = 0x1FFFFFF;
                self.pellets_left = 25;
                self.chase_lives = 3;
                self.chase_wave = 1;
                self.aux0 = 0.0; // power mode timer
            },
            .sanctum_fps => {
                self.fps_x = 0.0;
                self.fps_z = -19.5;
                self.fps_y = 0.0;
                // 3 Active AI Arena Combatants (VEX, KORA, NIX) across the 48x56m Multi-Level Courtyard
                const starts = [3][2]f32{ .{ -14.0, 6.0 }, .{ 14.0, 8.0 }, .{ 0.0, 16.5 } };
                var i: usize = 0;
                while (i < 3) : (i += 1) {
                    self.players[i] = .{
                        .x = starts[i][0],
                        .y = getArenaFloorY(starts[i][0], starts[i][1]),
                        .z = starts[i][1],
                        .hp = 100.0,
                        .fire_cd = 1.2 + @as(f32, @floatFromInt(i)) * 0.45,
                        .angle = 3.14,
                        .score = 0,
                    };
                }
                self.players[3] = .{};
            },
        }
        self.packUniforms();
    }

    pub fn addFpsLook(self: *GameSim, dyaw: f32, dpitch: f32) void {
        if (self.kind != .sanctum_fps or self.paused) return;
        self.fps_yaw += dyaw;
        self.fps_pitch = std.math.clamp(self.fps_pitch + dpitch, -0.58, 0.58);
        self.packUniforms();
    }

    pub fn step(self: *GameSim, dt_raw: f32, p0_input: InputBits, p0_manual: bool) void {
        assert(std.math.isFinite(dt_raw) and dt_raw >= 0.0);
        if (self.paused) {
            self.packUniforms();
            return;
        }
        const dt = @min(dt_raw, 0.05);
        self.tick += 1;
        self.time_s += dt;

        switch (self.kind) {
            .aether_ball => self.stepAetherBall(dt, p0_input, p0_manual),
            .pixel_chase => self.stepPixelChase(dt, p0_input, p0_manual),
            .sanctum_fps => self.stepSanctumFps(dt, p0_input, p0_manual),
        }
        self.packUniforms();
    }

    fn stepAetherBall(self: *GameSim, dt: f32, p0_in: InputBits, p0_manual: bool) void {
        const island_r: f32 = self.aux0;
        const sphere_r: f32 = 0.62;
        self.obj_y = 0.82 + 0.16 * @sin(self.time_s * 3.2);

        var i: usize = 0;
        while (i < PLAYER_COUNT) : (i += 1) {
            var p = &self.players[i];
            if (p.action_ttl > 0.0) p.action_ttl = @max(0.0, p.action_ttl - dt);
            p.boost = @min(1.0, p.boost + dt * 0.30);

            const dist_center = @sqrt(p.x * p.x + p.z * p.z);
            if (dist_center > island_r + 0.15 or p.y < 0.55) {
                p.vy -= 22.0 * dt;
                p.y += p.vy * dt;
                p.x += p.vx * dt;
                p.z += p.vz * dt;
                if (p.y < -6.5) {
                    if (p.last_hitter >= 0 and p.last_hitter < @as(i8, PLAYER_COUNT) and @as(usize, @intCast(p.last_hitter)) != i) {
                        self.players[@intCast(p.last_hitter)].score += 1;
                    }
                    const ang = @as(f32, @floatFromInt(self.tick)) * 0.73 + @as(f32, @floatFromInt(i)) * 1.57;
                    p.x = @cos(ang) * 2.4;
                    p.z = @sin(ang) * 2.4;
                    p.y = 0.62;
                    p.vx = 0.0;
                    p.vy = 0.0;
                    p.vz = 0.0;
                    p.last_hitter = -1;
                }
                continue;
            }

            var ax: f32 = 0.0;
            var az: f32 = 0.0;
            var want_slam = false;
            if (i == 0 and p0_manual) {
                if (p0_in.left) ax -= 24.0;
                if (p0_in.right) ax += 24.0;
                if (p0_in.up) az -= 24.0;
                if (p0_in.down) az += 24.0;
                want_slam = p0_in.action;
            } else {
                const target_rival = (i + 1 + (self.tick / 180)) % PLAYER_COUNT;
                const chase_orb = (i % 2 == 0) or ((self.tick / 120 + i) % 2 == 0);
                const tx = if (chase_orb) self.obj_x else self.players[target_rival].x;
                const tz = if (chase_orb) self.obj_z else self.players[target_rival].z;
                const dx = tx - p.x;
                const dz = tz - p.z;
                const d = @sqrt(dx * dx + dz * dz + 0.01);
                ax = (dx / d) * 12.5;
                az = (dz / d) * 12.5;
                if (dist_center > island_r - 1.4) {
                    ax -= (p.x / @max(0.1, dist_center)) * 14.0;
                    az -= (p.z / @max(0.1, dist_center)) * 14.0;
                }
                if (!chase_orb and d < 2.2 and p.boost >= 0.7) want_slam = true;
            }

            if (want_slam and p.boost >= 0.45 and p.action_ttl <= 0.0) {
                const spd = @sqrt(p.vx * p.vx + p.vz * p.vz);
                if (spd > 0.2) {
                    p.vx += (p.vx / spd) * 7.8;
                    p.vz += (p.vz / spd) * 7.8;
                } else if (ax * ax + az * az > 0.1) {
                    const al = @sqrt(ax * ax + az * az);
                    p.vx += (ax / al) * 7.8;
                    p.vz += (az / al) * 7.8;
                }
                p.boost -= 0.45;
                p.action_ttl = 0.35;
            }

            p.vx = (p.vx + ax * dt) * 0.94;
            p.vz = (p.vz + az * dt) * 0.94;
            p.x += p.vx * dt;
            p.z += p.vz * dt;
            p.y = sphere_r;
            p.vy = 0.0;

            const odx = self.obj_x - p.x;
            const odz = self.obj_z - p.z;
            if (odx * odx + odz * odz < (sphere_r + 0.48) * (sphere_r + 0.48)) {
                p.score += 1;
                p.boost = 1.0;
                const next_a = self.time_s * 2.1 + @as(f32, @floatFromInt(self.tick)) * 0.37;
                const next_r = 2.0 + @mod(@as(f32, @floatFromInt(self.tick * 13)), 3.2);
                self.obj_x = @cos(next_a) * next_r;
                self.obj_z = @sin(next_a) * next_r;
            }
        }

        var a: usize = 0;
        while (a < PLAYER_COUNT) : (a += 1) {
            var b: usize = a + 1;
            while (b < PLAYER_COUNT) : (b += 1) {
                if (self.players[a].y < 0.5 or self.players[b].y < 0.5) continue;
                const dx = self.players[b].x - self.players[a].x;
                const dz = self.players[b].z - self.players[a].z;
                const d2 = dx * dx + dz * dz;
                const min_d = sphere_r * 2.0;
                if (d2 < min_d * min_d and d2 > 1e-5) {
                    const d = @sqrt(d2);
                    const nx = dx / d;
                    const nz = dz / d;
                    const overlap = (min_d - d) * 0.52;
                    self.players[a].x -= nx * overlap;
                    self.players[a].z -= nz * overlap;
                    self.players[b].x += nx * overlap;
                    self.players[b].z += nz * overlap;

                    const rvx = self.players[b].vx - self.players[a].vx;
                    const rvz = self.players[b].vz - self.players[a].vz;
                    const vn = rvx * nx + rvz * nz;
                    if (vn < 0.0) {
                        const imp = -vn * 1.25;
                        const slam_a: f32 = if (self.players[a].action_ttl > 0.0) 6.8 else 0.0;
                        const slam_b: f32 = if (self.players[b].action_ttl > 0.0) 6.8 else 0.0;
                        self.players[a].vx -= nx * (imp + slam_b);
                        self.players[a].vz -= nz * (imp + slam_b);
                        self.players[b].vx += nx * (imp + slam_a);
                        self.players[b].vz += nz * (imp + slam_a);
                        self.players[a].last_hitter = @intCast(b);
                        self.players[b].last_hitter = @intCast(a);
                    }
                }
            }
        }
    }

    /// Resolve smooth wall-sliding against the 16 neon city skyscraper blocks (4x4 lattice) + outer wall.
    fn resolveCityCollision(px: *f32, pz: *f32, radius: f32) void {
        const bound: f32 = 14.1 - radius;
        px.* = std.math.clamp(px.*, -bound, bound);
        pz.* = std.math.clamp(pz.*, -bound, bound);

        // Skyscrapers sit at (+-3.2, +-3.2), (+-9.6, +-3.2), (+-3.2, +-9.6), (+-9.6, +-9.6) with half-width 1.85.
        const centers = [4]f32{ -9.6, -3.2, 3.2, 9.6 };
        const half_w: f32 = 1.85 + radius;
        for (centers) |bx| {
            const dx = px.* - bx;
            if (@abs(dx) >= half_w) continue;
            for (centers) |bz| {
                const dz = pz.* - bz;
                if (@abs(dz) >= half_w) continue;
                const ox = half_w - @abs(dx);
                const oz = half_w - @abs(dz);
                if (ox < oz) {
                    px.* = if (dx >= 0.0) bx + half_w else bx - half_w;
                } else {
                    pz.* = if (dz >= 0.0) bz + half_w else bz - half_w;
                }
            }
        }
    }

    /// Pixel Chase 3D: Drive a 3D Turbo Sports Car through a neon city Pac-Man maze, eating glowing
    /// pellets & Power Pellets while outrunning (or ramming!) 3 giant AI Voxel Ghosts!
    fn stepPixelChase(self: *GameSim, dt: f32, p0_in: InputBits, p0_manual: bool) void {
        if (self.aux0 > 0.0) self.aux0 = @max(0.0, self.aux0 - dt); // Power Mode countdown
        var car = &self.players[0];
        if (car.action_ttl > 0.0) car.action_ttl = @max(0.0, car.action_ttl - dt);

        var throttle: f32 = 0.0;
        var steer: f32 = 0.0;
        var nitro: bool = false;

        if (p0_manual) {
            if (p0_in.up) throttle += 1.0;
            if (p0_in.down) throttle -= 0.75;
            if (p0_in.left) steer -= 1.0;
            if (p0_in.right) steer += 1.0;
            nitro = p0_in.action and car.boost > 0.08;
        } else {
            // Smooth autopilot demo driving along the neon avenues toward nearest remaining pellet.
            var best_d2: f32 = 1e9;
            var tx: f32 = 0.0;
            var tz: f32 = 6.4;
            var iz: u32 = 0;
            while (iz < 5) : (iz += 1) {
                var ix: u32 = 0;
                while (ix < 5) : (ix += 1) {
                    const bit: u5 = @intCast(iz * 5 + ix);
                    if ((self.pellet_mask & (@as(u32, 1) << bit)) == 0) continue;
                    const px = (@as(f32, @floatFromInt(ix)) - 2.0) * 6.4;
                    const pz = (@as(f32, @floatFromInt(iz)) - 2.0) * 6.4;
                    const d2 = (px - car.x) * (px - car.x) + (pz - car.z) * (pz - car.z);
                    if (d2 < best_d2) {
                        best_d2 = d2;
                        tx = px;
                        tz = pz;
                    }
                }
            }
            const desired = std.math.atan2(tx - car.x, tz - car.z);
            var diff = desired - car.angle;
            while (diff > std.math.pi) diff -= std.math.tau;
            while (diff < -std.math.pi) diff += std.math.tau;
            steer = std.math.clamp(diff * 2.2, -1.0, 1.0);
            throttle = 0.78;
        }

        if (nitro) {
            car.boost = @max(0.0, car.boost - dt * 0.55);
            self.aux1 = 1.0;
        } else {
            car.boost = @min(1.0, car.boost + dt * 0.25);
            self.aux1 = 0.0;
        }

        const top_spd: f32 = if (nitro) 13.8 else 9.2;
        const accel: f32 = if (nitro) 26.0 else 18.0;
        if (@abs(throttle) > 0.01) {
            car.vx = std.math.clamp(car.vx + throttle * accel * dt, -5.2, top_spd);
        } else {
            car.vx *= 0.92;
            if (@abs(car.vx) < 0.05) car.vx = 0.0;
        }
        const steer_scale: f32 = if (car.vx >= -0.1) 1.0 else -1.0;
        car.angle += steer * steer_scale * 2.65 * dt;
        car.x += @sin(car.angle) * car.vx * dt;
        car.z += @cos(car.angle) * car.vx * dt;
        car.y = 0.38;
        resolveCityCollision(&car.x, &car.z, 0.58);

        // Eat glowing street pellets (5x5 grid at x,z in {-12.8, -6.4, 0, 6.4, 12.8}).
        var iz: u32 = 0;
        while (iz < 5) : (iz += 1) {
            var ix: u32 = 0;
            while (ix < 5) : (ix += 1) {
                const bit: u5 = @intCast(iz * 5 + ix);
                const mask_bit: u32 = @as(u32, 1) << bit;
                if ((self.pellet_mask & mask_bit) == 0) continue;
                const px = (@as(f32, @floatFromInt(ix)) - 2.0) * 6.4;
                const pz = (@as(f32, @floatFromInt(iz)) - 2.0) * 6.4;
                const dx = car.x - px;
                const dz = car.z - pz;
                if (dx * dx + dz * dz < 1.35 * 1.35) {
                    self.pellet_mask &= ~mask_bit;
                    if (self.pellets_left > 0) self.pellets_left -= 1;
                    const is_corner = (ix == 0 or ix == 4) and (iz == 0 or iz == 4);
                    if (is_corner) {
                        car.score += 50;
                        self.aux0 = 8.0; // 8 seconds of POWER MODE!
                        car.boost = 1.0;
                    } else {
                        car.score += 10;
                    }
                }
            }
        }
        if (self.pellets_left == 0) {
            car.score += 500;
            self.chase_wave += 1;
            self.pellet_mask = 0x1FFFFFF;
            self.pellets_left = 25;
        }

        // Step 3 AI Voxel Ghosts (hunt player along streets, or flee in POWER MODE!).
        const frightened = self.aux0 > 0.0;
        var g: usize = 0;
        while (g < 3) : (g += 1) {
            var gh = &self.players[g + 1];
            if (gh.action_ttl > 0.0) gh.action_ttl = @max(0.0, gh.action_ttl - dt);

            // Different ghost personalities: direct chase, intercept ahead, flank.
            var tx = car.x;
            var tz = car.z;
            if (g == 1) {
                tx += @sin(car.angle) * 4.5;
                tz += @cos(car.angle) * 4.5;
            } else if (g == 2) {
                tx += @cos(self.time_s * 0.7) * 5.0;
                tz += @sin(self.time_s * 0.7) * 5.0;
            }
            if (frightened) {
                tx = -car.x;
                tz = -car.z;
            }

            const dx = tx - gh.x;
            const dz = tz - gh.z;
            // Snap ghost movement toward Manhattan avenue directions so they flow cleanly around skyscrapers!
            const near_x_ave = @abs(@mod(gh.x + 12.8 + 3.2, 6.4) - 3.2) < 0.75;
            const near_z_ave = @abs(@mod(gh.z + 12.8 + 3.2, 6.4) - 3.2) < 0.75;
            var gvx: f32 = 0.0;
            var gvz: f32 = 0.0;
            const gspd: f32 = (if (frightened) 3.8 else (4.6 + @as(f32, @floatFromInt(g)) * 0.45 + @as(f32, @floatFromInt(self.chase_wave - 1)) * 0.35));
            if (near_x_ave and (@abs(dz) >= @abs(dx) or !near_z_ave)) {
                gvz = if (dz >= 0.0) gspd else -gspd;
            } else if (near_z_ave) {
                gvx = if (dx >= 0.0) gspd else -gspd;
            } else {
                const len = @sqrt(dx * dx + dz * dz + 0.01);
                gvx = (dx / len) * gspd;
                gvz = (dz / len) * gspd;
            }
            gh.x += gvx * dt;
            gh.z += gvz * dt;
            gh.y = 0.95 + 0.14 * @sin(self.time_s * 4.0 + @as(f32, @floatFromInt(g)) * 2.1);
            gh.angle = std.math.atan2(gvx, gvz);
            resolveCityCollision(&gh.x, &gh.z, 0.68);

            // Car vs Ghost collision!
            const cdx = car.x - gh.x;
            const cdz = car.z - gh.z;
            if (cdx * cdx + cdz * cdz < 1.25 * 1.25) {
                if (frightened) {
                    // RAMMED A FRIGHTENED GHOST FOR +200 KO!
                    car.score += 200;
                    gh.x = if (g == 0) -12.8 else if (g == 1) 12.8 else 0.0;
                    gh.z = 12.8;
                    gh.action_ttl = 1.0;
                } else if (car.action_ttl <= 0.0) {
                    // Ghost caught you!
                    car.action_ttl = 2.0;
                    if (self.chase_lives > 1) {
                        self.chase_lives -= 1;
                    } else {
                        self.chase_lives = 3;
                        car.score = 0;
                        self.pellet_mask = 0x1FFFFFF;
                        self.pellets_left = 25;
                    }
                    car.x = 0.0;
                    car.z = -6.4;
                    car.vx = 0.0;
                    car.angle = 0.0;
                }
            }
        }
    }

    /// Exact walkable elevation for the central raised Sanctum terrace (y=2.4m) + 4 N/S/E/W ramps.
    fn getArenaFloorY(x: f32, z: f32) f32 {
        const ax = @abs(x);
        const az = @abs(z);
        // Central elevated temple platform: |x| <= 5.2, |z| <= 5.2 -> y = 2.4m
        if (ax <= 5.2 and az <= 5.2) return 2.4;
        // N/S wide ramps (width 4.4m, z from 5.2 out to 10.6)
        if (ax <= 2.3 and az > 5.2 and az < 10.6) {
            return 2.4 * (1.0 - (az - 5.2) / 5.4);
        }
        // E/W wide ramps (width 4.4m, x from 5.2 out to 10.6)
        if (az <= 2.3 and ax > 5.2 and ax < 10.6) {
            return 2.4 * (1.0 - (ax - 5.2) / 5.4);
        }
        return 0.0;
    }

    /// Push entity cleanly out of the 8 fluted colonnade pillars (x = +-12, z in {-16.5, -5.5, 5.5, 16.5}).
    fn resolveArenaPillars(px: *f32, pz: *f32, radius: f32) void {
        px.* = std.math.clamp(px.*, -22.2, 22.2);
        pz.* = std.math.clamp(pz.*, -26.2, 26.2);
        const pxs = [2]f32{ -12.0, 12.0 };
        const pzs = [4]f32{ -16.5, -5.5, 5.5, 16.5 };
        const min_d = 1.05 + radius;
        for (pxs) |cx| {
            const dx = px.* - cx;
            if (@abs(dx) >= min_d) continue;
            for (pzs) |cz| {
                const dz = pz.* - cz;
                if (@abs(dz) >= min_d) continue;
                const d2 = dx * dx + dz * dz;
                if (d2 < min_d * min_d and d2 > 1e-5) {
                    const d = @sqrt(d2);
                    px.* = cx + (dx / d) * min_d;
                    pz.* = cz + (dz / d) * min_d;
                }
            }
        }
    }

    /// Sanctum Arena FPS: Multi-level 48x56m Sunlit Temple Courtyard arena shooter vs 3 active AI bots!
    fn stepSanctumFps(self: *GameSim, dt: f32, inp: InputBits, manual: bool) void {
        if (self.fps_recoil > 0.0) self.fps_recoil = @max(0.0, self.fps_recoil - dt * 5.2);
        if (self.fps_muzzle > 0.0) self.fps_muzzle = @max(0.0, self.fps_muzzle - dt * 9.5);
        if (self.fps_hit_ttl > 0.0) self.fps_hit_ttl = @max(0.0, self.fps_hit_ttl - dt * 3.8);
        if (self.fps_hurt_ttl > 0.0) self.fps_hurt_ttl = @max(0.0, self.fps_hurt_ttl - dt * 2.8);
        if (self.fps_fire_cd > 0.0) self.fps_fire_cd = @max(0.0, self.fps_fire_cd - dt);

        const cur_floor = getArenaFloorY(self.fps_x, self.fps_z);
        if (manual) {
            if (inp.turn_left) self.fps_yaw -= dt * 2.3;
            if (inp.turn_right) self.fps_yaw += dt * 2.3;
            const fwd_x = @sin(self.fps_yaw);
            const fwd_z = @cos(self.fps_yaw);
            const right_x = fwd_z;
            const right_z = -fwd_x;
            var mv_x: f32 = 0.0;
            var mv_z: f32 = 0.0;
            if (inp.up) {
                mv_x += fwd_x;
                mv_z += fwd_z;
            }
            if (inp.down) {
                mv_x -= fwd_x;
                mv_z -= fwd_z;
            }
            if (inp.right) {
                mv_x += right_x;
                mv_z += right_z;
            }
            if (inp.left) {
                mv_x -= right_x;
                mv_z -= right_z;
            }
            const ml = @sqrt(mv_x * mv_x + mv_z * mv_z);
            if (ml > 0.01) {
                const nx = self.fps_x + (mv_x / ml) * 9.6 * dt;
                const nz = self.fps_z + (mv_z / ml) * 9.6 * dt;
                // Only allow stepping onto higher ledges if within step-up tolerance (0.7m) or jumping!
                const next_floor = getArenaFloorY(nx, nz);
                if (next_floor <= self.fps_y + 0.72) {
                    self.fps_x = nx;
                    self.fps_z = nz;
                }
                resolveArenaPillars(&self.fps_x, &self.fps_z, 0.55);
                if (self.fps_y <= cur_floor + 0.05) self.fps_bob += dt * 11.0;
            }
            if (inp.jump and self.fps_y <= cur_floor + 0.06) {
                self.fps_vy = 7.6;
            }
            if (inp.action and self.fps_fire_cd <= 0.0) {
                self.fireFpsWeapon();
            }
        } else {
            self.fps_yaw = @sin(self.time_s * 0.35) * 0.52;
            self.fps_pitch = 0.04;
            self.fps_x = @sin(self.time_s * 0.42) * 5.2;
            self.fps_z = -18.5 + @cos(self.time_s * 0.35) * 2.4;
            self.fps_y = getArenaFloorY(self.fps_x, self.fps_z);
            self.fps_bob += dt * 4.2;
        }

        // Player vertical jump, ramp climb & gravity
        const floor_y = getArenaFloorY(self.fps_x, self.fps_z);
        if (self.fps_y > floor_y or self.fps_vy > 0.0) {
            self.fps_vy -= 19.0 * dt;
            self.fps_y += self.fps_vy * dt;
            if (self.fps_y < floor_y) {
                self.fps_y = floor_y;
                self.fps_vy = 0.0;
            }
        } else {
            self.fps_y = floor_y;
        }

        // Heal at the 4 corner Sanctuary Brazier Pedestals (+-15.5, +-15.5) when damaged
        if (self.fps_hp < 100.0) {
            const hx = @abs(self.fps_x) - 15.5;
            const hz = @abs(self.fps_z) - 15.5;
            if (hx * hx + hz * hz < 2.2 * 2.2) {
                self.fps_hp = @min(100.0, self.fps_hp + dt * 28.0);
            }
        }

        // Step 3 Active AI Arena Players (VEX, KORA, NIX) across the full 48x56m courtyard + upper terrace
        var i: usize = 0;
        while (i < 3) : (i += 1) {
            var bot = &self.players[i];
            if (bot.action_ttl > 0.0) bot.action_ttl = @max(0.0, bot.action_ttl - dt * 3.5);
            if (bot.boost > 0.0) bot.boost = @max(0.0, bot.boost - dt * 6.0);
            if (bot.fire_cd > 0.0) bot.fire_cd = @max(0.0, bot.fire_cd - dt);

            const fi: f32 = @floatFromInt(i);
            const dx_p = self.fps_x - bot.x;
            const dz_p = self.fps_z - bot.z;
            const dist_p = @sqrt(dx_p * dx_p + dz_p * dz_p + 0.01);

            const strafe_dir: f32 = if (((self.tick / 120) + i) % 2 == 0) 1.0 else -1.0;
            const to_x = dx_p / dist_p;
            const to_z = dz_p / dist_p;
            const st_x = -to_z * strafe_dir;
            const st_z = to_x * strafe_dir;

            var radial: f32 = 0.0;
            if (dist_p > 15.0) radial = 0.90 else if (dist_p < 6.5) radial = -0.75;
            const spd: f32 = 5.0 + fi * 0.5;
            bot.x += (to_x * radial + st_x * 0.95) * spd * dt;
            bot.z += (to_z * radial + st_z * 0.95) * spd * dt;
            resolveArenaPillars(&bot.x, &bot.z, 0.60);
            const target_by = getArenaFloorY(bot.x, bot.z);
            bot.y += (target_by - bot.y) * @min(1.0, dt * 8.0);
            bot.angle = std.math.atan2(dx_p, dz_p);

            if (manual and bot.fire_cd <= 0.0 and dist_p < 26.0) {
                bot.fire_cd = 1.45 + fi * 0.35;
                bot.boost = 1.0;
                const hit_roll = (self.tick * 17 + i * 31) % 10;
                if (hit_roll < 4 and (self.fps_y - floor_y) < 0.35) {
                    self.fps_hp -= 12.0;
                    self.fps_hurt_ttl = 1.0;
                    if (self.fps_hp <= 0.0) {
                        bot.score += 1;
                        self.fps_deaths += 1;
                        self.fps_hp = 100.0;
                        self.fps_x = 0.0;
                        self.fps_z = -20.5;
                        self.fps_y = 0.0;
                        self.fps_vy = 0.0;
                    }
                }
            }
        }
    }

    fn fireFpsWeapon(self: *GameSim) void {
        self.fps_fire_cd = 0.19;
        self.fps_recoil = 1.0;
        self.fps_muzzle = 1.0;

        const cp = @cos(self.fps_pitch);
        const fwd_x = @sin(self.fps_yaw) * cp;
        const fwd_y = @sin(self.fps_pitch);
        const fwd_z = @cos(self.fps_yaw) * cp;
        const eye_y = 1.65 + self.fps_y;

        var best_idx: ?usize = null;
        var best_t: f32 = 58.0;
        var is_headshot = false;

        var i: usize = 0;
        while (i < 3) : (i += 1) {
            const bot = &self.players[i];
            const ox = bot.x - self.fps_x;
            const oy = (bot.y + 1.15) - eye_y;
            const oz = bot.z - self.fps_z;
            const proj = ox * fwd_x + oy * fwd_y + oz * fwd_z;
            if (proj <= 0.4 or proj >= best_t) continue;
            const rx = self.fps_x + fwd_x * proj;
            const ry = eye_y + fwd_y * proj;
            const rz = self.fps_z + fwd_z * proj;
            const hdx = rx - bot.x;
            const hdz = rz - bot.z;
            const horiz2 = hdx * hdx + hdz * hdz;
            if (horiz2 < 0.80 * 0.80 and ry >= bot.y and ry <= bot.y + 2.10) {
                best_t = proj;
                best_idx = i;
                is_headshot = (ry >= bot.y + 1.48);
            }
        }

        if (best_idx) |hi| {
            var bot = &self.players[hi];
            bot.action_ttl = 1.0;
            bot.hp -= if (is_headshot) 100.0 else 38.0;
            self.fps_hit_ttl = 1.0;
            self.fps_score += if (is_headshot) 50 else 25;
            if (bot.hp <= 0.0) {
                self.fps_kills += 1;
                self.fps_score += 100;
                bot.hp = 100.0;
                const ra = @as(f32, @floatFromInt(self.tick)) * 0.91 + @as(f32, @floatFromInt(hi)) * 2.09;
                bot.x = @cos(ra) * 16.5;
                bot.z = @sin(ra) * 18.5;
                bot.y = getArenaFloorY(bot.x, bot.z);
            }
        }
    }

    pub fn packUniforms(self: *GameSim) void {
        self.gpu_uniforms[0] = @floatFromInt(@backingInt(self.kind));
        self.gpu_uniforms[1] = self.time_s;
        switch (self.kind) {
            .aether_ball => {
                self.gpu_uniforms[2] = self.aux0;
                self.gpu_uniforms[3] = self.aux1;
                self.gpu_uniforms[4] = self.obj_x;
                self.gpu_uniforms[5] = self.obj_y;
                self.gpu_uniforms[6] = self.obj_z;
                self.gpu_uniforms[7] = @floatFromInt(self.tick);
                var i: usize = 0;
                while (i < PLAYER_COUNT) : (i += 1) {
                    const base = 8 + i * 4;
                    self.gpu_uniforms[base + 0] = self.players[i].x;
                    self.gpu_uniforms[base + 1] = self.players[i].y;
                    self.gpu_uniforms[base + 2] = self.players[i].z;
                    self.gpu_uniforms[base + 3] = if (self.players[i].action_ttl > 0.0) -0.62 else 0.62;
                    self.gpu_uniforms[24 + i] = @floatFromInt(self.players[i].score);
                }
            },
            .pixel_chase => {
                const car = self.players[0];
                self.gpu_uniforms[2] = self.aux0; // power mode timer
                self.gpu_uniforms[3] = self.aux1; // nitro active
                self.gpu_uniforms[4] = car.x;
                self.gpu_uniforms[5] = car.y;
                self.gpu_uniforms[6] = car.z;
                self.gpu_uniforms[7] = car.angle;
                // Ghosts in uS[2], uS[3], uS[4]
                var g: usize = 0;
                while (g < 3) : (g += 1) {
                    const base = 8 + g * 4;
                    const gh = self.players[g + 1];
                    self.gpu_uniforms[base + 0] = gh.x;
                    self.gpu_uniforms[base + 1] = gh.y;
                    self.gpu_uniforms[base + 2] = gh.z;
                    self.gpu_uniforms[base + 3] = if (self.aux0 > 0.0) -1.0 else gh.angle;
                }
                // Elevated 3/4 arcade chase camera (always above skyline — zero building clip!)
                self.gpu_uniforms[20] = car.x - @sin(car.angle) * 5.4;
                self.gpu_uniforms[21] = 6.8;
                self.gpu_uniforms[22] = car.z - @cos(car.angle) * 5.4;
                self.gpu_uniforms[23] = car.vx;
                // Scores/wave in uS[6]
                self.gpu_uniforms[24] = @floatFromInt(car.score);
                self.gpu_uniforms[25] = @floatFromInt(self.pellets_left);
                self.gpu_uniforms[26] = @floatFromInt(self.chase_lives);
                self.gpu_uniforms[27] = @floatFromInt(self.chase_wave);
                // 25-bit pellet mask split into exact 16-bit lo + 9-bit hi in uS[7]
                self.gpu_uniforms[28] = @floatFromInt(self.pellet_mask & 0xFFFF);
                self.gpu_uniforms[29] = @floatFromInt((self.pellet_mask >> 16) & 0x1FF);
                self.gpu_uniforms[30] = car.boost;
                self.gpu_uniforms[31] = car.action_ttl;
            },
            .sanctum_fps => {
                self.gpu_uniforms[2] = self.fps_pitch;
                self.gpu_uniforms[3] = self.fps_y;
                self.gpu_uniforms[4] = self.fps_x;
                self.gpu_uniforms[5] = self.fps_z;
                self.gpu_uniforms[6] = self.fps_yaw;
                self.gpu_uniforms[7] = self.fps_recoil;
                // 3 AI Arena Combatants in uS[2..4]
                var i: usize = 0;
                while (i < 3) : (i += 1) {
                    const base = 8 + i * 4;
                    const bot = self.players[i];
                    self.gpu_uniforms[base + 0] = bot.x;
                    self.gpu_uniforms[base + 1] = bot.y;
                    self.gpu_uniforms[base + 2] = bot.z;
                    // Positive = hit flash, Negative = bot firing muzzle flash
                    self.gpu_uniforms[base + 3] = if (bot.action_ttl > 0.01) bot.action_ttl else -bot.boost;
                }
                // Bot angles + player hurt flash in uS[5]
                self.gpu_uniforms[20] = self.players[0].angle;
                self.gpu_uniforms[21] = self.players[1].angle;
                self.gpu_uniforms[22] = self.players[2].angle;
                self.gpu_uniforms[23] = self.fps_hurt_ttl;
                // 4-player Deathmatch frag scores in uS[6]
                self.gpu_uniforms[24] = @floatFromInt(self.fps_kills);
                self.gpu_uniforms[25] = @floatFromInt(self.players[0].score);
                self.gpu_uniforms[26] = @floatFromInt(self.players[1].score);
                self.gpu_uniforms[27] = @floatFromInt(self.players[2].score);
                // Weapon & HP in uS[7]
                self.gpu_uniforms[28] = self.fps_muzzle;
                self.gpu_uniforms[29] = self.fps_bob;
                self.gpu_uniforms[30] = self.fps_hp;
                self.gpu_uniforms[31] = if (self.paused) 1.0 else 0.0;
            },
        }
    }

    pub fn hashState(self: *const GameSim) u64 {
        const bytes = std.mem.sliceAsBytes(&self.gpu_uniforms);
        var h: u64 = 14695981039346656037;
        for (bytes) |b| {
            h ^= b;
            h *%= 1099511628211;
        }
        return h;
    }
};

test "all 3 games are deterministic, pixel chase eats pellets, and sanctum arena fps hitscans bots" {
    const kinds = [_]GameKind{ .aether_ball, .pixel_chase, .sanctum_fps };
    for (kinds) |k| {
        var a: GameSim = .{};
        var b: GameSim = .{};
        a.reset(k);
        b.reset(k);
        var t: u32 = 0;
        while (t < 120) : (t += 1) {
            const inp: InputBits = .{ .up = true, .left = (t % 30) < 10, .action = (t % 25) == 0, .jump = (t == 40) };
            a.step(1.0 / 60.0, inp, true);
            b.step(1.0 / 60.0, inp, true);
        }
        try std.testing.expectEqual(a.hashState(), b.hashState());
    }

    // Verify Pixel Chase car drives forward and eats the starting avenue pellet.
    var pc: GameSim = .{};
    pc.reset(.pixel_chase);
    pc.step(1.0 / 60.0, .{ .up = true }, true);
    try std.testing.expect(pc.pellets_left < 25);

    // Verify Sanctum Arena FPS hitscan damages and frags an AI bot directly ahead.
    var fps: GameSim = .{};
    fps.reset(.sanctum_fps);
    fps.players[0].x = 0.0;
    fps.players[0].z = 5.0;
    fps.fps_yaw = 0.0;
    fps.fps_pitch = 0.0;
    fps.step(1.0 / 60.0, .{ .action = true }, true);
    try std.testing.expect(fps.fps_score > 0);
}
