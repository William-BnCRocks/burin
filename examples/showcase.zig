const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const burin = @import("burin");

const Inst = burin.instance.Instance;
const Kind = burin.instance.Kind;
const Color = burin.theme.Color;
const rgba8 = burin.theme.rgba8;

const WIDTH: u32 = 960;
const HEIGHT: u32 = 540;
const MAX_SCENE_INSTANCES: u32 = 2048;
const FRAMES_PER_SCENE: u32 = 90;
const DT_NS: u64 = 33_333_333; // 30 fps playback

const SceneBuf = struct {
    items: [MAX_SCENE_INSTANCES]Inst = @splat(.{}),
    len: u32 = 0,

    fn reset(self: *SceneBuf) void {
        self.len = 0;
    }

    fn push(self: *SceneBuf, inst: Inst) void {
        assert(self.len < MAX_SCENE_INSTANCES);
        var copy = inst;
        copy.z_order = self.len;
        copy.assertValid();
        self.items[self.len] = copy;
        self.len += 1;
    }

    fn text(
        self: *SceneBuf,
        ga: *burin.atlas.GlyphAtlas,
        str: []const u8,
        x: f32,
        y: f32,
        px_h: u16,
        color: Color,
    ) void {
        ga.emitText(&self.items, &self.len, str, x, y, px_h, color, null) catch {};
    }

    fn slice(self: *const SceneBuf) []const Inst {
        return self.items[0..self.len];
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;

    const pixels = try arena.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try arena.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try arena.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));

    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);
    const ga = try arena.create(burin.atlas.GlyphAtlas);
    ga.reset();
    const sb = try arena.create(SceneBuf);

    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/frames_glass");
    try cwd.createDirPath(io, "demo/frames_studio");
    try cwd.createDirPath(io, "demo/frames_bento");

    try renderLiquidGlass(io, cwd, &fb, scratch, ga, sb, png_buf);
    try renderOpenCodeStudio(io, cwd, &fb, scratch, ga, sb, png_buf);
    try renderSpringBento(io, cwd, &fb, scratch, ga, sb, png_buf);

    std.debug.print("Showcase rendered: 3 scenes x {d} frames ({d}x{d})\n", .{ FRAMES_PER_SCENE, WIDTH, HEIGHT });
}

fn saveFrame(
    io: Io,
    cwd: Io.Dir,
    fb: *const burin.cpu_raster.Framebuffer,
    png_buf: []u8,
    path: []const u8,
) !void {
    const png = try burin.cpu_raster.encodePng(fb, png_buf);
    try cwd.writeFile(io, .{ .sub_path = path, .data = png });
}

