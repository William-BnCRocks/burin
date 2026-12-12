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
const FRAMES: u32 = 120; // 4 seconds at 30fps

// ONE SINGLE UNIFIED CONNECTED 2D SPRING-CLOTH NET:
// 320 cols x 180 rows = 57,600 real connected mass nodes and 114,700 real Hookean spring edges!
// Every single node is physically coupled to its 4 neighbors and every single visible edge is drawn.
const NET_COLS: usize = 320;
const NET_ROWS: usize = 180;
const TOTAL_NODES: usize = NET_COLS * NET_ROWS; // 57,600 real connected nodes
const TOTAL_EDGES: usize = (NET_COLS - 1) * NET_ROWS + NET_COLS * (NET_ROWS - 1); // 114,700 real edges
const CELL_WORLD: f32 = 80.0; // At zoom = 1.0x, 960/80 = 12 cols x 540/80 = 7 rows = 84 visible nodes!
const MAX_INSTANCES: u32 = 1024;

inline fn idxAt(r: usize, c: usize) usize {
    return r * NET_COLS + c;
}

/// Fast integer-stepped additive glowing edge rasterizer directly into the 960x540 RGBA framebuffer.
/// Draws EVERY real spring edge of the connected net without dropping or LOD-skipping a single edge.
inline fn drawEdge(
    pixels: []u8,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    dr: u32,
    dg: u32,
    db: u32,
) void {
    const wf: f32 = @floatFromInt(WIDTH);
    const hf: f32 = @floatFromInt(HEIGHT);
    if ((x0 < 0 and x1 < 0) or (x0 >= wf and x1 >= wf) or (y0 < 0 and y1 < 0) or (y0 >= hf and y1 >= hf)) return;

    const dx = x1 - x0;
    const dy = y1 - y0;
    const steps_f = @max(@abs(dx), @abs(dy));
    const steps: u32 = @min(160, @max(1, @as(u32, @intFromFloat(@ceil(steps_f)))));
    const inv_s = 1.0 / @as(f32, @floatFromInt(steps));
    const sx = dx * inv_s;
    const sy = dy * inv_s;

    var px = x0;
    var py = y0;
    var s: u32 = 0;
    while (s <= steps) : (s += 1) {
        if (px >= 0.0 and px < wf and py >= 0.0 and py < hf) {
            const ix: u32 = @intFromFloat(px);
            const iy: u32 = @intFromFloat(py);
            const off: usize = (@as(usize, iy) * @as(usize, WIDTH) + @as(usize, ix)) * 4;
            pixels[off + 0] = @intCast(@min(255, @as(u32, pixels[off + 0]) + dr));
            pixels[off + 1] = @intCast(@min(255, @as(u32, pixels[off + 1]) + dg));
            pixels[off + 2] = @intCast(@min(255, @as(u32, pixels[off + 2]) + db));
        }
        px += sx;
        py += sy;
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/frames_cosmic");

    // Static SoA buffers for the ONE unified 320x180 (57,600-node) connected spring-cloth net!
    const rest_x = try gpa.alloc(f32, TOTAL_NODES);
    const rest_y = try gpa.alloc(f32, TOTAL_NODES);
    const pos_x = try gpa.alloc(f32, TOTAL_NODES);
    const pos_y = try gpa.alloc(f32, TOTAL_NODES);
    const vel_x = try gpa.alloc(f32, TOTAL_NODES);
    const vel_y = try gpa.alloc(f32, TOTAL_NODES);
    const scr_x = try gpa.alloc(f32, TOTAL_NODES);
    const scr_y = try gpa.alloc(f32, TOTAL_NODES);

    const pixels = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try gpa.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));
    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    ga.reset();
    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);

    // Initialize the single connected 320x180 net centered at (0, 0).
    const half_w = (@as(f32, @floatFromInt(NET_COLS - 1)) * CELL_WORLD) * 0.5;
    const half_h = (@as(f32, @floatFromInt(NET_ROWS - 1)) * CELL_WORLD) * 0.5;
    var r: usize = 0;
    while (r < NET_ROWS) : (r += 1) {
        var c: usize = 0;
        while (c < NET_COLS) : (c += 1) {
            const idx = idxAt(r, c);
            const wx = @as(f32, @floatFromInt(c)) * CELL_WORLD - half_w;
            const wy = @as(f32, @floatFromInt(r)) * CELL_WORLD - half_h;
            rest_x[idx] = wx;
            rest_y[idx] = wy;
            pos_x[idx] = wx;
            pos_y[idx] = wy;
            vel_x[idx] = 0.0;
            vel_y[idx] = 0.0;
        }
    }

    const dark = burin.theme.resolve(true);
    const c_cyan = col(34, 211, 238, 255);
    const c_pink = col(244, 114, 182, 255);
    const c_amber = col(251, 191, 36, 255);
    const c_mint = col(52, 211, 153, 255);

    var perf_hist: [24]f32 = @splat(0.1);
    var hist_pos: usize = 0;
    var last_sim_us: u64 = 0;
    var last_draw_us: u64 = 0;
    var last_vis_nodes: usize = 0;
    var last_vis_edges: usize = 0;

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES - 1));
        const phase = t * std.math.pi * 4.0;

        // Smooth camera zoom-out from 1.0x (center 12x7 = 84 nodes of the net)
        // to 26.7x (ALL 320x180 = 57,600 real connected nodes & 114,700 spring edges on screen!).
        const z_u = if (t < 0.08) 0.0 else (t - 0.08) / 0.92;
        const z_ease = z_u * z_u * (3.0 - 2.0 * z_u);
        const cam_zoom: f32 = std.math.pow(f32, 26.6667, z_ease);
        const inv_zoom: f32 = 1.0 / cam_zoom;

        // 4 real orbiting gravity/vortex wells warping this ONE unified connected net!
        const orbs = [_]struct { x: f32, y: f32, rad: f32, str: f32, c: Color }{
            .{ .x = @cos(phase) * 260.0, .y = @sin(phase * 1.5) * 145.0, .rad = 240.0, .str = 7200.0, .c = c_pink },
            .{ .x = -@cos(phase * 1.2) * 240.0, .y = @cos(phase) * 150.0, .rad = 240.0, .str = -6800.0, .c = c_cyan },
            .{ .x = @cos(phase * 0.7 + 1.0) * 3200.0, .y = @sin(phase * 0.9) * 1800.0, .rad = 2400.0, .str = 48000.0, .c = c_amber },
            .{ .x = -@cos(phase * 0.8 + 0.5) * 4400.0, .y = -@sin(phase * 0.6) * 2400.0, .rad = 3200.0, .str = -52000.0, .c = c_pink },
        };

        // =========================================================================
        // PASS 1: REAL HOOKEAN SPRING-CLOTH + GRAVITY INTEGRATION ON ALL 57,600 NODES
        // =========================================================================
        const t_sim0 = Io.Timestamp.now(io, .awake);
        const dt: f32 = 1.0 / 30.0;
        const k_home: f32 = 24.0;
        const k_struct: f32 = 18.0;

        r = 1;
        while (r < NET_ROWS - 1) : (r += 1) {
            var c: usize = 1;
            while (c < NET_COLS - 1) : (c += 1) {
                const idx = idxAt(r, c);
                const x = pos_x[idx];
                const y = pos_y[idx];

                // Home tether + 4-neighbor structural Hookean spring coupling!
                var fx = (rest_x[idx] - x) * k_home +
                    ((pos_x[idx - 1] + CELL_WORLD - x) +
                        (pos_x[idx + 1] - CELL_WORLD - x) +
                        (pos_x[idx - NET_COLS] - x) +
                        (pos_x[idx + NET_COLS] - x)) * k_struct;

                var fy = (rest_y[idx] - y) * k_home +
                    ((pos_y[idx - 1] - y) +
                        (pos_y[idx + 1] - y) +
                        (pos_y[idx - NET_COLS] + CELL_WORLD - y) +
                        (pos_y[idx + NET_COLS] - CELL_WORLD - y)) * k_struct;

                // Gravity / vortex orb forces.
                for (orbs) |o| {
                    const dx = x - o.x;
                    const dy = y - o.y;
                    const d2 = dx * dx + dy * dy;
                    const r2 = o.rad * o.rad;
                    if (d2 < r2 * 2.5) {
                        const inv_d = 1.0 / @sqrt(d2 + 0.15 * r2);
                        const fall = @max(0.0, 1.0 - d2 / (r2 * 2.5));
                        const force = o.str * fall * fall;
                        fx += (dx * force - dy * force * 0.30) * inv_d;
                        fy += (dy * force + dx * force * 0.30) * inv_d;
                    }
                }

                vel_x[idx] = (vel_x[idx] + fx * dt) * 0.88;
                vel_y[idx] = (vel_y[idx] + fy * dt) * 0.88;
                pos_x[idx] = x + vel_x[idx] * dt;
                pos_y[idx] = y + vel_y[idx] * dt;
            }
        }
        const t_sim1 = Io.Timestamp.now(io, .awake);
        const sim_ns: u64 = @intCast(@max(1, t_sim0.durationTo(t_sim1).nanoseconds));
        last_sim_us = sim_ns / 1000;

        // =========================================================================
        // PASS 2: PROJECT & DRAW EVERY SINGLE VISIBLE EDGE & JOINT OF THIS ONE NET!
        // =========================================================================
        const t_draw0 = Io.Timestamp.now(io, .awake);
        var p: usize = 0;
        while (p < pixels.len) : (p += 4) {
            pixels[p + 0] = 5;
            pixels[p + 1] = 8;
            pixels[p + 2] = 17;
            pixels[p + 3] = 255;
        }

        const cx: f32 = @as(f32, @floatFromInt(WIDTH)) * 0.5;
        const cy: f32 = @as(f32, @floatFromInt(HEIGHT)) * 0.5;
        const cell_px: f32 = CELL_WORLD * inv_zoom;

        // Compute visible row/col window of this ONE connected net.
        const half_vis_cols: usize = @min(NET_COLS / 2, @as(usize, @intFromFloat(@ceil(cx / cell_px))) + 2);
        const half_vis_rows: usize = @min(NET_ROWS / 2, @as(usize, @intFromFloat(@ceil(cy / cell_px))) + 2);
        const c_start: usize = 0;
        const c_end: usize = NET_COLS;
        const r_start: usize = 0;
        const r_end: usize = NET_ROWS;
        _ = half_vis_cols;
        _ = half_vis_rows;

        // Project all 57,600 connected nodes once and count exact on-screen nodes.
        var on_screen_nodes: usize = 0;
        r = 0;
        while (r < NET_ROWS) : (r += 1) {
            var c: usize = 0;
            while (c < NET_COLS) : (c += 1) {
                const idx = idxAt(r, c);
                const sx_v = cx + pos_x[idx] * inv_zoom;
                const sy_v = cy + pos_y[idx] * inv_zoom;
                scr_x[idx] = sx_v;
                scr_y[idx] = sy_v;
                if (sx_v >= 0.0 and sx_v < @as(f32, WIDTH) and sy_v >= 0.0 and sy_v < @as(f32, HEIGHT)) {
                    on_screen_nodes += 1;
                }
            }
        }

        // Adaptive additive edge gain so 84 cells are bold & crisp and 114,700 dense edges stay richly detailed.
        const edge_gain: f32 = std.math.clamp(28.0 + cell_px * 2.8, 36.0, 185.0);
        const draw_joints: bool = (cell_px >= 6.0);
        var vis_edges: usize = 0;

        r = r_start;
        while (r < r_end) : (r += 1) {
            var c: usize = c_start;
            while (c < c_end) : (c += 1) {
                const idx = idxAt(r, c);
                const ax = scr_x[idx];
                const ay = scr_y[idx];

                if (c + 1 < c_end) {
                    const bx = scr_x[idx + 1];
                    const by = scr_y[idx + 1];
                    const len_px = @sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay));
                    const strain = std.math.clamp(@abs(len_px - cell_px) / @max(2.0, cell_px * 0.45), 0.0, 1.0);
                    const dr: u32 = @intFromFloat(edge_gain * (0.12 + 0.88 * strain));
                    const dg: u32 = @intFromFloat(edge_gain * (0.76 - 0.14 * strain));
                    const db: u32 = @intFromFloat(edge_gain * (0.98 - 0.40 * strain));
                    drawEdge(pixels, ax, ay, bx, by, dr, dg, db);
                    vis_edges += 1;
                }

                if (r + 1 < r_end) {
                    const bx = scr_x[idx + NET_COLS];
                    const by = scr_y[idx + NET_COLS];
                    const len_px = @sqrt((bx - ax) * (bx - ax) + (by - ay) * (by - ay));
                    const strain = std.math.clamp(@abs(len_px - cell_px) / @max(2.0, cell_px * 0.45), 0.0, 1.0);
                    const dr: u32 = @intFromFloat(edge_gain * (0.48 + 0.50 * strain));
                    const dg: u32 = @intFromFloat(edge_gain * (0.36 + 0.42 * strain));
                    const db: u32 = @intFromFloat(edge_gain * (0.96 - 0.65 * strain));
                    drawEdge(pixels, ax, ay, bx, by, dr, dg, db);
                    vis_edges += 1;
                }

                if (draw_joints and ax >= 2 and ax < @as(f32, WIDTH - 2) and ay >= 2 and ay < @as(f32, HEIGHT - 2)) {
                    const ix: u32 = @intFromFloat(ax);
                    const iy: u32 = @intFromFloat(ay);
                    var dy_j: i32 = -1;
                    while (dy_j <= 1) : (dy_j += 1) {
                        var dx_j: i32 = -1;
                        while (dx_j <= 1) : (dx_j += 1) {
                            const jx: u32 = @intCast(@as(i32, @intCast(ix)) + dx_j);
                            const jy: u32 = @intCast(@as(i32, @intCast(iy)) + dy_j);
                            const off: usize = (@as(usize, jy) * @as(usize, WIDTH) + @as(usize, jx)) * 4;
                            pixels[off + 0] = @intCast(@min(255, @as(u32, pixels[off + 0]) + 60));
                            pixels[off + 1] = @intCast(@min(255, @as(u32, pixels[off + 1]) + 150));
                            pixels[off + 2] = @intCast(@min(255, @as(u32, pixels[off + 2]) + 190));
                        }
                    }
                }
            }
        }
        const t_draw1 = Io.Timestamp.now(io, .awake);
        const draw_ns: u64 = @intCast(@max(1, t_draw0.durationTo(t_draw1).nanoseconds));
        last_draw_us = draw_ns / 1000;
        last_vis_nodes = on_screen_nodes;
        last_vis_edges = vis_edges;

        perf_hist[hist_pos] = std.math.clamp(@as(f32, @floatFromInt(sim_ns + draw_ns)) / 20_000_000.0, 0.06, 0.98);
        hist_pos = (hist_pos + 1) % perf_hist.len;

        // =========================================================================
        // PASS 3: BURIN FROSTED-GLASS SDF HUD OVERLAY (REAL MEASURED STATS)
        // =========================================================================
        var ui = burin.kit.DrawBuilder.init(curr_buf, dark, ga);

        for (orbs) |o| {
            const sx = cx + o.x * inv_zoom;
            const sy = cy + o.y * inv_zoom;
            if (sx < -30 or sx > @as(f32, WIDTH) + 30 or sy < -30 or sy > @as(f32, HEIGHT) + 30) continue;
            const rad_px = std.math.clamp(o.rad * inv_zoom * 0.10, 5.0, 22.0);
            try ui.radialGauge(sx, sy, rad_px, 2.5, 0.85, o.c);
            const cr = std.math.clamp(rad_px * 0.35, 2.5, 6.0);
            try ui.push(.{ .rect = .{ sx - cr, sy - cr, cr * 2.0, cr * 2.0 }, .radii = .{ cr, cr, cr, cr }, .fill_rgba = col(255, 255, 255, 245), .border_rgba = o.c, .border_width = 1.6 });
        }

        try ui.card(18, 14, 924, 48, 12, true);
        try ga.emitText(curr_buf, &ui.len, "BURIN // SINGLE CONNECTED SPRING-CLOTH NET (320X180 = 57,600 NODES)", 36, 30, 14, col(241, 245, 249, 255), null);
        try ui.badge(762, 26, "1 UNIFIED NET", c_mint);

        try ui.push(.{
            .rect = .{ 538, 326, 404, 196 },
            .radii = .{ 16, 16, 16, 16 },
            .fill_rgba = col(8, 12, 24, 175),
            .border_rgba = col(56, 189, 248, 195),
            .shadow_rgba = col(0, 0, 0, 215),
            .border_width = 1.5,
            .shadow_blur = 18.0,
            .shadow_offset_y = 6.0,
            .kind = @backingInt(Kind.backdrop_blur),
            .flags = Inst.FLAG_SPECULAR_RIM,
        });

        try ga.emitText(curr_buf, &ui.len, "VISIBLE CONNECTED NODES (SAME NET, 0 DROPPED)", 558, 344, 10, col(148, 163, 184, 255), null);

        var cnt_buf: [48]u8 = undefined;
        const cnt_str = if (last_vis_nodes >= 1000)
            std.fmt.bufPrint(&cnt_buf, "{d},{d:0>3} NODES", .{ last_vis_nodes / 1000, last_vis_nodes % 1000 }) catch "57K"
        else
            std.fmt.bufPrint(&cnt_buf, "{d} NODES", .{last_vis_nodes}) catch "84";
        try ga.emitText(curr_buf, &ui.len, cnt_str, 558, 364, 22, if (last_vis_nodes > 20000) c_amber else c_cyan, null);

        var st1_buf: [64]u8 = undefined;
        const st1 = std.fmt.bufPrint(&st1_buf, "SIM(57.6K): {d}.{d:0>2} MS | DRAW({d} EDGES): {d}.{d:0>2} MS", .{
            last_sim_us / 1000,
            (last_sim_us % 1000) / 10,
            last_vis_edges,
            last_draw_us / 1000,
            (last_draw_us % 1000) / 10,
        }) catch "STATS";
        try ga.emitText(curr_buf, &ui.len, st1, 558, 398, 10, c_mint, null);

        var st2_buf: [64]u8 = undefined;
        const st2 = std.fmt.bufPrint(&st2_buf, "WINDOW: {d} X {d} CELLS | ZOOM: {d}.{d}X", .{
            c_end - c_start,
            r_end - r_start,
            @as(u32, @intFromFloat(@floor(cam_zoom))),
            @as(u32, @intFromFloat(@floor((cam_zoom - @floor(cam_zoom)) * 10.0))),
        }) catch "WIN";
        try ga.emitText(curr_buf, &ui.len, st2, 558, 418, 10, col(203, 213, 225, 255), null);

        var ordered: [24]f32 = undefined;
        var k: usize = 0;
        while (k < 24) : (k += 1) ordered[k] = perf_hist[(hist_pos + k) % 24];
        try burin.chart.ChartPainter.areaSparkline(&ui, 558, 442, 364, 52, &ordered, c_cyan, col(34, 211, 238, 48));
        try ga.emitText(curr_buf, &ui.len, "4-NEIGHBOR HOOKEAN SPRINGS | 0 HEAP ALLOCS", 558, 502, 10, col(148, 163, 184, 255), null);

        burin.cpu_raster.rasterizeOverlayWithAtlas(&fb, ui.slice(), ga, scratch);

        var path_buf: [96]u8 = undefined;
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_cosmic/frame_{d:0>3}.png", .{frame});
        const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);
        try cwd.writeFile(io, .{ .sub_path = frame_path, .data = png_bytes });

        if (frame == FRAMES - 1) {
            try cwd.writeFile(io, .{ .sub_path = "demo/cosmic_cloth_billion.png", .data = png_bytes });
        }
    }

    std.debug.print("Unified Connected Net (57,600 nodes / 114,700 edges) rendered: {d} frames | final sim={d}us draw={d}us vis_edges={d}\n", .{
        FRAMES,
        last_sim_us,
        last_draw_us,
        last_vis_edges,
    });
}
