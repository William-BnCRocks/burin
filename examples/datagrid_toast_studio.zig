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
const MAX_INSTANCES: u32 = 3072;
const TOTAL_VIRTUAL_ROWS: u32 = 1024;

const SERVICE_NAMES = [_][]const u8{
    "WIRE-GATEWAY // ZERO-COPY RING",
    "SDF-COMPOSITOR // UBER-QUAD GPU",
    "GLYPH-SHELF-R8 // TTF BANDED",
    "SPRING-SOLVER // 120HZ TRACK",
    "FENWICK-65K // O(1) VIEWPORT",
    "DAMAGE-TRACKER // TILE COALESCE",
    "A11Y-SNAPSHOT // 128-ACTION PAGE",
    "WASM-BRIDGE // WEBGL2 ISLAND",
    "METAL-BACKEND // INSTANCED DRAW",
    "WGPU-PIPELINE // EFFECT IR",
};

const BASE_LAT = [_]f64{ 14.2, 22.8, 8.4, 0.9, 0.1, 4.7, 11.3, 18.6, 15.1, 19.4 };
const BASE_QPS = [_]f64{ 94.0, 120.0, 210.0, 480.0, 950.0, 310.0, 145.0, 88.0, 120.0, 120.0 };

const RowMetrics = struct {
    lat: f64,
    qps: f64,
};

fn computeRowMetrics(row_idx: u32, phase: f64) RowMetrics {
    const base_i = row_idx % SERVICE_NAMES.len;
    const shard = row_idx / SERVICE_NAMES.len;
    const wave = 1.0 + 0.14 * @sin(phase + @as(f64, @floatFromInt(row_idx % 32)) * 0.35);
    return .{
        .lat = (BASE_LAT[base_i] + @as(f64, @floatFromInt(shard)) * 0.05) * wave,
        .qps = BASE_QPS[base_i] * (2.0 - wave),
    };
}

