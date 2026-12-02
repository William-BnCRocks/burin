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

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/frames_flame");

    const pixels = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try gpa.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));
    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    ga.* = .{};
    ga.reset();

    var fg: burin.flamegraph.Flamegraph = .{};
    var menu: burin.popover.PopoverMenu = .{};
    menu.reset();
    try menu.addItem(burin.popover.MenuItem.init(1, "ZOOM TO SPAN", "CTRL+Z", false, false));
    try menu.addItem(burin.popover.MenuItem.init(2, "EXPORT 128B WIRE TRACE", "CTRL+E", false, false));
    try menu.addItem(burin.popover.MenuItem.init(3, "PIN TO PERFRING-128", "CTRL+P", false, true));
    try menu.addItem(burin.popover.MenuItem.init(4, "ASSERT 0 PIXEL DIFF", "CTRL+A", false, true));
    try menu.addItem(burin.popover.MenuItem.init(5, "CLEAR TRACE BUFFER", "DEL", true, false));
    menu.open();

    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    const bg = col(8, 12, 22, 255);
    const dark = burin.theme.resolve(true);

    const c_sky = col(56, 189, 248, 255);
    const c_mint = col(52, 211, 153, 255);
    const c_violet = col(192, 132, 252, 255);
    const c_pink = col(244, 114, 182, 255);

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES));
        const phase = t * std.math.pi * 2.0;

        // Smoothly pan/zoom the horizontal microsecond window across 0..240 us.
        const win_start = 10.0 + 10.0 * @sin(phase);
        const win_dur = 200.0 - 25.0 * @cos(phase);
        fg.reset(win_start, win_dur);

        const l_wire = try fg.addLane(1, "WIRE INGEST", c_sky);
        const l_kern = try fg.addLane(2, "UI KERNEL", c_mint);
        const l_rast = try fg.addLane(3, "SDF RASTER", c_violet);
        const l_pres = try fg.addLane(4, "SWAP PRESENT", c_pink);

        // Lane 0: Wire Ingest spans.
        try fg.addSpan(101, l_wire, 0, 12.0, 44.0, "RING DECODE", c_sky);
        try fg.addSpan(102, l_wire, 1, 16.0, 26.0, "CRC VERIFY", c_mint);
        try fg.addSpan(103, l_wire, 0, 66.0, 52.0, "BATCH APPLY", c_sky);
        try fg.addSpan(104, l_wire, 1, 72.0, 34.0, "UPSERT 512", c_violet);
        try fg.addSpan(105, l_wire, 0, 132.0, 60.0, "REPLAY LOG", c_sky);

        // Lane 1: UI Kernel spans.
        try fg.addSpan(201, l_kern, 0, 18.0, 82.0, "LAYOUT 2-PASS", c_mint);
        try fg.addSpan(202, l_kern, 1, 22.0, 34.0, "MEASURE", c_sky);
        try fg.addSpan(203, l_kern, 1, 60.0, 36.0, "ARRANGE", c_sky);
        try fg.addSpan(204, l_kern, 2, 64.0, 24.0, "FENWICK 65K", c_violet);
        try fg.addSpan(205, l_kern, 0, 108.0, 74.0, "SPRING 120HZ", c_mint);
        try fg.addSpan(206, l_kern, 1, 116.0, 48.0, "ANALYTIC STEP", c_pink);

        // Lane 2: SDF Raster spans.
        try fg.addSpan(301, l_rast, 0, 26.0, 110.0, "UBER-QUAD PASS", c_violet);
        try fg.addSpan(302, l_rast, 1, 32.0, 46.0, "FROSTED BLUR", c_sky);
        try fg.addSpan(303, l_rast, 1, 84.0, 46.0, "R8 GLYPH SDF", c_mint);
        try fg.addSpan(304, l_rast, 2, 92.0, 30.0, "SHELF LOOKUP", c_pink);
        try fg.addSpan(305, l_rast, 0, 144.0, 54.0, "DAMAGE DIFF", c_violet);

        // Lane 3: Swapchain Present spans.
        try fg.addSpan(401, l_pres, 0, 40.0, 68.0, "A11Y SNAPSHOT", c_pink);
        try fg.addSpan(402, l_pres, 1, 48.0, 44.0, "TREE DIFF", c_mint);
        try fg.addSpan(403, l_pres, 0, 118.0, 76.0, "PARTIAL PRESENT", c_pink);
        try fg.addSpan(404, l_pres, 1, 126.0, 52.0, "DIRTY RECTS", c_sky);

        // Highlight span 302 (FROSTED BLUR) or 204 (FENWICK 65K) and anchor the context menu to it.
        const target_span_id: u32 = if (frame < 55) 302 else 206;
        fg.selected_span_id = target_span_id;
        menu.hovered_index = (frame / 15) % menu.item_count;
        menu.step(1.0 / 30.0);

        var ui = burin.kit.DrawBuilder.init(curr_buf, dark, ga);

        // Ambient cyber-aurora background glows.
        try ui.push(.{
            .rect = .{ 260.0 + @sin(phase) * 70.0 - 280.0, 220.0 - 280.0, 560.0, 560.0 },
            .fill_rgba = col(56, 189, 248, 50),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ 700.0 - 260.0, 310.0 + @cos(phase) * 50.0 - 260.0, 520.0, 520.0 },
            .fill_rgba = col(192, 132, 252, 48),
            .kind = @backingInt(Kind.glow),
        });

        // Top Header Bar.
        try ui.card(18, 14, 924, 52, 14, true);
        try ga.emitText(curr_buf, &ui.len, "BURIN // FLAMEGRAPH WATERFALL + ANCHOR POPOVER STUDIO", 36, 32, 15, col(241, 245, 249, 255), null);
        try ui.badge(580, 28, "4 TRACE LANES", c_sky);
        try ui.badge(712, 28, "ANCHOR FLIP", c_violet);
        try ui.badge(834, 28, "0 ALLOCS", c_mint);

        // Main Flamegraph Waterfall Card.
        const fg_x: f32 = 18.0;
        const fg_y: f32 = 78.0;
        const fg_w: f32 = 924.0;
        const fg_h: f32 = 444.0;
        const lane_stride: f32 = 96.0;
        try fg.emit(&ui, ga, fg_x, fg_y, fg_w, fg_h, lane_stride);

        // Resolve the screen rectangle of the selected span to anchor the PopoverMenu.
        var anchor_rect: [4]f32 = .{ 420.0, 260.0, 140.0, 20.0 };
        var si: u32 = 0;
        while (si < fg.span_count) : (si += 1) {
            if (fg.spans[si].id == target_span_id) {
                if (fg.spanRect(&fg.spans[si], fg_x + 132.0, fg_y + 44.0, fg_w - 148.0, lane_stride)) |sr| {
                    anchor_rect = sr;
                }
                break;
            }
        }

        const msize = menu.intrinsicSize(244.0);
        const solved_pop = burin.popover.PopoverMenu.solveAnchor(
            anchor_rect,
            msize[0],
            msize[1],
            @floatFromInt(WIDTH),
            @floatFromInt(HEIGHT),
            .right_start,
            10.0,
        );
        try menu.emit(&ui, ga, solved_pop);

        burin.cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), bg, ga, scratch);

        var path_buf: [96]u8 = undefined;
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_flame/frame_{d:0>3}.png", .{frame});
        const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);
        try cwd.writeFile(io, .{ .sub_path = frame_path, .data = png_bytes });

        if (frame == 32) {
            try cwd.writeFile(io, .{ .sub_path = "demo/flamegraph_popover_studio.png", .data = png_bytes });
            const svg_buf = try gpa.alloc(u8, 262144);
            var sw = Io.Writer.fixed(svg_buf);
            try burin.svg_export.writeSvg(&sw, WIDTH, HEIGHT, bg, ui.slice());
            try cwd.writeFile(io, .{ .sub_path = "demo/flamegraph_popover_studio.svg", .data = sw.buffered() });
        }
    }

    std.debug.print("Flamegraph popover studio rendered: {d} frames ({d}x{d})\n", .{ FRAMES, WIDTH, HEIGHT });
}
