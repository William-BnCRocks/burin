const std = @import("std");
const Io = std.Io;
const burin = @import("burin");

const Inst = burin.instance.Instance;
const Kind = burin.instance.Kind;
const Color = burin.theme.Color;

fn col(r: u8, g: u8, b: u8, a: u8) Color {
    return .{
        @as(f32, @floatFromInt(r)) / 255.0,
        @as(f32, @floatFromInt(g)) / 255.0,
        @as(f32, @floatFromInt(b)) / 255.0,
        @as(f32, @floatFromInt(a)) / 255.0,
    };
}

const WIDTH: u32 = 960;
const HEIGHT: u32 = 540;
const FRAMES: u32 = 120;
const MAX_INSTANCES: u32 = 3072;

const Vec3 = struct {
    x: f32,
    y: f32,
    z: f32,
};

fn rotY(v: Vec3, a: f32) Vec3 {
    const c = @cos(a);
    const s = @sin(a);
    return .{ .x = v.x * c + v.z * s, .y = v.y, .z = -v.x * s + v.z * c };
}

fn rotX(v: Vec3, a: f32) Vec3 {
    const c = @cos(a);
    const s = @sin(a);
    return .{ .x = v.x, .y = v.y * c - v.z * s, .z = v.y * s + v.z * c };
}

fn rotZ(v: Vec3, a: f32) Vec3 {
    const c = @cos(a);
    const s = @sin(a);
    return .{ .x = v.x * c - v.y * s, .y = v.x * s + v.y * c, .z = v.z };
}