fn renderLiquidGlass(
    io: Io,
    cwd: Io.Dir,
    fb: *burin.cpu_raster.Framebuffer,
    scratch: []u8,
    ga: *burin.atlas.GlyphAtlas,
    sb: *SceneBuf,
    png_buf: []u8,
) !void {
    const bg = rgba8(0x07090FFF);
    const cyan = rgba8(0x00E5FFFF);
    const violet = rgba8(0x8B5CF6FF);
    const coral = rgba8(0xFF3E78FF);
    const emerald = rgba8(0x10B981FF);
    const text_hi = rgba8(0xF8FAFCFF);
    const text_dim = rgba8(0x94A3B8FF);

    var sw0 = burin.spring.SpringTrack.initSettled(0.0, .SNAPPY);
    var sw1 = burin.spring.SpringTrack.initSettled(1.0, .SNAPPY);
    var sw2 = burin.spring.SpringTrack.initSettled(0.0, .SNAPPY);
    var gauge0 = burin.spring.SpringTrack.initSettled(0.35, .SMOOTH);
    var gauge1 = burin.spring.SpringTrack.initSettled(0.55, .SMOOTH);
    var gauge2 = burin.spring.SpringTrack.initSettled(0.25, .SMOOTH);

    var path_buf: [128]u8 = undefined;
    var f: u32 = 0;
    while (f < FRAMES_PER_SCENE) : (f += 1) {
        const t: f32 = @as(f32, @floatFromInt(f)) / @as(f32, @floatFromInt(FRAMES_PER_SCENE));
        const tau: f32 = t * std.math.pi * 2.0;

        if (f == 10) {
            sw0.retarget(1.0, .{ .duration_s = 0.35, .bounce = 0.25 });
            gauge0.retarget(0.92, .SMOOTH);
            gauge1.retarget(0.84, .SMOOTH);
            gauge2.retarget(0.96, .SMOOTH);
        } else if (f == 38) {
            sw2.retarget(1.0, .{ .duration_s = 0.35, .bounce = 0.25 });
            sw1.retarget(0.0, .{ .duration_s = 0.35, .bounce = 0.22 });
        } else if (f == 66) {
            sw0.retarget(0.0, .{ .duration_s = 0.35, .bounce = 0.2 });
            sw1.retarget(1.0, .{ .duration_s = 0.35, .bounce = 0.25 });
            gauge0.retarget(0.68, .SMOOTH);
        }

        _ = sw0.step(DT_NS);
        _ = sw1.step(DT_NS);
        _ = sw2.step(DT_NS);
        _ = gauge0.step(DT_NS);
        _ = gauge1.step(DT_NS);
        _ = gauge2.step(DT_NS);

        sb.reset();

        const o1x = 240.0 + @cos(tau) * 140.0;
        const o1y = 180.0 + @sin(tau * 1.0) * 90.0;
        const o2x = 680.0 + @sin(tau) * 130.0;
        const o2y = 200.0 + @cos(tau) * 100.0;
        const o3x = 480.0 + @cos(tau + 2.1) * 180.0;
        const o3y = 390.0 + @sin(tau * 2.0) * 65.0;

        sb.push(.{
            .rect = .{ o1x - 210, o1y - 210, 420, 420 },
            .fill_rgba = .{ cyan[0], cyan[1], cyan[2], 0.55 },
            .kind = @intFromEnum(Kind.glow),
            .flags = Inst.FLAG_ADDITIVE,
        });
        sb.push(.{
            .rect = .{ o2x - 230, o2y - 230, 460, 460 },
            .fill_rgba = .{ violet[0], violet[1], violet[2], 0.58 },
            .kind = @intFromEnum(Kind.glow),
            .flags = Inst.FLAG_ADDITIVE,
        });
        sb.push(.{
            .rect = .{ o3x - 200, o3y - 200, 400, 400 },
            .fill_rgba = .{ coral[0], coral[1], coral[2], 0.48 },
            .kind = @intFromEnum(Kind.glow),
            .flags = Inst.FLAG_ADDITIVE,
        });

        sb.push(.{
            .rect = .{ 52, 42, 856, 456 },
            .radii = .{ 28, 28, 28, 28 },
            .fill_rgba = .{ 0.05, 0.07, 0.11, 0.35 },
            .border_rgba = .{ 1.0, 1.0, 1.0, 0.08 },
            .border_width = 1.0,
            .kind = @intFromEnum(Kind.rect),
        });

        sb.push(.{
            .rect = .{ 88, 66, 784, 408 },
            .radii = .{ 26, 26, 26, 26 },
            .fill_rgba = .{ 0.07, 0.09, 0.14, 0.52 },
            .border_rgba = .{ 0.85, 0.92, 1.0, 0.36 },
            .border_width = 1.5,
            .shadow_blur = 14.0,
            .kind = @intFromEnum(Kind.backdrop_blur),
            .flags = Inst.FLAG_SPECULAR_RIM,
        });

        sb.text(ga, "BURIN // LIQUID GLASS HUD", 122, 92, 20, text_hi);
        sb.text(ga, "ZIG 0.17 DETERMINISTIC SDF ORACLE", 122, 118, 12, text_dim);

        sb.push(.{
            .rect = .{ 660, 92, 94, 28 },
            .radii = .{ 14, 14, 14, 14 },
            .fill_rgba = .{ emerald[0], emerald[1], emerald[2], 0.22 },
            .border_rgba = .{ emerald[0], emerald[1], emerald[2], 0.75 },
            .border_width = 1.2,
        });
        sb.text(ga, "120 HZ", 682, 99, 13, emerald);

        sb.push(.{
            .rect = .{ 764, 92, 82, 28 },
            .radii = .{ 14, 14, 14, 14 },
            .fill_rgba = .{ cyan[0], cyan[1], cyan[2], 0.20 },
            .border_rgba = .{ cyan[0], cyan[1], cyan[2], 0.75 },
            .border_width = 1.2,
        });
        sb.text(ga, "0 ALLOC", 776, 99, 13, cyan);

        sb.push(.{
            .rect = .{ 120, 148, 430, 148 },
            .radii = .{ 18, 18, 18, 18 },
            .fill_rgba = .{ 0.05, 0.07, 0.12, 0.55 },
            .border_rgba = .{ 1.0, 1.0, 1.0, 0.14 },
            .border_width = 1.0,
        });
        sb.text(ga, "TELEMETRY RINGS", 140, 162, 12, text_dim);

        const g_vals = [3]f32{ gauge0.value, gauge1.value, gauge2.value };
        const g_cols = [3]Color{ cyan, violet, emerald };
        const g_labels = [3][]const u8{ "GPU", "SPRING", "DST" };
        const g_nums = [3][]const u8{ "92%", "84%", "96%" };

        for (0..3) |gi| {
            const cx: f32 = 196.0 + @as(f32, @floatFromInt(gi)) * 136.0;
            const cy: f32 = 228.0;
            sb.push(.{
                .rect = .{ cx, cy, 38.0, 7.0 },
                .radii = .{ 0.0, std.math.pi * 2.0, 0.0, 0.0 },
                .fill_rgba = .{ 1.0, 1.0, 1.0, 0.10 },
                .kind = @intFromEnum(Kind.arc),
            });
            sb.push(.{
                .rect = .{ cx, cy, 38.0, 7.0 },
                .radii = .{ -std.math.pi * 0.5, g_vals[gi] * std.math.pi * 2.0, 8.0, 0.0 },
                .fill_rgba = g_cols[gi],
                .shadow_rgba = .{ g_cols[gi][0], g_cols[gi][1], g_cols[gi][2], 0.45 },
                .kind = @intFromEnum(Kind.arc),
            });
            sb.text(ga, g_nums[gi], cx - 15.0, cy - 8.0, 14, text_hi);
            sb.text(ga, g_labels[gi], cx - 18.0, cy + 46.0, 11, text_dim);
        }

        sb.push(.{
            .rect = .{ 568, 148, 278, 148 },
            .radii = .{ 18, 18, 18, 18 },
            .fill_rgba = .{ 0.05, 0.07, 0.12, 0.55 },
            .border_rgba = .{ 1.0, 1.0, 1.0, 0.14 },
            .border_width = 1.0,
        });
        sb.text(ga, "SPRING CONTROLS", 588, 162, 12, text_dim);

        const sw_vals = [3]f32{ sw0.value, sw1.value, sw2.value };
        const sw_names = [3][]const u8{ "GLASS BLUR", "SDF ORACLE", "WIRE RING" };
        const sw_cols = [3]Color{ cyan, violet, emerald };

        for (0..3) |si| {
            const sy: f32 = 190.0 + @as(f32, @floatFromInt(si)) * 34.0;
            const v = std.math.clamp(sw_vals[si], 0.0, 1.0);
            sb.text(ga, sw_names[si], 588, sy + 4.0, 13, text_hi);

            const track_col: Color = .{
                0.20 + (sw_cols[si][0] - 0.20) * v,
                0.24 + (sw_cols[si][1] - 0.24) * v,
                0.32 + (sw_cols[si][2] - 0.32) * v,
                0.95,
            };
            sb.push(.{
                .rect = .{ 772, sy, 52, 26 },
                .radii = .{ 13, 13, 13, 13 },
                .fill_rgba = track_col,
                .border_rgba = .{ 1.0, 1.0, 1.0, 0.22 },
                .border_width = 1.0,
            });
            const knob_x = 775.0 + sw_vals[si] * 26.0;
            sb.push(.{
                .rect = .{ knob_x, sy + 3.0, 20, 20 },
                .radii = .{ 10, 10, 10, 10 },
                .fill_rgba = text_hi,
                .shadow_rgba = .{ 0, 0, 0, 0.45 },
                .shadow_blur = 4.0,
                .shadow_offset_y = 1.5,
            });
        }

        sb.push(.{
            .rect = .{ 120, 314, 726, 134 },
            .radii = .{ 18, 18, 18, 18 },
            .fill_rgba = .{ 0.04, 0.06, 0.10, 0.62 },
            .border_rgba = .{ 1.0, 1.0, 1.0, 0.14 },
            .border_width = 1.0,
        });
        sb.text(ga, "WAVEFORM // ANALYTIC SDF CAPSULES", 140, 328, 12, text_dim);

        const bars: u32 = 32;
        var prev_x: f32 = 0;
        var prev_y: f32 = 0;
        var bi: u32 = 0;
        while (bi < bars) : (bi += 1) {
            const bf: f32 = @floatFromInt(bi);
            const phase = bf * 0.38 + tau * 2.0;
            const amp = 0.25 + 0.75 * (0.5 + 0.5 * @sin(phase) * @cos(bf * 0.17 - tau));
            const bx = 144.0 + bf * 21.8;
            const bh = 12.0 + amp * 64.0;
            const by = 432.0 - bh;

            sb.push(.{
                .rect = .{ bx, by, 10.0, bh },
                .radii = .{ 5, 5, 5, 5 },
                .fill_rgba = .{ cyan[0], cyan[1], cyan[2], 0.85 },
                .border_rgba = .{ violet[0], violet[1], violet[2], 0.85 },
                .shadow_offset_x = std.math.pi * 0.5,
                .flags = Inst.FLAG_GRADIENT,
            });

            const sx = bx + 5.0;
            const sy = 392.0 - @sin(phase * 1.1) * 28.0 * (0.5 + 0.5 * @cos(bf * 0.22 + tau));
            if (bi > 0) {
                sb.push(.{
                    .rect = .{ prev_x, prev_y, sx, sy },
                    .fill_rgba = coral,
                    .shadow_rgba = .{ coral[0], coral[1], coral[2], 0.55 },
                    .border_width = 2.6,
                    .shadow_blur = 8.0,
                    .kind = @intFromEnum(Kind.segment),
                    .flags = Inst.FLAG_ADDITIVE,
                });
            }
            prev_x = sx;
            prev_y = sy;
        }

        burin.cpu_raster.rasterizeWithAtlas(fb, sb.slice(), bg, ga, scratch);
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_glass/frame_{d:0>3}.png", .{f});
        try saveFrame(io, cwd, fb, png_buf, frame_path);
        if (f == 24) {
            try saveFrame(io, cwd, fb, png_buf, "demo/liquid_glass_hud.png");
        }
    }
}

