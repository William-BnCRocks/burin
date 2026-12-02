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

const COLS: usize = 12;
const ROWS: usize = 7;

const MassNode = struct {
    rest_x: f32 = 0.0,
    rest_y: f32 = 0.0,
    x: f32 = 0.0,
    y: f32 = 0.0,
    vx: f32 = 0.0,
    vy: f32 = 0.0,
    pinned: bool = false,
};

fn lerpColor(a: Color, b: Color, t: f32) Color {
    const u = std.math.clamp(t, 0.0, 1.0);
    return .{
        a[0] + (b[0] - a[0]) * u,
        a[1] + (b[1] - a[1]) * u,
        a[2] + (b[2] - a[2]) * u,
        a[3] + (b[3] - a[3]) * u,
    };
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/frames_physics");

    const pixels = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try gpa.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));
    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    ga.* = .{};
    ga.reset();

    // Initialize 12x7 elastic spring-mass cloth mesh (84 nodes).
    var mesh: [ROWS][COLS]MassNode = undefined;
    const origin_x: f32 = 62.0;
    const origin_y: f32 = 96.0;
    const spacing_x: f32 = 76.0;
    const spacing_y: f32 = 62.0;

    var r: usize = 0;
    while (r < ROWS) : (r += 1) {
        var c: usize = 0;
        while (c < COLS) : (c += 1) {
            const rx = origin_x + @as(f32, @floatFromInt(c)) * spacing_x;
            const ry = origin_y + @as(f32, @floatFromInt(r)) * spacing_y;
            const is_corner = (r == 0 or r == ROWS - 1) and (c == 0 or c == COLS - 1);
            mesh[r][c] = .{
                .rest_x = rx,
                .rest_y = ry,
                .x = rx,
                .y = ry,
                .pinned = is_corner,
            };
        }
    }

    var pf: burin.particles.ParticleField = .{ .drag = 1.9, .gravity_y = 0.0 };
    pf.reset(0x9876543210ABCDEF);

    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    const bg = col(6, 9, 18, 255);
    const dark = burin.theme.resolve(true);

    const c_cyan = col(34, 211, 238, 255);
    const c_violet = col(168, 85, 247, 255);
    const c_pink = col(244, 114, 182, 255);
    const c_amber = col(251, 191, 36, 255);
    const c_mint = col(52, 211, 153, 255);

    var energy_hist: [24]f32 = @splat(0.25);
    var hist_pos: usize = 0;

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES));
        const phase = t * std.math.pi * 2.0;

        // Two orbiting gravitational / magnetic wave attractors rippling the elastic cloth!
        const orb1_x = 480.0 + @cos(phase) * 320.0;
        const orb1_y = 285.0 + @sin(phase * 2.0) * 145.0;
        const orb2_x = 480.0 - @cos(phase * 1.5) * 260.0;
        const orb2_y = 285.0 + @cos(phase) * 155.0;

        // Step 2D spring-mass physics (4 substeps per frame for rock-solid stability).
        var total_ke: f32 = 0.0;
        var sub: u32 = 0;
        while (sub < 4) : (sub += 1) {
            const dt: f32 = (1.0 / 30.0) / 4.0;
            r = 0;
            while (r < ROWS) : (r += 1) {
                var c: usize = 0;
                while (c < COLS) : (c += 1) {
                    var n = &mesh[r][c];
                    if (n.pinned) continue;

                    // Restoring tether spring to home grid position.
                    var fx = (n.rest_x - n.x) * 38.0;
                    var fy = (n.rest_y - n.y) * 38.0;

                    // Structural neighbor coupling springs.
                    if (c > 0) {
                        const nb = mesh[r][c - 1];
                        fx += (nb.x - n.x + spacing_x) * 22.0;
                        fy += (nb.y - n.y) * 22.0;
                    }
                    if (c + 1 < COLS) {
                        const nb = mesh[r][c + 1];
                        fx += (nb.x - n.x - spacing_x) * 22.0;
                        fy += (nb.y - n.y) * 22.0;
                    }
                    if (r > 0) {
                        const nb = mesh[r - 1][c];
                        fx += (nb.x - n.x) * 22.0;
                        fy += (nb.y - n.y + spacing_y) * 22.0;
                    }
                    if (r + 1 < ROWS) {
                        const nb = mesh[r + 1][c];
                        fx += (nb.x - n.x) * 22.0;
                        fy += (nb.y - n.y - spacing_y) * 22.0;
                    }

                    // Orb 1: Strong magnetic repulsion + swirl vortex!
                    const d1x = n.x - orb1_x;
                    const d1y = n.y - orb1_y;
                    const dist1 = @sqrt(d1x * d1x + d1y * d1y + 900.0);
                    if (dist1 < 220.0) {
                        const force = (1.0 - dist1 / 220.0) * 9800.0;
                        fx += (d1x / dist1) * force - (d1y / dist1) * force * 0.35;
                        fy += (d1y / dist1) * force + (d1x / dist1) * force * 0.35;
                    }

                    // Orb 2: Gravitational attraction well!
                    const d2x = orb2_x - n.x;
                    const d2y = orb2_y - n.y;
                    const dist2 = @sqrt(d2x * d2x + d2y * d2y + 1100.0);
                    if (dist2 < 210.0) {
                        const force = (1.0 - dist2 / 210.0) * 7600.0;
                        fx += (d2x / dist2) * force;
                        fy += (d2y / dist2) * force;
                    }

                    n.vx = (n.vx + fx * dt) * 0.94;
                    n.vy = (n.vy + fy * dt) * 0.94;
                    n.x += n.vx * dt;
                    n.y += n.vy * dt;
                    if (sub == 3) total_ke += (n.vx * n.vx + n.vy * n.vy) * 0.00001;
                }
            }
        }

        energy_hist[hist_pos] = std.math.clamp(total_ke / 18.0, 0.12, 0.96);
        hist_pos = (hist_pos + 1) % energy_hist.len;

        const pal1 = [_]Color{ c_pink, c_amber };
        const pal2 = [_]Color{ c_cyan, c_mint };
        _ = pf.spawnBurst(orb1_x, orb1_y, 2, 16.0, 62.0, 3.2, 0.75, &pal1);
        _ = pf.spawnBurst(orb2_x, orb2_y, 2, 14.0, 52.0, 3.0, 0.75, &pal2);
        pf.step(1.0 / 30.0);

        var ui = burin.kit.DrawBuilder.init(curr_buf, dark, ga);

        // Luminous orb halos behind the cloth.
        try ui.push(.{
            .rect = .{ orb1_x - 210.0, orb1_y - 210.0, 420.0, 420.0 },
            .fill_rgba = col(244, 114, 182, 85),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ orb2_x - 200.0, orb2_y - 200.0, 400.0, 400.0 },
            .fill_rgba = col(34, 211, 238, 82),
            .kind = @backingInt(Kind.glow),
        });

        // 1. Emit the 84-Node Elastic Spring-Cloth Mesh with Live Tension-Heatmap Colors!
        r = 0;
        while (r < ROWS) : (r += 1) {
            var c: usize = 0;
            while (c < COLS) : (c += 1) {
                const a = mesh[r][c];
                if (c + 1 < COLS) {
                    const b = mesh[r][c + 1];
                    const dist = @sqrt((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y));
                    const strain = @abs(dist - spacing_x) / 36.0;
                    const scol = lerpColor(c_cyan, c_pink, strain);
                    try ui.push(.{
                        .rect = .{ a.x, a.y, b.x, b.y },
                        .radii = .{ 1.5 + std.math.clamp(strain, 0.0, 1.0) * 1.4, 0, 0, 0 },
                        .fill_rgba = .{ scol[0], scol[1], scol[2], 0.55 + std.math.clamp(strain, 0.0, 1.0) * 0.42 },
                        .kind = @backingInt(Kind.segment),
                    });
                }
                if (r + 1 < ROWS) {
                    const b = mesh[r + 1][c];
                    const dist = @sqrt((b.x - a.x) * (b.x - a.x) + (b.y - a.y) * (b.y - a.y));
                    const strain = @abs(dist - spacing_y) / 34.0;
                    const scol = lerpColor(c_violet, c_amber, strain);
                    try ui.push(.{
                        .rect = .{ a.x, a.y, b.x, b.y },
                        .radii = .{ 1.5 + std.math.clamp(strain, 0.0, 1.0) * 1.4, 0, 0, 0 },
                        .fill_rgba = .{ scol[0], scol[1], scol[2], 0.50 + std.math.clamp(strain, 0.0, 1.0) * 0.45 },
                        .kind = @backingInt(Kind.segment),
                    });
                }
            }
        }

        // Emit glowing cloth mass joints.
        r = 0;
        while (r < ROWS) : (r += 1) {
            var c: usize = 0;
            while (c < COLS) : (c += 1) {
                const n = mesh[r][c];
                const disp = @sqrt((n.x - n.rest_x) * (n.x - n.rest_x) + (n.y - n.rest_y) * (n.y - n.rest_y)) / 42.0;
                const jcol = lerpColor(c_cyan, c_amber, disp);
                const jr: f32 = if (n.pinned) 4.2 else 2.6 + std.math.clamp(disp, 0.0, 1.0) * 1.8;
                try ui.push(.{
                    .rect = .{ n.x - jr, n.y - jr, jr * 2.0, jr * 2.0 },
                    .radii = .{ jr, jr, jr, jr },
                    .fill_rgba = jcol,
                });
            }
        }

        // Emit Particle Trails + Gravity/Repulsor Orbs.
        try pf.emit(&ui);
        try ui.radialGauge(orb1_x, orb1_y, 20.0, 3.5, 0.85, c_pink);
        try ui.push(.{ .rect = .{ orb1_x - 8, orb1_y - 8, 16, 16 }, .radii = .{ 8, 8, 8, 8 }, .fill_rgba = col(255, 255, 255, 245), .border_rgba = c_pink, .border_width = 2.0 });
        try ui.radialGauge(orb2_x, orb2_y, 20.0, 3.5, 0.85, c_cyan);
        try ui.push(.{ .rect = .{ orb2_x - 8, orb2_y - 8, 16, 16 }, .radii = .{ 8, 8, 8, 8 }, .fill_rgba = col(255, 255, 255, 245), .border_rgba = c_cyan, .border_width = 2.0 });

        // 2. Floating Frosted-Glass Physics HUD directly OVER the live deforming cloth!
        try ui.card(18, 14, 924, 48, 12, true);
        try ga.emitText(curr_buf, &ui.len, "BURIN // 2D SPRING-CLOTH + GRAVITY FIELD PHYSICS LAB", 36, 30, 15, col(241, 245, 249, 255), null);
        try ui.badge(576, 26, "84 MASS NODES", c_cyan);
        try ui.badge(712, 26, "2-BODY VORTEX", c_pink);
        try ui.badge(842, 26, "4X SUBSTEP", c_amber);

        // Bottom-right floating frosted-glass telemetry pill refracting the live cloth behind it!
        try ui.push(.{
            .rect = .{ 650, 384, 292, 138 },
            .radii = .{ 16, 16, 16, 16 },
            .fill_rgba = col(10, 15, 28, 140),
            .border_rgba = col(125, 211, 252, 150),
            .shadow_rgba = col(0, 0, 0, 190),
            .border_width = 1.4,
            .shadow_blur = 18.0,
            .shadow_offset_y = 6.0,
            .kind = @backingInt(Kind.backdrop_blur),
            .flags = Inst.FLAG_SPECULAR_RIM,
        });
        try ga.emitText(curr_buf, &ui.len, "KINETIC ENERGY + TENSION", 668, 400, 11, col(226, 232, 240, 255), null);

        var ordered_ke: [24]f32 = undefined;
        var k: usize = 0;
        while (k < 24) : (k += 1) {
            ordered_ke[k] = energy_hist[(hist_pos + k) % 24];
        }
        try burin.chart.ChartPainter.areaSparkline(&ui, 668, 424, 256, 62, &ordered_ke, c_amber, col(251, 191, 36, 55));
        try ga.emitText(curr_buf, &ui.len, "BACKDROP BLUR REFRACTING LIVE MESH", 668, 498, 10, c_cyan, null);

        burin.cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), bg, ga, scratch);

        var path_buf: [96]u8 = undefined;
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_physics/frame_{d:0>3}.png", .{frame});
        const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);
        try cwd.writeFile(io, .{ .sub_path = frame_path, .data = png_bytes });

        if (frame == 64) {
            try cwd.writeFile(io, .{ .sub_path = "demo/fluid_physics_lab.png", .data = png_bytes });
            const svg_buf = try gpa.alloc(u8, 262144);
            var sw = Io.Writer.fixed(svg_buf);
            try burin.svg_export.writeSvg(&sw, WIDTH, HEIGHT, bg, ui.slice());
            try cwd.writeFile(io, .{ .sub_path = "demo/fluid_physics_lab.svg", .data = sw.buffered() });
        }
    }

    std.debug.print("Fluid Physics Lab rendered: {d} frames ({d}x{d})\n", .{ FRAMES, WIDTH, HEIGHT });
}
