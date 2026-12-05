const std = @import("std");
const burin = @import("burin");

/// High-contrast two-tone 7-module audio telemetry cockpit demo:
/// 1. Multi-track arrangement timeline
/// 2. Log-frequency filled spectrum (`ChartPainter.filledSpectrum` via `Kind.shard`)
/// 3. Occluded 3D perspective waterfall history (`ChartPainter.waterfallHistory` via `Kind.shard`)
/// 4. Polar stereo vectorscope (`Kind.segment`)
/// 5. 360-degree radial ring (`Kind.arc`)
/// 6. Time-domain oscilloscope (`Kind.segment`)
/// 7. Live tabular LUFS / peak / phase readouts
pub fn main() !void {
    const gpa = std.heap.page_allocator;
    const width: u32 = 640;
    const height: u32 = 360;

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    const pixels = try gpa.alloc(u8, @as(usize, width) * @as(usize, height) * 4);
    defer gpa.free(pixels);
    var fb = burin.cpu_raster.Framebuffer.init(width, height, pixels);

    var inst_buf: [2048]burin.instance.Instance = @splat(.{});
    const dark = burin.theme.resolve(true);

    const hash_a = try renderCockpit(&fb, &inst_buf, dark, ga);
    const hash_b = try renderCockpit(&fb, &inst_buf, dark, ga);
    if (hash_a != hash_b) return error.NonDeterministicCockpit;

    std.debug.print("[audio-cockpit-demo] PASS modules=7 replay_hash=0x{x:0>16}\n", .{hash_a});
}

