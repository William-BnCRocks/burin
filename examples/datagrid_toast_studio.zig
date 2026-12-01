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

const SERVICE_NAMES = [_][]const u8{
    "WIRE-GATEWAY",
    "SDF-COMPOSITOR",
    "GLYPH-SHELF-R8",
    "SPRING-SOLVER",
    "FENWICK-65K",
    "DAMAGE-TRACKER",
    "A11Y-SNAPSHOT",
    "WASM-BRIDGE",
    "METAL-BACKEND",
    "WGPU-PIPELINE",
};

const BASE_LAT = [_]f64{ 14.2, 22.8, 8.4, 0.9, 0.1, 4.7, 11.3, 18.6, 15.1, 19.4 };
const BASE_QPS = [_]f64{ 94.0, 120.0, 210.0, 480.0, 950.0, 310.0, 145.0, 88.0, 120.0, 120.0 };

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/frames_grid");

    const pixels = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try gpa.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));
    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    ga.* = .{};
    ga.reset();

    var dg: burin.data_grid.DataGrid = .{};
    var toasts: burin.toast.ToastStack = .{};
    toasts.reset();

    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    const bg = col(8, 12, 22, 255);
    const dark = burin.theme.resolve(true);

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES));
        const phase = t * std.math.pi * 2.0;

        // Schedule spring-animated notification toasts across the 90-frame timeline.
        if (frame == 0) {
            try toasts.push(1, .info, "SORT MODE: P99 LATENCY", "INSERTION SORT O(N) ZERO ALLOC", 3.5);
        } else if (frame == 12) {
            try toasts.push(2, .success, "PARITY VERIFIED", "CPU ORACLE VS WIRE: 0 PIXEL DIFF", 3.5);
        } else if (frame == 28) {
            try toasts.push(3, .alert, "DAMAGE BURST COALESCE", "16 DIRTY RECTS MERGED TO 2", 3.5);
        } else if (frame == 50) {
            try toasts.push(4, .info, "SORT MODE: THROUGHPUT", "RE-RANKED 10 SUBSYSTEMS LIVE", 3.5);
        }
        toasts.step(1.0 / 30.0);

        // Rebuild DataGrid rows with live-varying deterministic metrics.
        dg.reset();
        dg.setColumns(&.{
            burin.data_grid.ColumnSpec.init("SUBSYSTEM", 180.0, .left, false),
            burin.data_grid.ColumnSpec.init("P99 LAT", 118.0, .right, true),
            burin.data_grid.ColumnSpec.init("THROUGHPUT", 136.0, .right, true),
            burin.data_grid.ColumnSpec.init("ALLOCS", 98.0, .right, false),
            burin.data_grid.ColumnSpec.init("STATUS", 92.0, .left, false),
        });

        var ri: usize = 0;
        while (ri < SERVICE_NAMES.len) : (ri += 1) {
            const wave = 1.0 + 0.14 * @sin(phase + @as(f64, @floatFromInt(ri)) * 0.7);
            const lat = BASE_LAT[ri] * wave;
            const qps = BASE_QPS[ri] * (2.0 - wave);

            var lat_buf: [24]u8 = undefined;
            const lat_whole: u32 = @intFromFloat(@floor(lat));
            const lat_frac: u32 = @intFromFloat(@floor((lat - @floor(lat)) * 10.0));
            const lat_str = std.fmt.bufPrint(&lat_buf, "{d}.{d} US", .{ lat_whole, lat_frac }) catch "0.0 US";

            var qps_buf: [24]u8 = undefined;
            const qps_int: u32 = @intFromFloat(@floor(qps));
            const qps_str = std.fmt.bufPrint(&qps_buf, "{d} K/S", .{qps_int}) catch "0 K/S";

            const is_fast = (lat < 15.0);
            const status_col = if (is_fast) col(52, 211, 153, 255) else col(56, 189, 248, 255);
            const lat_col = if (lat > 20.0) col(244, 114, 182, 255) else col(52, 211, 153, 255);

            try dg.addRow(
                @intCast(ri + 1),
                status_col,
                &.{
                    burin.data_grid.CellValue.fromText(SERVICE_NAMES[ri]),
                    burin.data_grid.CellValue.fromNumber(lat, lat_str, lat_col),
                    burin.data_grid.CellValue.fromNumber(qps, qps_str, col(125, 211, 252, 255)),
                    burin.data_grid.CellValue.fromText("0 B"),
                    burin.data_grid.CellValue.fromText(if (is_fast) "LOCKED" else "ACTIVE"),
                },
            );
        }

        // Cycle active sort column across the animation:
        // frames 0..44 -> sort by P99 LAT ascending; frames 45..89 -> sort by THROUGHPUT descending.
        if (frame < 45) {
            dg.sortByColumn(1, true);
        } else {
            dg.sortByColumn(2, false);
        }
        dg.selected_row_id = dg.sortedRow((frame / 10) % 6).id;

        var ui = burin.kit.DrawBuilder.init(curr_buf, dark, ga);

        // Ambient cyber-aurora background glows.
        try ui.push(.{
            .rect = .{ 250.0 + @sin(phase) * 70.0 - 270.0, 200.0 - 270.0, 540.0, 540.0 },
            .fill_rgba = col(56, 189, 248, 52),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ 740.0 - 260.0, 280.0 + @cos(phase) * 50.0 - 260.0, 520.0, 520.0 },
            .fill_rgba = col(192, 132, 252, 48),
            .kind = @backingInt(Kind.glow),
        });

        // Top Header Bar.
        try ui.card(18, 14, 924, 52, 14, true);
        try ga.emitText(curr_buf, &ui.len, "BURIN // SORTABLE DATAGRID + SPRING TOAST STUDIO", 36, 32, 15, col(241, 245, 249, 255), null);
        try ui.badge(555, 28, "O(N) TABLE SORT", col(56, 189, 248, 255));
        try ui.badge(702, 28, "SPRING TOASTS", col(192, 132, 252, 255));
        try ui.badge(838, 28, "0 ALLOCS", col(52, 211, 153, 255));

        // Left: Multi-Column Sortable DataGrid.
        try dg.emit(&ui, ga, 18.0, 80.0, 628.0, 442.0, 0, 10);

        // Right-Bottom Card: Subsystem Health Summary below the live ToastStack.
        try ui.card(660, 300, 282, 222, 16, true);
        try ga.emitText(curr_buf, &ui.len, "CLUSTER HEALTH SUMMARY", 678, 318, 12, col(148, 163, 184, 255), null);
        const ratios = [_]f32{
            0.94,
            0.82 + 0.08 * @sin(phase),
            0.68 + 0.10 * @cos(phase),
        };
        const rcols = [_]Color{
            col(52, 211, 153, 255),
            col(56, 189, 248, 255),
            col(192, 132, 252, 255),
        };
        try burin.chart.ChartPainter.concentricRings(&ui, 728, 396, 44, 6, &ratios, &rcols);
        try ga.emitText(curr_buf, &ui.len, "SLA   99.9%", 792, 366, 11, col(52, 211, 153, 255), null);
        try ga.emitText(curr_buf, &ui.len, "CACHE 91.4%", 792, 392, 11, col(56, 189, 248, 255), null);
        try ga.emitText(curr_buf, &ui.len, "LOAD  74.2%", 792, 418, 11, col(192, 132, 252, 255), null);
        try ui.progressBar(678, 466, 246, 10, 0.78 + 0.12 * @sin(phase), col(56, 189, 248, 255), col(52, 211, 153, 255));
        try ga.emitText(curr_buf, &ui.len, "SORTED ROWS: 10 / 256 CAPACITY", 678, 488, 10, col(148, 163, 184, 255), null);

        // Right-Top: Spring-Animated Notification ToastStack (3 stacked frosted-glass toasts).
        try toasts.emit(&ui, ga, 660.0, 80.0, 282.0);

        burin.cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), bg, ga, scratch);

        var path_buf: [96]u8 = undefined;
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_grid/frame_{d:0>3}.png", .{frame});
        const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);
        try cwd.writeFile(io, .{ .sub_path = frame_path, .data = png_bytes });

        if (frame == 38) {
            try cwd.writeFile(io, .{ .sub_path = "demo/datagrid_toast_studio.png", .data = png_bytes });
            const svg_buf = try gpa.alloc(u8, 262144);
            var sw = Io.Writer.fixed(svg_buf);
            try burin.svg_export.writeSvg(&sw, WIDTH, HEIGHT, bg, ui.slice());
            try cwd.writeFile(io, .{ .sub_path = "demo/datagrid_toast_studio.svg", .data = sw.buffered() });
        }
    }

    std.debug.print("DataGrid toast studio rendered: {d} frames ({d}x{d})\n", .{ FRAMES, WIDTH, HEIGHT });
}