fn project(v: Vec3, cx: f32, cy: f32, fov: f32, cam_z: f32) [3]f32 {
    const dz = @max(0.4, cam_z - v.z);
    const scale = fov / dz;
    return .{ cx + v.x * scale, cy - v.y * scale, v.z };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/frames_orbital");

    const pixels = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try gpa.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));
    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    ga.* = .{};
    ga.reset();

    var pf: burin.particles.ParticleField = .{ .drag = 1.6, .gravity_y = 0.0 };
    pf.reset(0x5A7E1117E0001234);

    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    const bg = col(4, 7, 15, 255);
    const dark = burin.theme.resolve(true);

    const c_cyan = col(56, 189, 248, 255);
    const c_mint = col(52, 211, 153, 255);
    const c_amber = col(251, 191, 36, 255);
    const c_pink = col(244, 114, 182, 255);

    const cx: f32 = 480.0;
    const cy: f32 = 278.0;
    const fov: f32 = 520.0;
    const cam_z: f32 = 4.2;

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES));
        const phase = t * std.math.pi * 2.0;

        var ui = burin.kit.DrawBuilder.init(curr_buf, dark, ga);

        // Deep-space starfield (deterministic).
        var st: u32 = 0;
        while (st < 42) : (st += 1) {
            const h1 = (st *% 2654435761) & 0xFFFF;
            const h2 = ((st + 17) *% 2246822519) & 0xFFFF;
            const sx = @as(f32, @floatFromInt(h1 % WIDTH));
            const sy = @as(f32, @floatFromInt(h2 % HEIGHT));
            const tw = 0.35 + 0.55 * (0.5 + 0.5 * @sin(phase * 2.0 + @as(f32, @floatFromInt(st))));
            try ui.push(.{
                .rect = .{ sx, sy, 2.2, 2.2 },
                .radii = .{ 1.1, 1.1, 1.1, 1.1 },
                .fill_rgba = .{ 0.85, 0.93, 1.0, tw * 0.65 },
            });
        }

        // Planetary atmospheric bloom glow.
        try ui.push(.{
            .rect = .{ cx - 245.0, cy - 245.0, 490.0, 490.0 },
            .fill_rgba = col(30, 144, 255, 72),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ cx - 130.0, cy - 130.0, 260.0, 260.0 },
            .fill_rgba = col(52, 211, 153, 46),
            .kind = @backingInt(Kind.glow),
        });

        // 1. 3D Projected Rotating Wireframe Planet (Latitude & Longitude Geodesic).
        const planet_r: f32 = 1.08;
        const tilt_x: f32 = 0.38;
        const spin_y: f32 = phase;

        // 5 Latitude rings.
        const lat_angles = [_]f32{ -1.05, -0.52, 0.0, 0.52, 1.05 };
        for (lat_angles) |lat| {
            const ring_r = planet_r * @cos(lat);
            const ring_y = planet_r * @sin(lat);
            const segs: u32 = 28;
            var s: u32 = 0;
            while (s < segs) : (s += 1) {
                const a0 = (@as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(segs))) * std.math.pi * 2.0;
                const a1 = (@as(f32, @floatFromInt(s + 1)) / @as(f32, @floatFromInt(segs))) * std.math.pi * 2.0;
                const v0 = rotX(rotY(.{ .x = @cos(a0) * ring_r, .y = ring_y, .z = @sin(a0) * ring_r }, spin_y), tilt_x);
                const v1 = rotX(rotY(.{ .x = @cos(a1) * ring_r, .y = ring_y, .z = @sin(a1) * ring_r }, spin_y), tilt_x);
                const p0 = project(v0, cx, cy, fov, cam_z);
                const p1 = project(v1, cx, cy, fov, cam_z);
                const depth_alpha = std.math.clamp((v0.z + 1.2) / 2.2, 0.14, 0.92);
                const is_eq = (@abs(lat) < 0.01);
                try ui.push(.{
                    .rect = .{ p0[0], p0[1], p1[0], p1[1] },
                    .radii = .{ if (is_eq) 1.9 else 1.2, 0, 0, 0 },
                    .fill_rgba = if (is_eq)
                        .{ c_mint[0], c_mint[1], c_mint[2], depth_alpha }
                    else
                        .{ c_cyan[0], c_cyan[1], c_cyan[2], depth_alpha * 0.72 },
                    .kind = @backingInt(Kind.segment),
                });
            }
        }

        // 8 Longitude meridians.
        var m: u32 = 0;
        while (m < 8) : (m += 1) {
            const lon = (@as(f32, @floatFromInt(m)) / 8.0) * std.math.pi;
            const segs: u32 = 24;
            var s: u32 = 0;
            while (s < segs) : (s += 1) {
                const a0 = (@as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(segs))) * std.math.pi * 2.0;
                const a1 = (@as(f32, @floatFromInt(s + 1)) / @as(f32, @floatFromInt(segs))) * std.math.pi * 2.0;
                const v0 = rotX(rotY(.{ .x = @cos(a0) * @cos(lon) * planet_r, .y = @sin(a0) * planet_r, .z = @cos(a0) * @sin(lon) * planet_r }, spin_y), tilt_x);
                const v1 = rotX(rotY(.{ .x = @cos(a1) * @cos(lon) * planet_r, .y = @sin(a1) * planet_r, .z = @cos(a1) * @sin(lon) * planet_r }, spin_y), tilt_x);
                const p0 = project(v0, cx, cy, fov, cam_z);
                const p1 = project(v1, cx, cy, fov, cam_z);
                const depth_alpha = std.math.clamp((v0.z + 1.2) / 2.2, 0.10, 0.78);
                try ui.push(.{
                    .rect = .{ p0[0], p0[1], p1[0], p1[1] },
                    .radii = .{ 1.1, 0, 0, 0 },
                    .fill_rgba = .{ c_cyan[0], c_cyan[1], c_cyan[2], depth_alpha * 0.65 },
                    .kind = @backingInt(Kind.segment),
                });
            }
        }

        // 2. Three 3D Tilted Elliptical Satellite Orbits + Live Spacecraft + Particle Wakes.
        const orbits = [_]struct { rx: f32, rz: f32, tx: f32, tz: f32, speed: f32, col: Color }{
            .{ .rx = 1.65, .rz = 1.48, .tx = 0.55, .tz = 0.35, .speed = 1.0, .col = c_amber },
            .{ .rx = 1.92, .rz = 1.62, .tx = -0.45, .tz = -0.50, .speed = -2.0, .col = c_pink },
            .{ .rx = 1.48, .rz = 1.48, .tx = 1.05, .tz = 0.18, .speed = 2.0, .col = c_mint },
        };

        for (orbits, 0..) |orb, oi| {
            const segs: u32 = 36;
            var s: u32 = 0;
            while (s < segs) : (s += 1) {
                const a0 = (@as(f32, @floatFromInt(s)) / @as(f32, @floatFromInt(segs))) * std.math.pi * 2.0;
                const a1 = (@as(f32, @floatFromInt(s + 1)) / @as(f32, @floatFromInt(segs))) * std.math.pi * 2.0;
                const v0 = rotZ(rotX(.{ .x = @cos(a0) * orb.rx, .y = 0.0, .z = @sin(a0) * orb.rz }, orb.tx), orb.tz);
                const v1 = rotZ(rotX(.{ .x = @cos(a1) * orb.rx, .y = 0.0, .z = @sin(a1) * orb.rz }, orb.tx), orb.tz);
                const p0 = project(v0, cx, cy, fov, cam_z);
                const p1 = project(v1, cx, cy, fov, cam_z);
                const alpha = std.math.clamp((v0.z + 1.8) / 3.4, 0.16, 0.72);
                try ui.push(.{
                    .rect = .{ p0[0], p0[1], p1[0], p1[1] },
                    .radii = .{ 1.3, 0, 0, 0 },
                    .fill_rgba = .{ orb.col[0], orb.col[1], orb.col[2], alpha * 0.6 },
                    .kind = @backingInt(Kind.segment),
                });
            }

            // Spacecraft position along the 3D orbit.
            const sat_a = phase * orb.speed + @as(f32, @floatFromInt(oi)) * 2.1;
            const sv = rotZ(rotX(.{ .x = @cos(sat_a) * orb.rx, .y = 0.0, .z = @sin(sat_a) * orb.rz }, orb.tx), orb.tz);
            const sp = project(sv, cx, cy, fov, cam_z);
            const pal = [_]Color{orb.col};
            _ = pf.spawnBurst(sp[0], sp[1], 1, 4.0, 18.0, 2.5, 0.65, &pal);

            try ui.push(.{
                .rect = .{ sp[0] - 24.0, sp[1] - 24.0, 48.0, 48.0 },
                .fill_rgba = .{ orb.col[0], orb.col[1], orb.col[2], 0.55 },
                .kind = @backingInt(Kind.glow),
            });
            try ui.push(.{
                .rect = .{ sp[0] - 5.0, sp[1] - 5.0, 10.0, 10.0 },
                .radii = .{ 5, 5, 5, 5 },
                .fill_rgba = col(255, 255, 255, 250),
                .border_rgba = orb.col,
                .border_width = 2.0,
            });
        }
        pf.step(1.0 / 30.0);
        try pf.emit(&ui);

        // Rotating 3D Target Reticle around planet center.
        try ui.push(.{
            .rect = .{ cx, cy, 178.0, 2.2 },
            .radii = .{ phase, 0.85, 0.0, 0.0 },
            .fill_rgba = .{ c_cyan[0], c_cyan[1], c_cyan[2], 0.55 },
            .kind = @backingInt(Kind.arc),
        });
        try ui.push(.{
            .rect = .{ cx, cy, 178.0, 2.2 },
            .radii = .{ phase + std.math.pi, 0.85, 0.0, 0.0 },
            .fill_rgba = .{ c_cyan[0], c_cyan[1], c_cyan[2], 0.55 },
            .kind = @backingInt(Kind.arc),
        });

        // 3. Translucent Liquid-Glass Aerospace HUD Wings (`backdrop_blur` over live 3D orbits!).
        // Top Flight Header.
        try ui.card(18, 14, 924, 48, 12, true);
        try ga.emitText(curr_buf, &ui.len, "BURIN // 3D ORBITAL TELEMETRY + AEROSPACE HUD", 36, 30, 15, col(241, 245, 249, 255), null);
        try ui.badge(572, 26, "3D PROJECTION", c_cyan);
        try ui.badge(706, 26, "3 LIVE ORBITS", c_amber);
        try ui.badge(836, 26, "0 ALLOCS", c_mint);

        // Left Glass Wing: Attitude Artificial Horizon + Delta-V Gauges.
        try ui.card(18, 78, 224, 444, 16, true);
        try ga.emitText(curr_buf, &ui.len, "ATTITUDE HORIZON", 36, 96, 11, col(148, 163, 184, 255), null);
        const hcx: f32 = 130.0;
        const hcy: f32 = 186.0;
        const roll = @sin(phase) * 0.42;
        const pitch_px = @cos(phase * 1.5) * 18.0;
        try ui.radialGauge(hcx, hcy, 58, 4, 0.78, c_cyan);
        // Tilted horizon bar.
        const hx0 = hcx - @cos(roll) * 44.0;
        const hy0 = hcy + pitch_px - @sin(roll) * 44.0;
        const hx1 = hcx + @cos(roll) * 44.0;
        const hy1 = hcy + pitch_px + @sin(roll) * 44.0;
        try ui.push(.{
            .rect = .{ hx0, hy0, hx1, hy1 },
            .radii = .{ 2.2, 0, 0, 0 },
            .fill_rgba = c_mint,
            .kind = @backingInt(Kind.segment),
        });
        try ga.emitText(curr_buf, &ui.len, "APOGEE   418.4 KM", 36, 272, 11, c_cyan, null);
        try ga.emitText(curr_buf, &ui.len, "PERIGEE  409.2 KM", 36, 296, 11, c_mint, null);
        try ga.emitText(curr_buf, &ui.len, "INCLIN   51.64 DEG", 36, 320, 11, c_amber, null);
        try ga.emitText(curr_buf, &ui.len, "VEL      7.66 KM/S", 36, 344, 11, c_pink, null);
        try ga.emitText(curr_buf, &ui.len, "PROPELLANT RESERVES", 36, 386, 10, col(148, 163, 184, 255), null);
        try ui.progressBar(36, 408, 188, 10, 0.84 - t * 0.08, c_cyan, c_mint);
        try ga.emitText(curr_buf, &ui.len, "THERMAL SHIELD LOAD", 36, 440, 10, col(148, 163, 184, 255), null);
        try ui.progressBar(36, 462, 188, 10, 0.42 + 0.25 * @sin(phase), c_amber, c_pink);

        // Right Glass Wing: Orbital Tracking Table + Signal Strength.
        try ui.card(718, 78, 224, 444, 16, true);
        try ga.emitText(curr_buf, &ui.len, "TRACKED OBJECTS (3)", 736, 96, 11, col(148, 163, 184, 255), null);
        const sat_labels = [_]struct { name: []const u8, sub: []const u8, c: Color }{
            .{ .name = "SAT-01 // POLAR", .sub = "LOCK 99.4%  +12 DB", .c = c_amber },
            .{ .name = "SAT-02 // RELAY", .sub = "LOCK 96.8%  +09 DB", .c = c_pink },
            .{ .name = "SAT-03 // BEACON", .sub = "LOCK 98.1%  +14 DB", .c = c_mint },
        };
        for (sat_labels, 0..) |sl, idx| {
            const sy = 124.0 + @as(f32, @floatFromInt(idx)) * 66.0;
            try ui.push(.{
                .rect = .{ 732, sy, 196, 54 },
                .radii = .{ 10, 10, 10, 10 },
                .fill_rgba = col(10, 16, 30, 190),
                .border_rgba = .{ sl.c[0], sl.c[1], sl.c[2], 0.65 },
                .border_width = 1.0,
            });
            try ga.emitText(curr_buf, &ui.len, sl.name, 744, sy + 11, 11, sl.c, null);
            try ga.emitText(curr_buf, &ui.len, sl.sub, 744, sy + 30, 10, col(203, 213, 225, 255), null);
        }

        // Live Comms Signal Sparkline.
        try ga.emitText(curr_buf, &ui.len, "DOWNLINK CARRIER SNR", 736, 338, 10, col(148, 163, 184, 255), null);
        var snr: [18]f32 = undefined;
        for (&snr, 0..) |*v, i| {
            v.* = 0.52 + 0.34 * @sin(phase * 2.0 + @as(f32, @floatFromInt(i)) * 0.45);
        }
        try burin.chart.ChartPainter.areaSparkline(&ui, 736, 360, 188, 92, &snr, c_cyan, col(56, 189, 248, 52));
        try ui.badge(736, 474, "TELEMETRY NOMINAL", c_mint);

        burin.cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), bg, ga, scratch);

        var path_buf: [96]u8 = undefined;
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_orbital/frame_{d:0>3}.png", .{frame});
        const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);
        try cwd.writeFile(io, .{ .sub_path = frame_path, .data = png_bytes });

        if (frame == 48) {
            try cwd.writeFile(io, .{ .sub_path = "demo/orbital_mission.png", .data = png_bytes });
            const svg_buf = try gpa.alloc(u8, 262144);
            var sw = Io.Writer.fixed(svg_buf);
            try burin.svg_export.writeSvg(&sw, WIDTH, HEIGHT, bg, ui.slice());
            try cwd.writeFile(io, .{ .sub_path = "demo/orbital_mission.svg", .data = sw.buffered() });
        }
    }

    std.debug.print("Orbital Mission HUD rendered: {d} frames ({d}x{d})\n", .{ FRAMES, WIDTH, HEIGHT });
}