fn renderOpenCodeStudio(
    io: Io,
    cwd: Io.Dir,
    fb: *burin.cpu_raster.Framebuffer,
    scratch: []u8,
    ga: *burin.atlas.GlyphAtlas,
    sb: *SceneBuf,
    png_buf: []u8,
) !void {
    const bg = rgba8(0x0B0E14FF);
    const panel = rgba8(0x12161FFF);
    const elevated = rgba8(0x1A202DFF);
    const border = rgba8(0x283144FF);
    const accent = rgba8(0x4F8CFFFF);
    const green = rgba8(0x22C55EFF);
    const red = rgba8(0xEF4444FF);
    const amber = rgba8(0xF59E0BFF);
    const text_hi = rgba8(0xF1F5F9FF);
    const text_dim = rgba8(0x8A97ACFF);

    var palette_y = burin.spring.SpringTrack.initSettled(-240.0, .SNAPPY);
    var sel_y = burin.spring.SpringTrack.initSettled(92.0, .SNAPPY);
    var pal_row = burin.spring.SpringTrack.initSettled(0.0, .SNAPPY);

    var path_buf: [128]u8 = undefined;
    var f: u32 = 0;
    while (f < FRAMES_PER_SCENE) : (f += 1) {
        const t: f32 = @as(f32, @floatFromInt(f)) / @as(f32, @floatFromInt(FRAMES_PER_SCENE));
        const tau: f32 = t * std.math.pi * 2.0;

        if (f == 12) sel_y.retarget(140.0, .{ .duration_s = 0.30, .bounce = 0.18 });
        if (f == 26) palette_y.retarget(118.0, .{ .duration_s = 0.40, .bounce = 0.22 });
        if (f == 46) pal_row.retarget(1.0, .{ .duration_s = 0.25, .bounce = 0.15 });
        if (f == 60) pal_row.retarget(2.0, .{ .duration_s = 0.25, .bounce = 0.15 });
        if (f == 74) palette_y.retarget(-240.0, .{ .duration_s = 0.35, .bounce = 0.0 });

        _ = palette_y.step(DT_NS);
        _ = sel_y.step(DT_NS);
        _ = pal_row.step(DT_NS);

        sb.reset();

        sb.push(.{
            .rect = .{ 220, -140, 520, 280 },
            .fill_rgba = .{ accent[0], accent[1], accent[2], 0.22 },
            .kind = @intFromEnum(Kind.glow),
            .flags = Inst.FLAG_ADDITIVE,
        });

        sb.push(.{
            .rect = .{ 16, 16, 928, 508 },
            .radii = .{ 16, 16, 16, 16 },
            .fill_rgba = panel,
            .border_rgba = border,
            .border_width = 1.2,
            .shadow_rgba = .{ 0, 0, 0, 0.5 },
            .shadow_blur = 12.0,
        });

        sb.push(.{
            .rect = .{ 17, 17, 926, 38 },
            .radii = .{ 14, 14, 0, 0 },
            .fill_rgba = elevated,
        });
        sb.push(.{ .rect = .{ 34, 30, 12, 12 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = red });
        sb.push(.{ .rect = .{ 54, 30, 12, 12 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = amber });
        sb.push(.{ .rect = .{ 74, 30, 12, 12 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = green });
        sb.text(ga, "BURIN AGENT STUDIO // SRC/KERNEL.ZIG", 114, 29, 13, text_hi);
        sb.text(ga, "MAIN  B3C057D", 826, 29, 12, text_dim);

        sb.push(.{
            .rect = .{ 28, 66, 206, 446 },
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = rgba8(0x0E121AFF),
            .border_rgba = border,
            .border_width = 1.0,
        });
        sb.text(ga, "SESSIONS", 42, 76, 11, text_dim);

        sb.push(.{
            .rect = .{ 36, sel_y.value, 190, 40 },
            .radii = .{ 10, 10, 10, 10 },
            .fill_rgba = .{ accent[0], accent[1], accent[2], 0.20 },
            .border_rgba = .{ accent[0], accent[1], accent[2], 0.65 },
            .border_width = 1.2,
        });

        const sessions = [4][]const u8{ "SDF ORACLE", "WIRE RING", "GLYPH ATLAS", "DST FUZZER" };
        const s_dots = [4]Color{ green, accent, amber, green };
        for (0..4) |si| {
            const sy: f32 = 96.0 + @as(f32, @floatFromInt(si)) * 48.0;
            sb.push(.{ .rect = .{ 48, sy + 11, 8, 8 }, .radii = .{ 4, 4, 4, 4 }, .fill_rgba = s_dots[si] });
            sb.text(ga, sessions[si], 66, sy + 8, 13, text_hi);
        }

        sb.push(.{
            .rect = .{ 246, 66, 456, 446 },
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = rgba8(0x0E121AFF),
            .border_rgba = border,
            .border_width = 1.0,
        });

        sb.push(.{
            .rect = .{ 262, 82, 424, 46 },
            .radii = .{ 10, 10, 10, 10 },
            .fill_rgba = elevated,
            .border_rgba = border,
            .border_width = 1.0,
        });
        sb.text(ga, "> BUILD BURIN ZERO-ALLOC UI KERNEL", 276, 98, 13, text_hi);

        sb.push(.{
            .rect = .{ 262, 140, 292, 28 },
            .radii = .{ 8, 8, 8, 8 },
            .fill_rgba = .{ green[0], green[1], green[2], 0.16 },
            .border_rgba = .{ green[0], green[1], green[2], 0.60 },
            .border_width = 1.0,
        });
        sb.text(ga, "ZIG BUILD TEST: 12/12 PASS (17MS)", 274, 148, 12, green);

        sb.push(.{
            .rect = .{ 262, 180, 424, 246 },
            .radii = .{ 10, 10, 10, 10 },
            .fill_rgba = rgba8(0x090C12FF),
            .border_rgba = border,
            .border_width = 1.0,
        });
        sb.text(ga, "SRC/INSTANCE.ZIG   +42 -8", 276, 192, 12, text_dim);

        const diff_lines = [7]struct { txt: []const u8, kind: i8 }{
            .{ .txt = "  PUB CONST INSTANCE = EXTERN STRUCT {", .kind = 0 },
            .{ .txt = "-   ALLOCATOR: STD.MEM.ALLOCATOR,", .kind = -1 },
            .{ .txt = "+   RECT: [4]F32 = .{ 0, 0, 0, 0 },", .kind = 1 },
            .{ .txt = "+   RADII: [4]F32 = .{ 0, 0, 0, 0 },", .kind = 1 },
            .{ .txt = "+   FILL_RGBA: [4]F32 = .{ 0, 0, 0, 0 },", .kind = 1 },
            .{ .txt = "+   KIND: U32 = @INTFROMENUM(RECT),", .kind = 1 },
            .{ .txt = "+   COMPTIME { ASSERT(@SIZEOF == 128); }", .kind = 1 },
        };
        for (diff_lines, 0..) |dl, li| {
            const ly: f32 = 218.0 + @as(f32, @floatFromInt(li)) * 28.0;
            if (dl.kind == 1) {
                sb.push(.{ .rect = .{ 268, ly - 4, 412, 24 }, .radii = .{ 4, 4, 4, 4 }, .fill_rgba = .{ green[0], green[1], green[2], 0.14 } });
            } else if (dl.kind == -1) {
                sb.push(.{ .rect = .{ 268, ly - 4, 412, 24 }, .radii = .{ 4, 4, 4, 4 }, .fill_rgba = .{ red[0], red[1], red[2], 0.16 } });
            }
            const col = if (dl.kind == 1) green else if (dl.kind == -1) red else text_hi;
            sb.text(ga, dl.txt, 276, ly + 1, 11, col);
        }

        const pulse = 0.55 + 0.45 * @sin(tau * 3.0);
        sb.push(.{
            .rect = .{ 262, 442, 424, 52 },
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = elevated,
            .border_rgba = .{ accent[0], accent[1], accent[2], 0.35 + 0.35 * pulse },
            .border_width = 1.2,
        });
        sb.text(ga, "AGENT READY // CMD+K FOR PALETTE", 278, 461, 13, text_dim);

        sb.push(.{
            .rect = .{ 714, 66, 218, 446 },
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = rgba8(0x0E121AFF),
            .border_rgba = border,
            .border_width = 1.0,
        });
        sb.text(ga, "FRAME TELEMETRY", 728, 78, 12, text_dim);
        sb.text(ga, "0.42 MS", 728, 102, 24, text_hi);
        sb.text(ga, "ZERO HEAP ALLOCS", 728, 132, 11, green);

        sb.push(.{
            .rect = .{ 728, 158, 190, 110 },
            .radii = .{ 10, 10, 10, 10 },
            .fill_rgba = rgba8(0x090C12FF),
            .border_rgba = border,
            .border_width = 1.0,
        });
        var spx: f32 = 0;
        var spy: f32 = 0;
        for (0..18) |si| {
            const sf: f32 = @floatFromInt(si);
            const x = 738.0 + sf * 10.0;
            const y = 216.0 - @sin(sf * 0.55 + tau * 2.0) * 24.0 - @cos(sf * 0.9 - tau) * 10.0;
            if (si > 0) {
                sb.push(.{
                    .rect = .{ spx, spy, x, y },
                    .fill_rgba = accent,
                    .shadow_rgba = .{ accent[0], accent[1], accent[2], 0.55 },
                    .border_width = 2.2,
                    .shadow_blur = 6.0,
                    .kind = @intFromEnum(Kind.segment),
                    .flags = Inst.FLAG_ADDITIVE,
                });
            }
            spx = x;
            spy = y;
        }

        sb.text(ga, "ARENA 4 / 1024", 728, 290, 12, text_dim);
        sb.push(.{ .rect = .{ 728, 312, 190, 10 }, .radii = .{ 5, 5, 5, 5 }, .fill_rgba = elevated });
        sb.push(.{
            .rect = .{ 728, 312, 54.0 + 18.0 * pulse, 10 },
            .radii = .{ 5, 5, 5, 5 },
            .fill_rgba = accent,
            .border_rgba = green,
            .flags = Inst.FLAG_GRADIENT,
        });

        if (palette_y.value > -200.0) {
            const py = palette_y.value;
            sb.push(.{
                .rect = .{ 228, py, 472, 212 },
                .radii = .{ 20, 20, 20, 20 },
                .fill_rgba = .{ 0.08, 0.11, 0.18, 0.62 },
                .border_rgba = .{ 0.72, 0.85, 1.0, 0.45 },
                .border_width = 1.6,
                .shadow_blur = 14.0,
                .kind = @intFromEnum(Kind.backdrop_blur),
                .flags = Inst.FLAG_SPECULAR_RIM,
            });
            sb.text(ga, "> RUN COMMAND...", 244, py + 20, 16, text_hi);
            sb.push(.{ .rect = .{ 244, py + 48, 440, 1.5 }, .fill_rgba = .{ 1.0, 1.0, 1.0, 0.14 } });

            const hr_y = py + 60.0 + pal_row.value * 44.0;
            sb.push(.{
                .rect = .{ 244, hr_y, 440, 38 },
                .radii = .{ 10, 10, 10, 10 },
                .fill_rgba = .{ accent[0], accent[1], accent[2], 0.30 },
                .border_rgba = .{ accent[0], accent[1], accent[2], 0.80 },
                .border_width = 1.2,
            });

            const p_cmds = [3][]const u8{
                "RUN DETERMINISTIC SIM (1000 STEPS)",
                "CAPTURE HEADLESS PNG SNAPSHOT",
                "DUMP ACCESSIBILITY TREE JSON",
            };
            for (0..3) |pi| {
                sb.text(ga, p_cmds[pi], 254, py + 72.0 + @as(f32, @floatFromInt(pi)) * 44.0, 13, text_hi);
            }
        }

        burin.cpu_raster.rasterizeWithAtlas(fb, sb.slice(), bg, ga, scratch);
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_studio/frame_{d:0>3}.png", .{f});
        try saveFrame(io, cwd, fb, png_buf, frame_path);
        if (f == 48) {
            try saveFrame(io, cwd, fb, png_buf, "demo/opencode_studio.png");
        }
    }
}

fn renderSpringBento(
    io: Io,
    cwd: Io.Dir,
    fb: *burin.cpu_raster.Framebuffer,
    scratch: []u8,
    ga: *burin.atlas.GlyphAtlas,
    sb: *SceneBuf,
    png_buf: []u8,
) !void {
    const bg = rgba8(0x07080DFF);
    const cyan = rgba8(0x06B6D4FF);
    const indigo = rgba8(0x6366F1FF);
    const rose = rgba8(0xF43F5EFF);
    const amber = rgba8(0xF59E0BFF);
    const emerald = rgba8(0x10B981FF);
    const text_hi = rgba8(0xF8FAFCFF);
    const text_dim = rgba8(0x94A3B8FF);

    var focus_x = burin.spring.SpringTrack.initSettled(44.0, .SNAPPY);
    var focus_y = burin.spring.SpringTrack.initSettled(76.0, .SNAPPY);
    var bar_tracks: [6]burin.spring.SpringTrack = undefined;
    for (&bar_tracks) |*bt| bt.* = burin.spring.SpringTrack.initSettled(40.0, .SNAPPY);

    const tile_cols = [6]Color{ cyan, indigo, emerald, rose, amber, cyan };
    const tile_titles = [6][]const u8{
        "128B WIRE",
        "SDF ORACLE",
        "SPRINGS",
        "GLYPH R8",
        "DST FUZZ",
        "WGSL UBER",
    };
    const tile_sub = [6][]const u8{
        "FIXED RING",
        "CPU + GPU",
        "120 HZ",
        "SHELF PACK",
        "BIT-EXACT",
        "ZERO ALLOC",
    };

    var path_buf: [128]u8 = undefined;
    var f: u32 = 0;
    while (f < FRAMES_PER_SCENE) : (f += 1) {
        const t: f32 = @as(f32, @floatFromInt(f)) / @as(f32, @floatFromInt(FRAMES_PER_SCENE));
        const tau: f32 = t * std.math.pi * 2.0;

        if (f % 15 == 0) {
            const idx: usize = (f / 15) % 6;
            const col_i: f32 = @floatFromInt(idx % 3);
            const row_i: f32 = @floatFromInt(idx / 3);
            focus_x.retarget(44.0 + col_i * 296.0, .{ .duration_s = 0.36, .bounce = 0.28 });
            focus_y.retarget(76.0 + row_i * 218.0, .{ .duration_s = 0.36, .bounce = 0.28 });
            for (&bar_tracks, 0..) |*bt, bi| {
                const target_w: f32 = if (bi == idx) 216.0 else 72.0 + @as(f32, @floatFromInt((bi * 37 + f * 13) % 110));
                bt.retarget(target_w, .{ .duration_s = 0.38, .bounce = 0.22 });
            }
        }

        _ = focus_x.step(DT_NS);
        _ = focus_y.step(DT_NS);
        for (&bar_tracks) |*bt| _ = bt.step(DT_NS);

        sb.reset();

        sb.push(.{
            .rect = .{ focus_x.value - 60, focus_y.value - 60, 400, 320 },
            .fill_rgba = .{ indigo[0], indigo[1], indigo[2], 0.45 },
            .kind = @intFromEnum(Kind.glow),
            .flags = Inst.FLAG_ADDITIVE,
        });

        sb.text(ga, "BURIN // 120 HZ MOTION BENTO", 44, 28, 22, text_hi);
        sb.text(ga, "INTERRUPTIBLE ANALYTIC SPRINGS", 666, 34, 13, text_dim);

        for (0..6) |ti| {
            const col_i: f32 = @floatFromInt(ti % 3);
            const row_i: f32 = @floatFromInt(ti / 3);
            const tx = 44.0 + col_i * 296.0;
            const ty = 76.0 + row_i * 218.0;
            const c = tile_cols[ti];

            sb.push(.{
                .rect = .{ tx, ty, 276, 198 },
                .radii = .{ 20, 20, 20, 20 },
                .fill_rgba = .{ 0.08, 0.10, 0.16, 0.72 },
                .border_rgba = .{ 1.0, 1.0, 1.0, 0.16 },
                .border_width = 1.2,
                .shadow_blur = 10.0,
                .kind = @intFromEnum(Kind.backdrop_blur),
                .flags = Inst.FLAG_SPECULAR_RIM,
            });

            sb.push(.{ .rect = .{ tx + 22, ty + 24, 10, 10 }, .radii = .{ 5, 5, 5, 5 }, .fill_rgba = c });
            sb.text(ga, tile_titles[ti], tx + 42, ty + 21, 16, text_hi);
            sb.text(ga, tile_sub[ti], tx + 22, ty + 46, 12, text_dim);

            sb.push(.{
                .rect = .{ tx + 22, ty + 156, 232, 14 },
                .radii = .{ 7, 7, 7, 7 },
                .fill_rgba = .{ 1.0, 1.0, 1.0, 0.08 },
            });
            sb.push(.{
                .rect = .{ tx + 22, ty + 156, std.math.clamp(bar_tracks[ti].value, 14.0, 232.0), 14 },
                .radii = .{ 7, 7, 7, 7 },
                .fill_rgba = c,
                .border_rgba = text_hi,
                .flags = Inst.FLAG_GRADIENT,
            });

            const sweep = 1.2 + 4.4 * (0.5 + 0.5 * @sin(tau + @as(f32, @floatFromInt(ti)) * 1.1));
            sb.push(.{
                .rect = .{ tx + 218, ty + 102, 28.0, 5.5 },
                .radii = .{ -std.math.pi * 0.5, sweep, 6.0, 0.0 },
                .fill_rgba = c,
                .shadow_rgba = .{ c[0], c[1], c[2], 0.45 },
                .kind = @intFromEnum(Kind.arc),
            });
        }

        sb.push(.{
            .rect = .{ focus_x.value - 3, focus_y.value - 3, 282, 204 },
            .radii = .{ 22, 22, 22, 22 },
            .fill_rgba = .{ 0, 0, 0, 0 },
            .border_rgba = cyan,
            .border_width = 2.6,
            .shadow_rgba = .{ cyan[0], cyan[1], cyan[2], 0.35 },
            .shadow_blur = 8.0,
        });

        burin.cpu_raster.rasterizeWithAtlas(fb, sb.slice(), bg, ga, scratch);
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_bento/frame_{d:0>3}.png", .{f});
        try saveFrame(io, cwd, fb, png_buf, frame_path);
        if (f == 35) {
            try saveFrame(io, cwd, fb, png_buf, "demo/spring_bento.png");
        }
    }
}
