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

const SHADER_CODE = [_][]const u8{
    "// INSTANCED 128-BYTE UBER-QUAD SDF SHADER",
    "pub const Instance = extern struct {",
    "    rect: [4]f32,     // x, y, w, h",
    "    radii: [4]f32,    // corner radii",
    "    fill_rgba: [4]f32,",
    "    border_rgba: [4]f32,",
    "    kind: u8 = 0,     // 0=RECT 2=GLASS",
    "};",
    "pub fn evalSdf(p: f32, r: f32) f32 {",
    "    const d = @max(p - r, 0.0);",
    "    return d; // zero heap allocs",
    "}",
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/frames_graph");

    const pixels = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try gpa.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));
    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    ga.* = .{};
    ga.reset();

    var ng: burin.node_graph.NodeGraph = .{};
    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    const bg = col(8, 11, 20, 255);
    const dark = burin.theme.resolve(true);

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES));
        const phase = t * std.math.pi * 2.0;
        const bob_a = @sin(phase) * 14.0;
        const bob_b = @cos(phase) * 16.0;

        ng.reset();
        // 4 pipeline nodes across the left canvas area [20..595].
        try ng.addNode(1, 34, 102 + bob_a, 162, 118, "WIRE COMMAND RING", col(56, 189, 248, 255));
        try ng.addNode(2, 34, 286 - bob_a, 162, 118, "120 HZ SPRING STEP", col(192, 132, 252, 255));
        try ng.addNode(3, 232, 184 + bob_b, 166, 142, "SDF UBER COMPOSITOR", col(52, 211, 153, 255));
        try ng.addNode(4, 434, 204 - bob_b * 0.5, 154, 118, "FRAMEBUFFER OUT", col(244, 114, 182, 255));

        // Ports.
        try ng.addPort(101, 1, .output_right, 0, "CMD 128B", col(56, 189, 248, 255));
        try ng.addPort(102, 1, .output_right, 1, "LAYOUT", col(56, 189, 248, 255));

        try ng.addPort(201, 2, .output_right, 0, "POS/VEL", col(192, 132, 252, 255));
        try ng.addPort(202, 2, .output_right, 1, "DAMAGE", col(192, 132, 252, 255));

        try ng.addPort(301, 3, .input_left, 0, "QUADS", col(56, 189, 248, 255));
        try ng.addPort(302, 3, .input_left, 1, "GLYPHS", col(52, 211, 153, 255));
        try ng.addPort(303, 3, .input_left, 2, "SPRINGS", col(192, 132, 252, 255));
        try ng.addPort(304, 3, .output_right, 1, "RGBA8", col(52, 211, 153, 255));

        try ng.addPort(401, 4, .input_left, 0, "PIXELS", col(52, 211, 153, 255));
        try ng.addPort(402, 4, .input_left, 1, "DIRTY", col(244, 114, 182, 255));

        // Animated signal pulses flowing along cubic-Bezier cables.
        const p1 = @mod(t * 2.0, 1.0);
        const p2 = @mod(t * 2.0 + 0.33, 1.0);
        const p3 = @mod(t * 2.0 + 0.66, 1.0);
        try ng.connect(101, 301, col(56, 189, 248, 235), p1);
        try ng.connect(102, 302, col(52, 211, 153, 235), p2);
        try ng.connect(201, 303, col(192, 132, 252, 235), p3);
        try ng.connect(304, 401, col(52, 211, 153, 245), p1);
        try ng.connect(202, 402, col(244, 114, 182, 225), p2);

        var ui = burin.kit.DrawBuilder.init(curr_buf, dark, ga);

        // Ambient cyber-grid glow orbs.
        try ui.push(.{
            .rect = .{ 220.0 + @sin(phase) * 60.0 - 280.0, 210.0 - 280.0, 560.0, 560.0 },
            .fill_rgba = col(56, 189, 248, 52),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ 460.0 - 250.0, 320.0 + @cos(phase) * 40.0 - 250.0, 500.0, 500.0 },
            .fill_rgba = col(192, 132, 252, 48),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ 760.0 - 260.0, 240.0 - 260.0, 520.0, 520.0 },
            .fill_rgba = col(52, 211, 153, 44),
            .kind = @backingInt(Kind.glow),
        });

        // Top Header Card.
        try ui.card(18, 16, 924, 52, 14, true);
        try ga.emitText(curr_buf, &ui.len, "BURIN // NODE GRAPH + SYNTAX STUDIO", 36, 34, 15, col(241, 245, 249, 255), null);
        try ui.badge(510, 30, "CUBIC BEZIER", col(56, 189, 248, 255));
        try ui.badge(645, 30, "ZERO-ALLOC LEXER", col(192, 132, 252, 255));
        try ui.badge(810, 30, "0 PIXEL DIFF", col(52, 211, 153, 255));

        // Left Canvas Backdrop Card.
        try ui.card(18, 82, 584, 440, 16, true);
        try ga.emitText(curr_buf, &ui.len, "RENDER PIPELINE NODE GRAPH (14-SEG BEZIER + SIGNAL PULSES)", 34, 98, 11, col(148, 163, 184, 255), null);

        // Emit the NodeGraph (cables, signal packets, frosted node cards, port sockets).
        try ng.emit(&ui, ga);

        // Bottom status strip inside graph canvas.
        try ui.push(.{
            .rect = .{ 34, 466, 552, 40 },
            .radii = .{ 10, 10, 10, 10 },
            .fill_rgba = col(12, 18, 34, 195),
            .border_rgba = col(255, 255, 255, 26),
            .border_width = 1.0,
        });
        try ga.emitText(curr_buf, &ui.len, "ACTIVE NODES: 4   PORTS: 10   CABLES: 5   PACKET RATE: 120 HZ", 48, 481, 11, col(125, 211, 252, 255), null);

        // Right Panel: Live Syntax-Highlighted Code Inspector.
        try ui.card(616, 82, 326, 440, 16, true);
        try ga.emitText(curr_buf, &ui.len, "LIVE SYNTAX TOKENIZER (SRC/SYNTAX.ZIG)", 634, 98, 11, col(148, 163, 184, 255), null);

        try ui.push(.{
            .rect = .{ 630, 122, 298, 312 },
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = col(9, 14, 26, 215),
            .border_rgba = col(56, 189, 248, 60),
            .border_width = 1.0,
        });

        const active_line: usize = (frame / 8) % SHADER_CODE.len;
        var li: usize = 0;
        while (li < SHADER_CODE.len) : (li += 1) {
            const ly = 136.0 + @as(f32, @floatFromInt(li)) * 24.0;
            if (li == active_line) {
                try ui.push(.{
                    .rect = .{ 634, ly - 4.0, 290, 20.0 },
                    .radii = .{ 5, 5, 5, 5 },
                    .fill_rgba = col(30, 64, 135, 130),
                });
            }

            const line_str = SHADER_CODE[li];
            var spans: [burin.syntax.MAX_TOKENS_PER_LINE]burin.syntax.TokenSpan = undefined;
            const toks = burin.syntax.tokenizeLine(line_str, &spans);
            const char_adv: f32 = 10.0 * 0.62;

            for (toks) |tok| {
                const sub = line_str[tok.start..tok.end];
                const tx = 642.0 + @as(f32, @floatFromInt(tok.start)) * char_adv;
                const tcol = burin.syntax.colorForKind(tok.kind);
                try ga.emitText(curr_buf, &ui.len, sub, tx, ly, 10, tcol, null);
            }
        }

        // Bottom-right token legend & live progress meter.
        try ui.badge(632, 448, "KW", burin.syntax.colorForKind(.keyword));
        try ui.badge(684, 448, "@BUILTIN", burin.syntax.colorForKind(.builtin));
        try ui.badge(784, 448, "LIT", burin.syntax.colorForKind(.number_lit));
        try ui.badge(842, 448, "STR", burin.syntax.colorForKind(.string_lit));
        try ui.progressBar(632, 488, 294, 10, 0.65 + 0.25 * @sin(phase), col(192, 132, 252, 255), col(56, 189, 248, 255));

        burin.cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), bg, ga, scratch);

        var path_buf: [96]u8 = undefined;
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_graph/frame_{d:0>3}.png", .{frame});
        const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);
        try cwd.writeFile(io, .{ .sub_path = frame_path, .data = png_bytes });

        if (frame == 36) {
            try cwd.writeFile(io, .{ .sub_path = "demo/node_graph_studio.png", .data = png_bytes });
            const svg_buf = try gpa.alloc(u8, 262144);
            var sw = Io.Writer.fixed(svg_buf);
            try burin.svg_export.writeSvg(&sw, WIDTH, HEIGHT, bg, ui.slice());
            try cwd.writeFile(io, .{ .sub_path = "demo/node_graph_studio.svg", .data = sw.buffered() });
        }
    }

    std.debug.print("Node graph studio rendered: {d} frames ({d}x{d})\n", .{ FRAMES, WIDTH, HEIGHT });
}
