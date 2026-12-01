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

const QUERIES = [_][]const u8{
    "",
    "t",
    "te",
    "tel",
    "tele",
    "tele",
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/frames_deck");

    const pixels = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try gpa.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));
    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    ga.* = .{};
    ga.reset();

    // 1. Configure 2D GridSolver for background Bento cards.
    var grid: burin.grid.GridSolver = .{};
    grid.reset();
    grid.setColumns(&.{
        burin.grid.TrackSpec.px(250.0),
        burin.grid.TrackSpec.fr(1.0),
        burin.grid.TrackSpec.fr(1.0),
    });
    grid.setRows(&.{
        burin.grid.TrackSpec.px(52.0),
        burin.grid.TrackSpec.fr(1.0),
        burin.grid.TrackSpec.fr(1.0),
    });
    try grid.place(.{ .id = 1, .col = 0, .row = 0, .col_span = 3, .row_span = 1 }); // Header
    try grid.place(.{ .id = 2, .col = 0, .row = 1, .col_span = 1, .row_span = 2 }); // Left sidebar
    try grid.place(.{ .id = 3, .col = 1, .row = 1, .col_span = 2, .row_span = 1 }); // Top-right area chart
    try grid.place(.{ .id = 4, .col = 1, .row = 2, .col_span = 1, .row_span = 1 }); // Bottom-mid bar chart
    try grid.place(.{ .id = 5, .col = 2, .row = 2, .col_span = 1, .row_span = 1 }); // Bottom-right rings
    _ = grid.solve(0.0, 0.0, @floatFromInt(WIDTH), @floatFromInt(HEIGHT), 18.0, 14.0, 14.0);

    // 2. Register CommandPalette actions.
    var pal: burin.fuzzy.CommandPalette = .{};
    pal.reset();
    try pal.register(101, "TELEMETRY: EXPORT WIRE REPLAY LOG", "CTRL+E");
    try pal.register(102, "TELEMETRY: TOGGLE 120 HZ PERFRING", "CTRL+T");
    try pal.register(103, "TERMINAL: CLEAR VIRTUAL SCROLLBACK", "CTRL+K");
    try pal.register(104, "THEME: SWITCH DARK / LIGHT TOKENS", "CTRL+D");
    try pal.register(105, "LAYOUT: INSPECT 2D GRID TRACKS", "CTRL+G");
    try pal.register(106, "SHADER: RELOAD INSTANCED UBER-QUAD", "CTRL+R");

    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    const bg = col(9, 13, 24, 255);
    const dark = burin.theme.resolve(true);

    const r_hdr = grid.rectForId(1).?;
    const r_side = grid.rectForId(2).?;
    const r_area = grid.rectForId(3).?;
    const r_bars = grid.rectForId(4).?;
    const r_rings = grid.rectForId(5).?;

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES));
        const phase = t * std.math.pi * 2.0;

        var ui = burin.kit.DrawBuilder.init(curr_buf, dark, ga);

        // Ambient background aurora glows.
        try ui.push(.{
            .rect = .{ 240.0 + @sin(phase) * 70.0 - 270.0, 160.0 - 270.0, 540.0, 540.0 },
            .fill_rgba = col(56, 189, 248, 55),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ 720.0 - @cos(phase) * 60.0 - 260.0, 380.0 - 260.0, 520.0, 520.0 },
            .fill_rgba = col(168, 85, 247, 52),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ 480.0 - 290.0, 270.0 - 290.0, 580.0, 580.0 },
            .fill_rgba = col(16, 185, 129, 45),
            .kind = @backingInt(Kind.glow),
        });

        // Cell 1: Top Header.
        try ui.card(r_hdr[0], r_hdr[1], r_hdr[2], r_hdr[3], 14, true);
        try ga.emitText(curr_buf, &ui.len, "BURIN // 2D GRID SOLVER + COMMAND DECK", r_hdr[0] + 18, r_hdr[1] + 18, 15, col(241, 245, 249, 255), null);
        try ui.badge(r_hdr[0] + r_hdr[2] - 375, r_hdr[1] + 14, "CSS GRID 3X3", col(56, 189, 248, 255));
        try ui.badge(r_hdr[0] + r_hdr[2] - 245, r_hdr[1] + 14, "SDF CHARTS", col(52, 211, 153, 255));
        try ui.badge(r_hdr[0] + r_hdr[2] - 125, r_hdr[1] + 14, "FUZZY MATCH", col(192, 132, 252, 255));

        // Cell 2: Left Grid Track Inspector Sidebar.
        try ui.card(r_side[0], r_side[1], r_side[2], r_side[3], 16, true);
        try ga.emitText(curr_buf, &ui.len, "GRID TRACK SOLVER", r_side[0] + 16, r_side[1] + 16, 12, col(148, 163, 184, 255), null);
        const tracks_info = [_][]const u8{
            "COL 0   250 PX FIXED",
            "COL 1   1.0 FR (323 PX)",
            "COL 2   1.0 FR (323 PX)",
            "ROW 0   52 PX HEADER",
            "ROW 1   1.0 FR SPAN 2",
            "ROW 2   1.0 FR SPLIT",
        };
        var ti: usize = 0;
        while (ti < tracks_info.len) : (ti += 1) {
            const ry = r_side[1] + 44.0 + @as(f32, @floatFromInt(ti)) * 34.0;
            try ui.push(.{
                .rect = .{ r_side[0] + 14, ry, r_side[2] - 28, 28 },
                .radii = .{ 8, 8, 8, 8 },
                .fill_rgba = col(15, 23, 42, 165),
                .border_rgba = col(255, 255, 255, 25),
                .border_width = 1.0,
            });
            try ga.emitText(curr_buf, &ui.len, tracks_info[ti], r_side[0] + 24, ry + 8, 11, col(226, 232, 240, 255), null);
        }
        try ga.emitText(curr_buf, &ui.len, "MEMORY FOOTPRINT", r_side[0] + 16, r_side[1] + 266, 12, col(148, 163, 184, 255), null);
        try ui.progressBar(r_side[0] + 16, r_side[1] + 292, r_side[2] - 32, 10, 0.34, col(56, 189, 248, 255), col(52, 211, 153, 255));
        try ga.emitText(curr_buf, &ui.len, "ARENA: 348 / 1024 NODES", r_side[0] + 16, r_side[1] + 312, 11, col(148, 163, 184, 255), null);
        try ui.progressBar(r_side[0] + 16, r_side[1] + 344, r_side[2] - 32, 10, 0.22, col(192, 132, 252, 255), col(56, 189, 248, 255));
        try ga.emitText(curr_buf, &ui.len, "ATLAS: 22% R8 + RGBA8", r_side[0] + 16, r_side[1] + 364, 11, col(148, 163, 184, 255), null);

        // Cell 3: Top-Right Area Sparkline Chart.
        try ui.card(r_area[0], r_area[1], r_area[2], r_area[3], 16, true);
        try ga.emitText(curr_buf, &ui.len, "THROUGHPUT STREAM (AREA SPARKLINE)", r_area[0] + 18, r_area[1] + 16, 12, col(148, 163, 184, 255), null);
        var series: [24]f32 = undefined;
        var si: usize = 0;
        while (si < series.len) : (si += 1) {
            const x_f = @as(f32, @floatFromInt(si)) * 0.32 + phase;
            series[si] = 0.48 + 0.36 * @sin(x_f) + 0.12 * @cos(x_f * 2.1);
        }
        try burin.chart.ChartPainter.areaSparkline(
            &ui,
            r_area[0] + 18,
            r_area[1] + 46,
            r_area[2] - 36,
            r_area[3] - 64,
            &series,
            col(56, 189, 248, 255),
            col(56, 189, 248, 55),
        );

        // Cell 4: Bottom-Mid Multi-Bar Chart.
        try ui.card(r_bars[0], r_bars[1], r_bars[2], r_bars[3], 16, true);
        try ga.emitText(curr_buf, &ui.len, "FRAME STAGE DISTRIBUTION", r_bars[0] + 18, r_bars[1] + 16, 12, col(148, 163, 184, 255), null);
        var bars: [12]f32 = undefined;
        var bi: usize = 0;
        while (bi < bars.len) : (bi += 1) {
            const bf = @as(f32, @floatFromInt(bi)) * 0.55 + phase;
            bars[bi] = 0.35 + 0.55 * (0.5 + 0.5 * @sin(bf));
        }
        try burin.chart.ChartPainter.barChart(
            &ui,
            r_bars[0] + 18,
            r_bars[1] + 48,
            r_bars[2] - 36,
            r_bars[3] - 66,
            &bars,
            col(56, 189, 248, 210),
            col(52, 211, 153, 255),
        );

        // Cell 5: Bottom-Right Concentric Radial Rings.
        try ui.card(r_rings[0], r_rings[1], r_rings[2], r_rings[3], 16, true);
        try ga.emitText(curr_buf, &ui.len, "SUBSYSTEM BUDGETS", r_rings[0] + 18, r_rings[1] + 16, 12, col(148, 163, 184, 255), null);
        const ring_ratios = [_]f32{
            0.86 + 0.08 * @sin(phase),
            0.68 + 0.10 * @cos(phase),
            0.52 + 0.12 * @sin(phase * 1.5),
        };
        const ring_cols = [_]Color{
            col(56, 189, 248, 255),
            col(52, 211, 153, 255),
            col(192, 132, 252, 255),
        };
        try burin.chart.ChartPainter.concentricRings(
            &ui,
            r_rings[0] + 82,
            r_rings[1] + 118,
            52,
            7,
            &ring_ratios,
            &ring_cols,
        );
        try ga.emitText(curr_buf, &ui.len, "GPU   88%", r_rings[0] + 164, r_rings[1] + 82, 12, col(56, 189, 248, 255), null);
        try ga.emitText(curr_buf, &ui.len, "SIMD  72%", r_rings[0] + 164, r_rings[1] + 112, 12, col(52, 211, 153, 255), null);
        try ga.emitText(curr_buf, &ui.len, "WIRE  54%", r_rings[0] + 164, r_rings[1] + 142, 12, col(192, 132, 252, 255), null);

        // Foreground Modal: Frosted-Glass Command Palette Overlay.
        const q_idx = @min(QUERIES.len - 1, (frame * QUERIES.len) / FRAMES);
        const q_str = QUERIES[q_idx];
        const matches = pal.filter(q_str);

        const mx: f32 = 230.0;
        const my: f32 = 112.0;
        const mw: f32 = 500.0;
        const mh: f32 = 285.0;

        // Frosted-glass modal backdrop card.
        try ui.push(.{
            .rect = .{ mx, my, mw, mh },
            .radii = .{ 18, 18, 18, 18 },
            .fill_rgba = col(15, 23, 42, 185),
            .border_rgba = col(125, 211, 252, 180),
            .shadow_rgba = col(0, 0, 0, 210),
            .border_width = 1.5,
            .shadow_blur = 24.0,
            .shadow_offset_y = 8.0,
            .kind = @backingInt(Kind.backdrop_blur),
            .flags = Inst.FLAG_SPECULAR_RIM,
        });

        // Search input bar inside modal.
        try ui.push(.{
            .rect = .{ mx + 16, my + 16, mw - 32, 40 },
            .radii = .{ 10, 10, 10, 10 },
            .fill_rgba = col(8, 12, 22, 220),
            .border_rgba = col(56, 189, 248, 160),
            .border_width = 1.2,
        });
        var prompt_buf: [64]u8 = undefined;
        const prompt_str = std.fmt.bufPrint(&prompt_buf, "> {s}_", .{q_str}) catch ">";
        try ga.emitText(curr_buf, &ui.len, prompt_str, mx + 28, my + 29, 14, col(56, 189, 248, 255), null);
        try ui.badge(mx + mw - 126, my + 24, "FUZZY O(N)", col(52, 211, 153, 255));

        // Ranked fuzzy match rows.
        const vis_rows = @min(matches.len, 5);
        var ri: usize = 0;
        while (ri < vis_rows) : (ri += 1) {
            const m = matches[ri];
            const entry = &pal.entries[m.entry_index];
            const ry = my + 68.0 + @as(f32, @floatFromInt(ri)) * 40.0;
            const is_sel = (ri == 0);
            try ui.push(.{
                .rect = .{ mx + 16, ry, mw - 32, 34 },
                .radii = .{ 9, 9, 9, 9 },
                .fill_rgba = if (is_sel) col(30, 64, 135, 200) else col(15, 23, 42, 145),
                .border_rgba = if (is_sel) col(56, 189, 248, 195) else col(255, 255, 255, 22),
                .border_width = 1.0,
            });
            try ga.emitText(
                curr_buf,
                &ui.len,
                entry.titleSlice(),
                mx + 28,
                ry + 11,
                11,
                if (is_sel) col(255, 255, 255, 255) else col(203, 213, 225, 255),
                null,
            );
            try ga.emitText(
                curr_buf,
                &ui.len,
                entry.shortcutSlice(),
                mx + mw - 98,
                ry + 11,
                11,
                col(125, 211, 252, 235),
                null,
            );
        }

        burin.cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), bg, ga, scratch);

        var path_buf: [96]u8 = undefined;
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_deck/frame_{d:0>3}.png", .{frame});
        const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);
        try cwd.writeFile(io, .{ .sub_path = frame_path, .data = png_bytes });

        if (frame == 72) {
            try cwd.writeFile(io, .{ .sub_path = "demo/command_deck.png", .data = png_bytes });
            const svg_buf = try gpa.alloc(u8, 524288);
            var sw = Io.Writer.fixed(svg_buf);
            try burin.svg_export.writeSvg(&sw, WIDTH, HEIGHT, bg, ui.slice());
            try cwd.writeFile(io, .{ .sub_path = "demo/command_deck.svg", .data = sw.buffered() });
        }
    }

    std.debug.print("Command deck rendered: {d} frames ({d}x{d})\n", .{ FRAMES, WIDTH, HEIGHT });
}