fn renderCockpit(
    fb: *burin.cpu_raster.Framebuffer,
    inst_buf: []burin.instance.Instance,
    dark: *const burin.theme.ThemeTokens,
    ga: *burin.atlas.GlyphAtlas,
) !u64 {
    var ui = burin.kit.DrawBuilder.init(inst_buf, dark, ga);
    const bg: [4]f32 = .{ 0.04, 0.05, 0.06, 1.0 };
    const panel: [4]f32 = .{ 0.08, 0.09, 0.11, 1.0 };
    const border: [4]f32 = .{ 0.22, 0.25, 0.30, 0.9 };
    const ink: [4]f32 = .{ 0.94, 0.96, 0.98, 1.0 };
    const accent: [4]f32 = .{ 0.96, 0.56, 0.18, 1.0 };
    const accent_fill: [4]f32 = .{ 0.96, 0.56, 0.18, 0.26 };

    // Module 1: Multi-track arrangement timeline (top bar).
    try ui.push(.{ .rect = .{ 8, 8, 624, 72 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.0 });
    var tr: u32 = 0;
    while (tr < 4) : (tr += 1) {
        const ty = 18.0 + @as(f32, @floatFromInt(tr)) * 14.0;
        const clip_x = 24.0 + @as(f32, @floatFromInt(tr * 42));
        const clip_w = 180.0 + @as(f32, @floatFromInt((tr % 2) * 90));
        try ui.push(.{
            .rect = .{ clip_x, ty, clip_w, 9.0 },
            .radii = .{ 2, 2, 2, 2 },
            .fill_rgba = if (tr == 1) accent else .{ 0.28, 0.32, 0.38, 0.95 },
        });
    }
    // Playhead line.
    try ui.push(.{
        .rect = .{ 264.0, 12.0, 264.0, 76.0 },
        .fill_rgba = ink,
        .border_width = 1.5,
        .kind = @backingInt(burin.instance.Kind.segment),
    });

    // Module 2: Log-frequency filled spectrum via Kind.shard.
    try ui.push(.{ .rect = .{ 8, 88, 308, 124 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.0 });
    var spec: [24]f32 = undefined;
    for (&spec, 0..) |*v, idx| {
        const t = @as(f32, @floatFromInt(idx)) / 23.0;
        v.* = std.math.clamp(0.18 + 0.62 * @exp(-((t - 0.32) * (t - 0.32)) / 0.04) + 0.24 * @sin(t * 9.0) * @sin(t * 9.0), 0.05, 0.96);
    }
    try burin.chart.ChartPainter.filledSpectrum(&ui, 18, 98, 288, 104, &spec, accent_fill, accent);

    // Module 3: 3D occluded waterfall history via Kind.shard.
    try ui.push(.{ .rect = .{ 324, 88, 308, 124 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.0 });
    var wf_rows: [6][16]f32 = undefined;
    var row_slices: [6][]const f32 = undefined;
    for (&wf_rows, 0..) |*row, r_idx| {
        const rf = @as(f32, @floatFromInt(r_idx));
        for (row, 0..) |*v, c_idx| {
            const cf = @as(f32, @floatFromInt(c_idx)) / 15.0;
            const center = 0.25 + rf * 0.09;
            v.* = std.math.clamp(0.10 + 0.78 * @exp(-((cf - center) * (cf - center)) / 0.03), 0.05, 0.95);
        }
        row_slices[r_idx] = row;
    }
    try burin.chart.ChartPainter.waterfallHistory(&ui, 336, 98, 284, 104, &row_slices, panel, ink, 5.0, 9.0);

    // Module 4: Polar stereo vectorscope.
    try ui.push(.{ .rect = .{ 8, 220, 148, 132 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.0 });
    const vcx: f32 = 82.0;
    const vcy: f32 = 286.0;
    var k: u32 = 0;
    while (k < 24) : (k += 1) {
        const a0 = @as(f32, @floatFromInt(k)) * 0.26;
        const a1 = a0 + 0.26;
        const r0 = 26.0 + 18.0 * @sin(a0 * 3.0);
        const r1 = 26.0 + 18.0 * @sin(a1 * 3.0);
        try ui.push(.{
            .rect = .{ vcx + @cos(a0) * r0, vcy + @sin(a0) * r0, vcx + @cos(a1) * r1, vcy + @sin(a1) * r1 },
            .fill_rgba = accent,
            .border_width = 1.2,
            .kind = @backingInt(burin.instance.Kind.segment),
        });
    }

    // Module 5: 360-degree radial ring.
    try ui.push(.{ .rect = .{ 164, 220, 148, 132 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.0 });
    try burin.chart.ChartPainter.concentricRings(&ui, 238, 286, 44, 5, &.{ 0.86, 0.62 }, &.{ accent, ink });

    // Module 6: Time-domain oscilloscope.
    try ui.push(.{ .rect = .{ 320, 220, 156, 132 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.0 });
    var s: u32 = 0;
    while (s < 20) : (s += 1) {
        const t0 = @as(f32, @floatFromInt(s)) / 20.0;
        const t1 = @as(f32, @floatFromInt(s + 1)) / 20.0;
        const y0 = 286.0 + @sin(t0 * 12.566) * 34.0;
        const y1 = 286.0 + @sin(t1 * 12.566) * 34.0;
        try ui.push(.{
            .rect = .{ 332.0 + t0 * 132.0, y0, 332.0 + t1 * 132.0, y1 },
            .fill_rgba = ink,
            .border_width = 1.4,
            .kind = @backingInt(burin.instance.Kind.segment),
        });
    }

    // Module 7: Tabular LUFS / peak / phase readouts.
    try ui.push(.{ .rect = .{ 484, 220, 148, 132 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.0 });
    var lufs_buf: [24]u8 = undefined;
    const lufs_txt = std.fmt.bufPrint(&lufs_buf, "LUFS -14.2", .{}) catch unreachable;
    try ui.textBox(496, 240, 124, 24, lufs_txt, 13, ink, .clip, 0.0);
    var peak_buf: [24]u8 = undefined;
    const peak_txt = std.fmt.bufPrint(&peak_buf, "PEAK  -0.8", .{}) catch unreachable;
    try ui.textBox(496, 272, 124, 24, peak_txt, 13, accent, .clip, 0.0);
    var phase_buf: [24]u8 = undefined;
    const phase_txt = std.fmt.bufPrint(&phase_buf, "PHAS +0.94", .{}) catch unreachable;
    try ui.textBox(496, 304, 124, 24, phase_txt, 13, ink, .clip, 0.0);

    var shard_count: usize = 0;
    for (ui.slice()) |inst| {
        if (inst.kind == @backingInt(burin.instance.Kind.shard)) shard_count += 1;
    }
    if (shard_count < 100) return error.MissingShardGeometry;

    burin.cpu_raster.rasterizeWithAtlas(fb, ui.slice(), bg, ga, null);
    return fb.hash64();
}
