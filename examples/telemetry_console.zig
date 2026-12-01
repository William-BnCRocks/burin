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

const LOG_TEMPLATES = [_][]const u8{
    "SYNC   128B wire batch flushed -> 0 heap allocs",
    "LAYOUT 512 nodes solved in 18.1 us (0.018 ms)",
    "SPRING 512 springs integrated at 120 Hz fixed dt",
    "ATLAS  glyph + RGBA8 shelf hit ratio 99.4%",
    "DAMAGE partial-present coalesced 2 dirty rects",
    "PARITY CPU oracle vs wire replay: 0 pixel diff",
    "A11Y   incremental tree diff: +0 UPD 1 -0",
    "GPU    instanced uber-quad drawcall: 1 pass",
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/frames_console");

    const pixels = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try gpa.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));
    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    ga.* = .{};
    ga.reset();

    const vlist = try gpa.create(burin.virtual_list.VirtualHeightIndex);
    vlist.initUniform(65536, 26.0);
    var r_idx: u32 = 0;
    while (r_idx < 2048) : (r_idx += 5) {
        vlist.setHeight(r_idx, 32.0);
    }

    var perf: burin.profiler.PerfRing = .{};
    var damage: burin.damage.DamageTracker = .{};
    var tl: burin.anim_timeline.Timeline = .{};
    tl.reset(3.0, true);
    const tr_scroll = try tl.addTrack(1);
    try tr_scroll.addKeyframe(0.0, 0.0, .linear);
    try tr_scroll.addKeyframe(1.5, 420.0, .cubic_in_out);
    try tr_scroll.addKeyframe(3.0, 860.0, .cubic_in_out);

    const tr_load = try tl.addTrack(2);
    try tr_load.addKeyframe(0.0, 0.62, .linear);
    try tr_load.addKeyframe(1.2, 0.91, .expo_out);
    try tr_load.addKeyframe(2.4, 0.74, .cubic_in_out);
    try tr_load.addKeyframe(3.0, 0.62, .quad_out);

    var tb: burin.text_layout.TextBlock = .{};
    const inspector_copy =
        "Zero-alloc deterministic UI kernel: 65,536 virtual rows via O(log N) Fenwick sums, 128-frame PerfRing percentiles, and partial-present damage rects.";
    tb.layoutText(inspector_copy, 12, 1.45, 250.0);

    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    const prev_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    var prev_len: u32 = 0;

    const bg = col(8, 12, 22, 255);
    const dark = burin.theme.resolve(true);

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES));
        const wave = 0.5 + 0.5 * @sin(t * std.math.pi * 4.0);
        const scroll_y = tl.sample(1);
        const gpu_load = tl.sample(2);

        perf.record(.{
            .frame_index = frame + 1,
            .layout_ns = 17500 + @as(u32, @intFromFloat(wave * 1800.0)),
            .spring_ns = 780 + (frame % 7) * 24,
            .paint_ns = 4100 + @as(u32, @intFromFloat(gpu_load * 1400.0)),
            .node_count = 512,
            .instance_count = 320,
            .active_springs = 48,
            .damage_pct = 12.0 + wave * 8.0,
        });
        const pct = perf.totalTimePercentiles();

        var ui = burin.kit.DrawBuilder.init(curr_buf, dark, ga);

        // Ambient aurora background glows.
        try ui.push(.{
            .rect = .{ 160.0 + wave * 90.0 - 260.0, 120.0 - 260.0, 520.0, 520.0 },
            .fill_rgba = col(30, 144, 255, 58),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ 780.0 - wave * 60.0 - 280.0, 420.0 - 280.0, 560.0, 560.0 },
            .fill_rgba = col(16, 210, 150, 52),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ 480.0 - 220.0, 70.0 - 220.0, 440.0, 440.0 },
            .fill_rgba = col(138, 92, 246, 44),
            .kind = @backingInt(Kind.glow),
        });

        // Top glass header bar.
        try ui.card(20, 16, 920, 54, 14, true);
        try ga.emitText(curr_buf, &ui.len, "BURIN // KERNEL TELEMETRY CONSOLE", 38, 35, 16, col(240, 246, 255, 255), null);
        try ui.badge(515, 31, "65,536 ROWS", col(56, 189, 248, 255));
        try ui.badge(640, 31, "0 HEAP ALLOCS", col(52, 211, 153, 255));
        try ui.badge(782, 31, "120 HZ LOCK", col(167, 139, 250, 255));

        // Left panel: Virtualized 65k-row Event Stream.
        try ui.card(20, 86, 606, 434, 16, true);
        try ga.emitText(curr_buf, &ui.len, "VIRTUALIZED EVENT LOG (FENWICK O(LOG N))", 38, 104, 13, col(148, 163, 184, 255), null);

        var scroll_label_buf: [48]u8 = undefined;
        const first_row = vlist.findIndexAtY(scroll_y);
        const scroll_label = std.fmt.bufPrint(&scroll_label_buf, "ROW #{d} / 65536", .{first_row}) catch "ROW";
        try ga.emitText(curr_buf, &ui.len, scroll_label, 470, 104, 12, col(56, 189, 248, 255), null);

        const list_top: f32 = 130.0;
        const list_bottom: f32 = 496.0;
        var row_i: u32 = first_row;
        while (row_i < vlist.item_count) : (row_i += 1) {
            const ry = list_top + (vlist.offsetOf(row_i) - scroll_y);
            const rh = vlist.heights[row_i];
            if (ry > list_bottom - 20.0) break;
            if (ry + rh < list_top) continue;

            const is_hot = (row_i % 5 == 0);
            const row_fill = if (is_hot) col(30, 58, 110, 115) else col(17, 25, 42, 135);
            const row_border = if (is_hot) col(56, 189, 248, 110) else col(255, 255, 255, 22);
            try ui.push(.{
                .rect = .{ 34, ry, 578, rh - 4.0 },
                .radii = .{ 8, 8, 8, 8 },
                .fill_rgba = row_fill,
                .border_rgba = row_border,
                .border_width = 1.0,
            });
            const dot_col = switch (row_i % 3) {
                0 => col(52, 211, 153, 255),
                1 => col(56, 189, 248, 255),
                else => col(167, 139, 250, 255),
            };
            try ui.push(.{
                .rect = .{ 44, ry + (rh - 12.0) * 0.5, 8, 8 },
                .radii = .{ 4, 4, 4, 4 },
                .fill_rgba = dot_col,
            });

            var line_buf: [80]u8 = undefined;
            const tpl = LOG_TEMPLATES[row_i % LOG_TEMPLATES.len];
            const line_str = std.fmt.bufPrint(&line_buf, "{d:0>5}  {s}", .{ row_i, tpl }) catch tpl;
            try ga.emitText(curr_buf, &ui.len, line_str, 62, ry + 6.0, 11, col(226, 232, 240, 255), null);
        }

        // Right-top card: PerfRing Latency Sparkline & Percentiles.
        try ui.card(642, 86, 298, 214, 16, true);
        try ga.emitText(curr_buf, &ui.len, "FRAME BUDGET (PERFRING-128)", 660, 104, 12, col(148, 163, 184, 255), null);

        var p50_buf: [32]u8 = undefined;
        const p50_str = std.fmt.bufPrint(&p50_buf, "P50 {d}.{d} US", .{ pct.p50_ns / 1000, (pct.p50_ns % 1000) / 100 }) catch "P50";
        var p99_buf: [32]u8 = undefined;
        const p99_str = std.fmt.bufPrint(&p99_buf, "P99 {d}.{d} US", .{ pct.p99_ns / 1000, (pct.p99_ns % 1000) / 100 }) catch "P99";
        try ui.badge(660, 126, p50_str, col(52, 211, 153, 255));
        try ui.badge(790, 126, p99_str, col(244, 114, 182, 255));

        const sp_x0: f32 = 662.0;
        const sp_y_base: f32 = 248.0;
        const sp_w: f32 = 258.0;
        const sp_h: f32 = 68.0;
        try ui.push(.{
            .rect = .{ sp_x0 - 4.0, sp_y_base - sp_h - 4.0, sp_w + 8.0, sp_h + 12.0 },
            .radii = .{ 10, 10, 10, 10 },
            .fill_rgba = col(10, 15, 28, 190),
            .border_rgba = col(255, 255, 255, 28),
            .border_width = 1.0,
        });
        const vis_pts: u32 = @min(perf.count, 36);
        if (vis_pts >= 2) {
            var k: u32 = 0;
            while (k + 1 < vis_pts) : (k += 1) {
                const idx0 = (perf.head + burin.profiler.PERF_HISTORY - vis_pts + k) % burin.profiler.PERF_HISTORY;
                const idx1 = (idx0 + 1) % burin.profiler.PERF_HISTORY;
                const s0 = perf.samples[idx0];
                const s1 = perf.samples[idx1];
                const v0 = (@as(f32, @floatFromInt(s0.layout_ns + s0.spring_ns + s0.paint_ns)) - 21000.0) / 5500.0;
                const v1 = (@as(f32, @floatFromInt(s1.layout_ns + s1.spring_ns + s1.paint_ns)) - 21000.0) / 5500.0;
                const x0 = sp_x0 + (@as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(vis_pts - 1))) * sp_w;
                const x1 = sp_x0 + (@as(f32, @floatFromInt(k + 1)) / @as(f32, @floatFromInt(vis_pts - 1))) * sp_w;
                const y0 = sp_y_base - std.math.clamp(v0, 0.1, 0.95) * sp_h;
                const y1 = sp_y_base - std.math.clamp(v1, 0.1, 0.95) * sp_h;
                try ui.push(.{
                    .rect = .{ x0, y0, x1, y1 },
                    .radii = .{ 2.2, 0, 0, 0 },
                    .fill_rgba = col(56, 189, 248, 255),
                    .kind = @backingInt(Kind.segment),
                });
            }
        }
        try ui.progressBar(660, 272, 262, 10, gpu_load, col(56, 189, 248, 255), col(52, 211, 153, 255));

        // Right-bottom card: Radial Gauges + Wrapped TextBlock Inspector.
        try ui.card(642, 314, 298, 206, 16, true);
        try ui.radialGauge(698, 368, 28, 6, gpu_load, col(56, 189, 248, 255));
        try ga.emitText(curr_buf, &ui.len, "GPU", 686, 362, 11, col(240, 246, 255, 255), null);
        try ui.radialGauge(790, 368, 28, 6, 0.94, col(52, 211, 153, 255));
        try ga.emitText(curr_buf, &ui.len, "HIT", 778, 362, 11, col(240, 246, 255, 255), null);
        try ui.toggleSwitch(862, 355, 0.5 + 0.5 * @sin(t * std.math.pi * 2.0), col(52, 211, 153, 255));

        var li: u32 = 0;
        while (li < tb.line_count and li < 5) : (li += 1) {
            const line = tb.lines[li];
            const slice = inspector_copy[line.start_byte..line.end_byte];
            try ga.emitText(curr_buf, &ui.len, slice, 660, 412.0 + line.y_offset, 11, col(203, 213, 225, 255), null);
        }

        if (prev_len > 0) {
            damage.diffInstances(prev_buf[0..prev_len], ui.slice(), @floatFromInt(WIDTH), @floatFromInt(HEIGHT));
        }

        burin.cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), bg, ga, scratch);

        var path_buf: [96]u8 = undefined;
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_console/frame_{d:0>3}.png", .{frame});
        const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);
        try cwd.writeFile(io, .{ .sub_path = frame_path, .data = png_bytes });

        if (frame == 45) {
            try cwd.writeFile(io, .{ .sub_path = "demo/telemetry_console.png", .data = png_bytes });
            const svg_buf = try gpa.alloc(u8, 524288);
            var sw = Io.Writer.fixed(svg_buf);
            try burin.svg_export.writeSvgWithAtlas(&sw, WIDTH, HEIGHT, bg, ui.slice(), ga);
            try cwd.writeFile(io, .{ .sub_path = "demo/telemetry_console.svg", .data = sw.buffered() });
        }

        @memcpy(prev_buf[0..ui.len], curr_buf[0..ui.len]);
        prev_len = ui.len;
        tl.advance(1.0 / 30.0);
    }

    std.debug.print("Telemetry console rendered: {d} frames ({d}x{d}), last damage rects={d}\n", .{
        FRAMES,
        WIDTH,
        HEIGHT,
        damage.count,
    });
}
