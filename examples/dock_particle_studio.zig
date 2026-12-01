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
const FRAMES: u32 = 90;
const MAX_INSTANCES: u32 = 2048;

const TREE_ITEMS = [_][]const u8{
    "SRC/KERNEL.ZIG",
    "SRC/DOCK.ZIG",
    "SRC/PARTICLES.ZIG",
    "SRC/NODE_GRAPH.ZIG",
    "SRC/VIRTUAL_LIST.ZIG",
    "SRC/CPU_RASTER.ZIG",
    "SHADERS/UBER.WGSL",
    "SHADERS/UBER.METAL",
};

const TERM_LOGS = [_][]const u8{
    "> ZIG BUILD TEST --SUMMARY ALL   -> 39/39 PASSED (43 MS)",
    "> ZIG BUILD WASM                 -> BURIN.WASM (607 KB)",
    "> ZIG BUILD REPLAY -OFast        -> 0 PIXEL DIFF PARITY",
    "> DOCK TREE SOLVE (4 PANES)      -> 0.9 US (ITERATIVE STACK)",
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/frames_dock");

    const pixels = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try gpa.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));
    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    ga.* = .{};
    ga.reset();

    // 1. Initialize 4-pane DockTree:
    // Root split horizontally -> Left Explorer (pane 1) | Right Workspace
    // Right Workspace split vertically -> Top Area | Bottom Terminal (pane 4)
    // Top Area split horizontally -> Center Particle Canvas (pane 2) | Right Inspector (pane 3)
    var dock: burin.dock.DockTree = .{ .gap = 10.0 };
    const root_idx = dock.initRoot(1, "WORKSPACE EXPLORER", col(56, 189, 248, 255));
    const sp_main = try dock.splitLeaf(root_idx, .horizontal, 0.24, 2, "PARTICLE FIELD CANVAS", col(192, 132, 252, 255));
    const sp_right_v = try dock.splitLeaf(sp_main.second, .vertical, 0.72, 4, "DETERMINISTIC BUILD STREAM", col(52, 211, 153, 255));
    _ = try dock.splitLeaf(sp_right_v.first, .horizontal, 0.64, 3, "LIVE TELEMETRY INSPECTOR", col(244, 114, 182, 255));

    // 2. Initialize deterministic ParticleField.
    var pf: burin.particles.ParticleField = .{ .drag = 1.4, .gravity_y = -24.0 };
    pf.reset(0xC0FFEE1234567890);
    const palette = [_]Color{
        col(56, 189, 248, 255),
        col(52, 211, 153, 255),
        col(192, 132, 252, 255),
        col(244, 114, 182, 255),
    };

    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    const bg = col(8, 12, 22, 255);
    const dark = burin.theme.resolve(true);

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES));
        const phase = t * std.math.pi * 2.0;

        // Smoothly animate split divider ratios to demonstrate live docking layout.
        dock.setRatio(root_idx, 0.23 + 0.03 * @sin(phase));
        dock.setRatio(sp_main.second, 0.70 + 0.04 * @cos(phase));
        dock.setRatio(sp_right_v.first, 0.62 + 0.05 * @sin(phase * 1.5));
        dock.solve(18.0, 78.0, @floatFromInt(WIDTH - 36), @floatFromInt(HEIGHT - 94));

        const r_exp = dock.rectForPane(1).?;
        const r_can = dock.rectForPane(2).?;
        const r_ins = dock.rectForPane(3).?;
        const r_trm = dock.rectForPane(4).?;

        // Spawn deterministic particle bursts inside the center Particle Field Canvas.
        const emitter_x = r_can[0] + r_can[2] * (0.5 + 0.25 * @cos(phase * 2.0));
        const emitter_y = r_can[1] + 30.0 + (r_can[3] - 30.0) * (0.55 + 0.20 * @sin(phase * 2.0));
        _ = pf.spawnBurst(emitter_x, emitter_y, 5, 25.0, 95.0, 4.2, 1.35, &palette);
        pf.step(1.0 / 30.0);

        var ui = burin.kit.DrawBuilder.init(curr_buf, dark, ga);

        // Ambient background glows.
        try ui.push(.{
            .rect = .{ emitter_x - 240.0, emitter_y - 240.0, 480.0, 480.0 },
            .fill_rgba = col(192, 132, 252, 55),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ 160.0 - 220.0, 260.0 - 220.0, 440.0, 440.0 },
            .fill_rgba = col(56, 189, 248, 45),
            .kind = @backingInt(Kind.glow),
        });

        // Top Header Bar.
        try ui.card(18, 14, 924, 52, 14, true);
        try ga.emitText(curr_buf, &ui.len, "BURIN // DOCKING SPLIT-PANE + PARTICLE STUDIO", 36, 32, 15, col(241, 245, 249, 255), null);
        try ui.badge(525, 28, "4 DOCK PANES", col(56, 189, 248, 255));
        try ui.badge(660, 28, "SPLITMIX64 FX", col(192, 132, 252, 255));
        try ui.badge(805, 28, "0 RECURSION", col(52, 211, 153, 255));

        // Emit all 4 DockTree pane frames and interactive split divider handles.
        try dock.emitFrames(&ui, ga);

        // Populate Pane 1: Left Workspace Explorer.
        const active_file: usize = (frame / 12) % TREE_ITEMS.len;
        var fi: usize = 0;
        while (fi < TREE_ITEMS.len) : (fi += 1) {
            const ry = r_exp[1] + 40.0 + @as(f32, @floatFromInt(fi)) * 34.0;
            if (ry + 28.0 > r_exp[1] + r_exp[3] - 8.0) break;
            const is_sel = (fi == active_file);
            try ui.push(.{
                .rect = .{ r_exp[0] + 10.0, ry, r_exp[2] - 20.0, 28.0 },
                .radii = .{ 7, 7, 7, 7 },
                .fill_rgba = if (is_sel) col(30, 64, 135, 195) else col(15, 23, 42, 145),
                .border_rgba = if (is_sel) col(56, 189, 248, 185) else col(255, 255, 255, 20),
                .border_width = 1.0,
            });
            try ga.emitText(curr_buf, &ui.len, TREE_ITEMS[fi], r_exp[0] + 20.0, ry + 8.0, 10, col(226, 232, 240, 255), null);
        }

        // Populate Pane 2: Center Particle Field Canvas.
        try pf.emit(&ui);
        // Emitter reticle ring.
        try ui.radialGauge(emitter_x, emitter_y, 18.0, 3.0, 0.75, col(56, 189, 248, 240));
        var pstat_buf: [64]u8 = undefined;
        const pstat = std.fmt.bufPrint(&pstat_buf, "ACTIVE PARTICLES: {d} / 256", .{pf.active_count}) catch "PARTICLES";
        try ga.emitText(curr_buf, &ui.len, pstat, r_can[0] + 14.0, r_can[1] + r_can[3] - 22.0, 11, col(192, 132, 252, 255), null);

        // Populate Pane 3: Right Telemetry Inspector.
        const ring_ratios = [_]f32{
            dock.nodes[root_idx].ratio,
            dock.nodes[sp_main.second].ratio,
            dock.nodes[sp_right_v.first].ratio,
        };
        const ring_cols = [_]Color{
            col(56, 189, 248, 255),
            col(52, 211, 153, 255),
            col(244, 114, 182, 255),
        };
        try burin.chart.ChartPainter.concentricRings(
            &ui,
            r_ins[0] + 62.0,
            r_ins[1] + 96.0,
            42.0,
            6.0,
            &ring_ratios,
            &ring_cols,
        );
        try ga.emitText(curr_buf, &ui.len, "SPLIT A", r_ins[0] + 122.0, r_ins[1] + 66.0, 11, col(56, 189, 248, 255), null);
        try ga.emitText(curr_buf, &ui.len, "SPLIT B", r_ins[0] + 122.0, r_ins[1] + 92.0, 11, col(52, 211, 153, 255), null);
        try ga.emitText(curr_buf, &ui.len, "SPLIT C", r_ins[0] + 122.0, r_ins[1] + 118.0, 11, col(244, 114, 182, 255), null);

        var bars: [10]f32 = undefined;
        var bi: usize = 0;
        while (bi < bars.len) : (bi += 1) {
            bars[bi] = 0.30 + 0.60 * (0.5 + 0.5 * @sin(phase + @as(f32, @floatFromInt(bi)) * 0.5));
        }
        if (r_ins[3] > 180.0) {
            try burin.chart.ChartPainter.barChart(
                &ui,
                r_ins[0] + 14.0,
                r_ins[1] + 156.0,
                @max(40.0, r_ins[2] - 28.0),
                @max(30.0, r_ins[3] - 172.0),
                &bars,
                col(56, 189, 248, 210),
                col(244, 114, 182, 255),
            );
        }

        // Populate Pane 4: Bottom Deterministic Build Stream.
        var ti: usize = 0;
        while (ti < TERM_LOGS.len) : (ti += 1) {
            const ty = r_trm[1] + 38.0 + @as(f32, @floatFromInt(ti)) * 20.0;
            if (ty + 14.0 > r_trm[1] + r_trm[3] - 6.0) break;
            try ga.emitText(curr_buf, &ui.len, TERM_LOGS[ti], r_trm[0] + 16.0, ty, 11, col(167, 243, 208, 255), null);
        }

        burin.cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), bg, ga, scratch);

        var path_buf: [96]u8 = undefined;
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_dock/frame_{d:0>3}.png", .{frame});
        const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);
        try cwd.writeFile(io, .{ .sub_path = frame_path, .data = png_bytes });

        if (frame == 48) {
            try cwd.writeFile(io, .{ .sub_path = "demo/dock_particle_studio.png", .data = png_bytes });
            const svg_buf = try gpa.alloc(u8, 262144);
            var sw = Io.Writer.fixed(svg_buf);
            try burin.svg_export.writeSvg(&sw, WIDTH, HEIGHT, bg, ui.slice());
            try cwd.writeFile(io, .{ .sub_path = "demo/dock_particle_studio.svg", .data = sw.buffered() });
        }
    }

    std.debug.print("Docking particle studio rendered: {d} frames ({d}x{d})\n", .{ FRAMES, WIDTH, HEIGHT });
}