const VirtualRowProvider = struct {
    order: []const u32,
    phase: f64,
    name_buf: [64]u8 = undefined,
    lat_buf: [24]u8 = undefined,
    qps_buf: [24]u8 = undefined,
    cells: [4]burin.data_grid.CellView = undefined,

    fn fetch(self: *@This(), visible_idx: u32) burin.data_grid.RowView {
        const row_idx = self.order[visible_idx];
        const base_i = row_idx % SERVICE_NAMES.len;
        const m = computeRowMetrics(row_idx, self.phase);
        const lat = m.lat;
        const qps = m.qps;

        const name_str = std.fmt.bufPrint(&self.name_buf, "#{d:0>4} {s}", .{ row_idx + 1, SERVICE_NAMES[base_i] }) catch SERVICE_NAMES[base_i];

        const lat_whole: u32 = @intFromFloat(@floor(lat));
        const lat_frac: u32 = @intFromFloat(@floor((lat - @floor(lat)) * 10.0));
        const lat_str = std.fmt.bufPrint(&self.lat_buf, "{d}.{d} US", .{ lat_whole, lat_frac }) catch "0.0 US";

        const qps_int: u32 = @intFromFloat(@floor(qps));
        const qps_str = std.fmt.bufPrint(&self.qps_buf, "{d} K/S", .{qps_int}) catch "0 K/S";

        const is_fast = (lat < 15.0);
        const status_col = if (is_fast) col(52, 211, 153, 255) else col(56, 189, 248, 255);
        const lat_col = if (lat > 20.0) col(244, 114, 182, 255) else col(52, 211, 153, 255);

        self.cells = .{
            .{ .text = name_str, .accent = null },
            .{ .text = lat_str, .accent = lat_col },
            .{ .text = qps_str, .accent = col(125, 211, 252, 255) },
            .{ .text = if (is_fast) "LOCKED" else "ACTIVE", .accent = status_col },
        };

        return .{
            .id = row_idx + 1,
            .status_color = status_col,
            .cells = &self.cells,
        };
    }
};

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
    ga.initInPlace();

    var vdg: burin.data_grid.VirtualDataGrid = .{};
    vdg.reset();
    try vdg.setColumns(&.{
        burin.data_grid.ColumnSpec.init("SUBSYSTEM SHARD (>24B)", 286.0, .left, false),
        burin.data_grid.ColumnSpec.init("P99 LAT", 96.0, .right, true),
        burin.data_grid.ColumnSpec.init("QPS", 96.0, .right, true),
        burin.data_grid.ColumnSpec.init("STATUS", 92.0, .left, false),
    });
    var grid_style: burin.data_grid.GridStyle = .{};
    grid_style.row_height = 30.0;
    grid_style.row_gap = 4.0;
    grid_style.cell_px = 11;
    grid_style.header_px = 11;
    grid_style.row_alt_fill = .{ 0.09, 0.13, 0.22, 0.68 };
    vdg.setStyle(grid_style);
    vdg.setTotalRows(TOTAL_VIRTUAL_ROWS);

    const order = try gpa.alloc(u32, TOTAL_VIRTUAL_ROWS);
    for (order, 0..) |*slot, i| slot.* = @intCast(i);

    var toasts: burin.toast.ToastStack = .{};
    toasts.reset();

    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    const bg = col(8, 12, 22, 255);
    const dark = burin.theme.resolve(true);

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES));
        const phase = t * std.math.pi * 2.0;

        if (frame == 0) {
            try toasts.push(1, .info, "VIRTUAL GRID: 1024 ROWS", "O(1) VIEWPORT + ZERO COPY CELLS", 3.5);
        } else if (frame == 12) {
            try toasts.push(2, .success, "PARITY VERIFIED", "CPU ORACLE VS WIRE: 0 PIXEL DIFF", 3.5);
        } else if (frame == 28) {
            try toasts.push(3, .alert, "DAMAGE BURST COALESCE", "16 DIRTY RECTS MERGED TO 2", 3.5);
        } else if (frame == 50) {
            try toasts.push(4, .info, "SORT MODE: THROUGHPUT", "O(N LOG N) HEAPSORT ON 1024 ROWS", 3.5);
        }
        toasts.step(1.0 / 30.0);

        const sort_by_qps = (frame >= 45);
        vdg.sort_col = if (sort_by_qps) 2 else 1;
        vdg.sort_asc = !sort_by_qps;

        const SortCtx = struct {
            phase: f64,
            by_qps: bool,

            fn score(self: @This(), row_idx: u32) f64 {
                const m = computeRowMetrics(row_idx, self.phase);
                return if (self.by_qps) m.qps else m.lat;
            }

            fn less(self: @This(), a: u32, b: u32) bool {
                const sa = self.score(a);
                const sb = self.score(b);
                if (sa != sb) return if (self.by_qps) (sa > sb) else (sa < sb);
                return a < b;
            }
        };
        burin.data_grid.sortOrderIndices(order, SortCtx{ .phase = phase, .by_qps = sort_by_qps }, SortCtx.less);

        // Smoothly scroll across the 1,024-row virtualized grid.
        const max_scroll = vdg.maxScrollY(442.0);
        vdg.scrollTo(max_scroll * (0.5 - 0.5 * @cos(phase)) * 0.18, 442.0);
        const vis = vdg.visibleRange(442.0);
        const sel_vis = vis.first_index + @min(2, vis.last_index -| vis.first_index -| 1);
        vdg.selected_row_id = order[sel_vis] + 1;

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
        try ui.emitText("BURIN // VIRTUALIZED DATAGRID + SPRING TOAST STUDIO", 36, 32, 15, col(241, 245, 249, 255), null);
        try ui.badge(555, 28, "1024 VIRTUAL ROWS", col(56, 189, 248, 255));
        try ui.badge(702, 28, "SPRING TOASTS", col(192, 132, 252, 255));
        try ui.badge(838, 28, "0 ALLOCS", col(52, 211, 153, 255));

        // Left: Unified Virtualized Multi-Column DataGrid.
        var provider: VirtualRowProvider = .{ .order = order, .phase = phase };
        const rendered = try vdg.emit(&ui, 18.0, 80.0, 628.0, 442.0, &provider, VirtualRowProvider.fetch);

        // Right-Bottom Card: Subsystem Health Summary below the live ToastStack.
        try ui.card(660, 300, 282, 222, 16, true);
        try ui.emitText("CLUSTER HEALTH SUMMARY", 678, 318, 12, col(148, 163, 184, 255), null);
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
        try ui.emitText("SLA   99.9%", 792, 366, 11, col(52, 211, 153, 255), null);
        try ui.emitText("CACHE 91.4%", 792, 392, 11, col(56, 189, 248, 255), null);
        try ui.emitText("LOAD  74.2%", 792, 418, 11, col(192, 132, 252, 255), null);
        try ui.progressBar(678, 466, 246, 10, 0.78 + 0.12 * @sin(phase), col(56, 189, 248, 255), col(52, 211, 153, 255));

        var status_buf: [64]u8 = undefined;
        const status_txt = std.fmt.bufPrint(&status_buf, "WINDOW {d}..{d} / {d} ROWS", .{
            rendered.first_index,
            rendered.last_index,
            TOTAL_VIRTUAL_ROWS,
        }) catch "WINDOW ACTIVE";
        try ui.emitText(status_txt, 678, 488, 10, col(148, 163, 184, 255), null);

        // Right-Top: Spring-Animated Notification ToastStack.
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
