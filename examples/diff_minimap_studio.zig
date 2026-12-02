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

const OLD_CODE = [_][]const u8{
    "// SRC/DAMAGE.ZIG // PARTIAL PRESENT",
    "pub fn diffInstances(",
    "    self: *DamageTracker,",
    "    prev: []const Instance,",
    "    curr: []const Instance,",
    ") void {",
    "    self.reset();",
    "    const n = @min(prev.len, curr.len);",
    "    var i: usize = 0;",
    "    while (i < n) : (i += 1) {",
    "        self.markFull(960.0, 540.0);",
    "    }",
    "}",
};

const NEW_CODE = [_][]const u8{
    "// SRC/DAMAGE.ZIG // PARTIAL PRESENT",
    "pub fn diffInstances(",
    "    self: *DamageTracker,",
    "    prev: []const Instance,",
    "    curr: []const Instance,",
    ") void {",
    "    self.reset();",
    "    const n = @min(prev.len, curr.len);",
    "    var i: usize = 0;",
    "    while (i < n) : (i += 1) {",
    "        if (!eqlBytes(prev[i], curr[i])) {",
    "            self.addRect(bounds(curr[i]));",
    "        }",
    "    }",
    "}",
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/frames_diff");

    const pixels = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try gpa.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));
    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    ga.* = .{};
    ga.reset();

    var diff_buf: burin.diff_view.DiffBuffer = .{};
    diff_buf.computeDiff(&OLD_CODE, &NEW_CODE);

    const c_sky = col(56, 189, 248, 255);
    const c_mint = col(52, 211, 153, 255);
    const c_violet = col(192, 132, 252, 255);
    const c_pink = col(244, 114, 182, 255);

    var minimap: burin.minimap.SpatialMinimap = .{};
    minimap.reset(2400.0, 1600.0);
    try minimap.addItem(1, .{ 220, 200, 420, 260 }, "WIRE GATEWAY", "128B COMMAND RING", c_sky);
    try minimap.addItem(2, .{ 920, 260, 460, 280 }, "UI KERNEL ARENA", "1024 NODES / 0 ALLOC", c_mint);
    try minimap.addItem(3, .{ 1620, 320, 480, 290 }, "SDF UBER SHADER", "WGSL + METAL PARITY", c_violet);
    try minimap.addItem(4, .{ 420, 880, 460, 280 }, "FENWICK 65K LIST", "105 NS PREFIX SUM", c_pink);
    try minimap.addItem(5, .{ 1180, 940, 500, 300 }, "DAMAGE TRACKER", "PARTIAL PRESENT", c_mint);
    try minimap.addItem(6, .{ 1780, 980, 440, 260 }, "A11Y DIFF ENGINE", "INCREMENTAL TREE", c_sky);

    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    const bg = col(8, 12, 22, 255);
    const dark = burin.theme.resolve(true);

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES));
        const phase = t * std.math.pi * 2.0;

        // Smoothly pan the spatial camera across the 2400x1600 world.
        const target_wx = 1200.0 + 560.0 * @cos(phase);
        const target_wy = 800.0 + 340.0 * @sin(phase);
        const target_zoom = 1.15 + 0.25 * @sin(phase * 2.0);
        minimap.focusWorldPoint(target_wx, target_wy, target_zoom);
        minimap.step(1.0 / 30.0);
        minimap.active_item_id = @intCast(((frame / 15) % 6) + 1);

        var ui = burin.kit.DrawBuilder.init(curr_buf, dark, ga);

        // Ambient cyber-aurora background glows.
        try ui.push(.{
            .rect = .{ 260.0 + @sin(phase) * 60.0 - 270.0, 220.0 - 270.0, 540.0, 540.0 },
            .fill_rgba = col(52, 211, 153, 48),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ 740.0 - 260.0, 260.0 + @cos(phase) * 50.0 - 260.0, 520.0, 520.0 },
            .fill_rgba = col(56, 189, 248, 50),
            .kind = @backingInt(Kind.glow),
        });

        // Top Header Bar.
        try ui.card(18, 14, 924, 52, 14, true);
        try ga.emitText(curr_buf, &ui.len, "BURIN // CODE DIFF LCS + SPATIAL MINIMAP STUDIO", 36, 32, 15, col(241, 245, 249, 255), null);
        try ui.badge(550, 28, "ITERATIVE LCS", c_mint);
        try ui.badge(690, 28, "2D RADAR CAM", c_sky);
        try ui.badge(826, 28, "0 ALLOCS", c_violet);

        // Left Panel: Syntax-Highlighted LCS Code Diff Inspector.
        const active_row: u32 = (frame / 6) % diff_buf.line_count;
        try diff_buf.emit(
            &ui,
            ga,
            18.0,
            78.0,
            564.0,
            444.0,
            "ITERATIVE LCS CODE DIFF (SRC/DAMAGE.ZIG)",
            active_row,
        );

        // Right-Top Panel: Spatial Radar Minimap showing all 6 world nodes + live camera frustum.
        try minimap.emitMinimap(&ui, ga, .{ 596.0, 78.0, 346.0, 214.0 }, 920.0, 620.0);

        // Right-Bottom Panel: Live Spatial Camera Telemetry & Patch Coverage.
        try ui.card(596.0, 304.0, 346.0, 218.0, 16.0, true);
        try ga.emitText(curr_buf, &ui.len, "CAMERA FRUSTUM + PATCH METRICS", 614.0, 322.0, 11, col(148, 163, 184, 255), null);

        var cam_buf: [64]u8 = undefined;
        const cx_i: i32 = @intFromFloat(@round(minimap.cam_x.value));
        const cy_i: i32 = @intFromFloat(@round(minimap.cam_y.value));
        const cz_i: u32 = @intFromFloat(@round(minimap.cam_zoom.value * 100.0));
        const cam_str = std.fmt.bufPrint(&cam_buf, "CAM X:{d}  Y:{d}  ZOOM:{d}%", .{ cx_i, cy_i, cz_i }) catch "CAM";
        try ga.emitText(curr_buf, &ui.len, cam_str, 614.0, 348.0, 11, c_sky, null);

        const ring_ratios = [_]f32{
            0.96,
            0.84 + 0.08 * @sin(phase),
            0.72 + 0.10 * @cos(phase),
        };
        const ring_cols = [_]Color{ c_mint, c_sky, c_violet };
        try burin.chart.ChartPainter.concentricRings(&ui, 668.0, 424.0, 42.0, 6.0, &ring_ratios, &ring_cols);
        try ga.emitText(curr_buf, &ui.len, "DIFF   100%", 730.0, 394.0, 11, c_mint, null);
        try ga.emitText(curr_buf, &ui.len, "CULL   88%", 730.0, 420.0, 11, c_sky, null);
        try ga.emitText(curr_buf, &ui.len, "PARITY 0 PX", 730.0, 446.0, 11, c_violet, null);

        try ui.progressBar(614.0, 488.0, 310.0, 10.0, 0.74 + 0.16 * @sin(phase), c_mint, c_sky);

        burin.cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), bg, ga, scratch);

        var path_buf: [96]u8 = undefined;
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_diff/frame_{d:0>3}.png", .{frame});
        const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);
        try cwd.writeFile(io, .{ .sub_path = frame_path, .data = png_bytes });

        if (frame == 60) {
            try cwd.writeFile(io, .{ .sub_path = "demo/diff_minimap_studio.png", .data = png_bytes });
            const svg_buf = try gpa.alloc(u8, 262144);
            var sw = Io.Writer.fixed(svg_buf);
            try burin.svg_export.writeSvg(&sw, WIDTH, HEIGHT, bg, ui.slice());
            try cwd.writeFile(io, .{ .sub_path = "demo/diff_minimap_studio.svg", .data = sw.buffered() });
        }
    }

    std.debug.print("Diff minimap studio rendered: {d} frames ({d}x{d})\n", .{ FRAMES, WIDTH, HEIGHT });
}
