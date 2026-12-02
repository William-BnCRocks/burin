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
    try cwd.createDirPath(io, "demo/frames_type");

    const pixels = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try gpa.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));
    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    ga.* = .{};
    ga.reset();

    const c_sky = col(56, 189, 248, 255);
    const c_mint = col(52, 211, 153, 255);
    const c_violet = col(192, 132, 252, 255);
    const c_pink = col(244, 114, 182, 255);

    var vf: burin.vector_font.VectorFont = .{};
    vf.reset();

    // Glyph 1: U+03BB (Greek Small Letter Lambda) with quadratic Bezier curves.
    const g_lambda = try vf.registerGlyph(0x03BB, 0.78);
    try g_lambda.addSegment(burin.vector_font.OutlineSegment.quad(0.18, 0.22, 0.34, 0.10, 0.44, 0.34));
    try g_lambda.addSegment(burin.vector_font.OutlineSegment.quad(0.44, 0.34, 0.62, 0.76, 0.82, 0.84));
    try g_lambda.addSegment(burin.vector_font.OutlineSegment.quad(0.48, 0.44, 0.34, 0.66, 0.18, 0.84));

    // Glyph 2: U+03A9 (Greek Capital Letter Omega) with quadratic Bezier arch + feet.
    const g_omega = try vf.registerGlyph(0x03A9, 0.86);
    try g_omega.addSegment(burin.vector_font.OutlineSegment.line(0.14, 0.82, 0.36, 0.82));
    try g_omega.addSegment(burin.vector_font.OutlineSegment.quad(0.36, 0.82, 0.12, 0.56, 0.26, 0.26));
    try g_omega.addSegment(burin.vector_font.OutlineSegment.quad(0.26, 0.26, 0.50, 0.08, 0.74, 0.26));
    try g_omega.addSegment(burin.vector_font.OutlineSegment.quad(0.74, 0.26, 0.88, 0.56, 0.64, 0.82));
    try g_omega.addSegment(burin.vector_font.OutlineSegment.line(0.64, 0.82, 0.86, 0.82));

    // Configure DragDropSystem with 3 target drop zones on the right panel.
    var dnd: burin.drag_drop.DragDropSystem = .{};
    dnd.reset();
    try dnd.registerZone(1, 1, .{ 556, 128, 368, 94 }, "ZONE 01 // R8 GLYPH ATLAS", c_sky);
    try dnd.registerZone(2, 1, .{ 556, 236, 368, 94 }, "ZONE 02 // UTF-8 SHAPER", c_mint);
    try dnd.registerZone(3, 1, .{ 556, 344, 368, 94 }, "ZONE 03 // GPU UBER-QUAD", c_violet);
    dnd.clipboard.set("application/x-burin-glyph", "U+03BB + U+03A9 QUADRATIC CONTOURS (8 SEGS)");
    dnd.beginDrag(101, 1, "DRAG: U+03A9 OMEGA SDF", 420.0, 220.0);

    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    const bg = col(8, 12, 22, 255);
    const dark = burin.theme.resolve(true);

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES));
        const phase = t * std.math.pi * 2.0;

        // Animate pointer dragging the glyph payload across the 3 drop zones.
        const drag_x = 640.0 + 95.0 * @cos(phase);
        const drag_y = 265.0 + 115.0 * @sin(phase);
        dnd.updatePointer(drag_x, drag_y);
        dnd.step(1.0 / 30.0);

        var ui = burin.kit.DrawBuilder.init(curr_buf, dark, ga);

        // Ambient cyber-aurora background glows.
        try ui.push(.{
            .rect = .{ 250.0 + @sin(phase) * 60.0 - 270.0, 230.0 - 270.0, 540.0, 540.0 },
            .fill_rgba = col(56, 189, 248, 50),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ 720.0 - 260.0, 270.0 + @cos(phase) * 50.0 - 260.0, 520.0, 520.0 },
            .fill_rgba = col(192, 132, 252, 48),
            .kind = @backingInt(Kind.glow),
        });

        // Top Header Bar.
        try ui.card(18, 14, 924, 52, 14, true);
        try ga.emitText(curr_buf, &ui.len, "BURIN // TRUETYPE BEZIER FONT + DRAG & DROP STUDIO", 36, 32, 15, col(241, 245, 249, 255), null);
        try ui.badge(565, 28, "UTF-8 + BEZIER", c_sky);
        try ui.badge(705, 28, "MAGNETIC DROP", c_mint);
        try ui.badge(838, 28, "0 ALLOCS", c_violet);

        // Left Card: Quadratic-Bezier Glyph Contour Inspectors (Lambda & Omega).
        try ui.card(18, 78, 506, 444, 16, true);
        try ga.emitText(curr_buf, &ui.len, "QUADRATIC BEZIER GLYPH CONTOURS (EM-BOX SDF INSPECTOR)", 36, 96, 11, col(148, 163, 184, 255), null);

        const eval_u = 0.5 + 0.45 * @sin(phase * 2.0);
        try burin.vector_font.VectorFont.emitInspectorPreview(
            g_lambda,
            &ui,
            ga,
            .{ 36.0, 126.0, 224.0, 244.0 },
            c_sky,
            c_pink,
            eval_u,
        );
        try burin.vector_font.VectorFont.emitInspectorPreview(
            g_omega,
            &ui,
            ga,
            .{ 280.0, 126.0, 224.0, 244.0 },
            c_mint,
            c_violet,
            1.0 - eval_u,
        );

        // Bottom strip inside Left Card: Full 95-char printable ASCII & UTF-8 decoder readout.
        try ui.push(.{
            .rect = .{ 36.0, 386.0, 468.0, 118.0 },
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = col(9, 14, 26, 215),
            .border_rgba = col(56, 189, 248, 55),
            .border_width = 1.0,
        });
        try ga.emitText(curr_buf, &ui.len, "95-CHAR PRINTABLE ASCII + UTF-8 CODEPOINT STREAM:", 50.0, 402.0, 11, c_sky, null);
        try ga.emitText(curr_buf, &ui.len, "SYMBOLS: ! @ # $ % ^ & * ( ) [ ] { } < > / \\ | ~ ` ' \" ?", 50.0, 428.0, 11, col(226, 232, 240, 255), null);
        try ga.emitText(curr_buf, &ui.len, "UTF-8 DECODED: [U+0041, U+03BB, U+03A9, U+26A1] -> R8 SDF", 50.0, 452.0, 11, c_mint, null);
        try ui.progressBar(50.0, 480.0, 440.0, 10.0, 0.82 + 0.12 * @sin(phase), c_sky, c_mint);

        // Right Card: Magnetic Drag-and-Drop Zones + Typed Clipboard Ring.
        try ui.card(538, 78, 404, 444, 16, true);
        try ga.emitText(curr_buf, &ui.len, "MAGNETIC DROP ZONES + TYPED CLIPBOARD", 556, 96, 11, col(148, 163, 184, 255), null);

        // Emit DropZones first, then zone descriptions, then floating drag ghost.
        try ga.emitText(curr_buf, &ui.len, "ACCEPTS: KIND=1 (R8 SHELF PACKER)", 570, 162, 10, col(148, 163, 184, 255), null);
        try ga.emitText(curr_buf, &ui.len, "ACCEPTS: KIND=1 (SHAPED RUN BUFFER)", 570, 270, 10, col(148, 163, 184, 255), null);
        try ga.emitText(curr_buf, &ui.len, "ACCEPTS: KIND=1 (128B UBER-QUAD STREAM)", 570, 378, 10, col(148, 163, 184, 255), null);

        // Clipboard status footer card on right panel.
        try ui.push(.{
            .rect = .{ 556.0, 450.0, 368.0, 56.0 },
            .radii = .{ 10, 10, 10, 10 },
            .fill_rgba = col(9, 14, 26, 215),
            .border_rgba = col(192, 132, 252, 75),
            .border_width = 1.0,
        });
        try ga.emitText(curr_buf, &ui.len, "CLIPBOARD MIME: APPLICATION/X-BURIN-GLYPH", 570.0, 462.0, 10, c_violet, null);
        try ga.emitText(curr_buf, &ui.len, dnd.clipboard.dataSlice(), 570.0, 482.0, 10, col(226, 232, 240, 255), null);

        // Emit DropZones and floating spring-smoothed drag ghost card on top.
        try dnd.emit(&ui, ga);

        burin.cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), bg, ga, scratch);

        var path_buf: [96]u8 = undefined;
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_type/frame_{d:0>3}.png", .{frame});
        const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);
        try cwd.writeFile(io, .{ .sub_path = frame_path, .data = png_bytes });

        if (frame == 24) {
            try cwd.writeFile(io, .{ .sub_path = "demo/vector_font_drag_studio.png", .data = png_bytes });
            const svg_buf = try gpa.alloc(u8, 262144);
            var sw = Io.Writer.fixed(svg_buf);
            try burin.svg_export.writeSvg(&sw, WIDTH, HEIGHT, bg, ui.slice());
            try cwd.writeFile(io, .{ .sub_path = "demo/vector_font_drag_studio.svg", .data = sw.buffered() });
        }
    }

    std.debug.print("Vector font drag studio rendered: {d} frames ({d}x{d})\n", .{ FRAMES, WIDTH, HEIGHT });
}
