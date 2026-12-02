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
const FRAMES: u32 = 120; // 4 seconds at 30fps
const MAX_INSTANCES: u32 = 3072;
const FFT_BANDS: usize = 28;

fn emitRotaryKnob(
    ui: *burin.kit.DrawBuilder,
    ga: *burin.atlas.GlyphAtlas,
    cx: f32,
    cy: f32,
    r: f32,
    value: f32,
    label: []const u8,
    accent: Color,
) !void {
    const v = std.math.clamp(value, 0.0, 1.0);
    // Outer track arc (-225 deg to +45 deg = 270 deg sweep).
    const start_ang: f32 = std.math.pi * 0.75;
    const full_sweep: f32 = std.math.pi * 1.50;
    try ui.push(.{
        .rect = .{ cx, cy, r + 7.0, 4.0 },
        .radii = .{ start_ang, full_sweep, 0.0, 0.0 },
        .fill_rgba = col(255, 255, 255, 28),
        .kind = @backingInt(Kind.arc),
    });
    if (v > 0.01) {
        try ui.push(.{
            .rect = .{ cx, cy, r + 7.0, 4.0 },
            .radii = .{ start_ang, full_sweep * v, 6.0, 0.0 },
            .fill_rgba = accent,
            .shadow_rgba = .{ accent[0], accent[1], accent[2], 0.55 },
            .kind = @backingInt(Kind.arc),
        });
    }
    // Metallic brushed dial body.
    try ui.push(.{
        .rect = .{ cx - r, cy - r, r * 2.0, r * 2.0 },
        .radii = .{ r, r, r, r },
        .fill_rgba = col(26, 34, 52, 255),
        .border_rgba = col(148, 163, 184, 140),
        .shadow_rgba = col(0, 0, 0, 180),
        .border_width = 1.4,
        .shadow_blur = 8.0,
        .shadow_offset_y = 3.0,
        .flags = Inst.FLAG_SPECULAR_RIM,
    });
    // Glowing pointer needle.
    const needle_ang = start_ang + full_sweep * v;
    const nx0 = cx + @cos(needle_ang) * (r * 0.28);
    const ny0 = cy + @sin(needle_ang) * (r * 0.28);
    const nx1 = cx + @cos(needle_ang) * (r * 0.82);
    const ny1 = cy + @sin(needle_ang) * (r * 0.82);
    try ui.push(.{
        .rect = .{ nx0, ny0, nx1, ny1 },
        .radii = .{ 2.2, 0, 0, 0 },
        .fill_rgba = accent,
        .kind = @backingInt(Kind.segment),
    });
    const lw = burin.atlas.GlyphAtlas.measureWidth(label, 10);
    try ga.emitText(ui.buf, &ui.len, label, cx - lw * 0.5, cy + r + 14.0, 10, col(180, 195, 215, 255), null);
}

fn emitSaggyCable(
    ui: *burin.kit.DrawBuilder,
    p0: [2]f32,
    p3: [2]f32,
    sag: f32,
    color: Color,
    pulse_t: f32,
) !void {
    const mid_x = (p0[0] + p3[0]) * 0.5;
    const low_y = @max(p0[1], p3[1]) + sag;
    const p1 = [2]f32{ (p0[0] + mid_x) * 0.5, low_y };
    const p2 = [2]f32{ (p3[0] + mid_x) * 0.5, low_y };

    const steps: u32 = 16;
    var i: u32 = 0;
    while (i < steps) : (i += 1) {
        const t0 = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(steps));
        const t1 = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(steps));
        const a = burin.node_graph.evalCubic(p0, p1, p2, p3, t0);
        const b = burin.node_graph.evalCubic(p0, p1, p2, p3, t1);
        // Dark drop shadow under cable.
        try ui.push(.{
            .rect = .{ a[0], a[1] + 5.0, b[0], b[1] + 5.0 },
            .radii = .{ 3.4, 0, 0, 0 },
            .fill_rgba = col(0, 0, 0, 110),
            .kind = @backingInt(Kind.segment),
        });
        // Glowing colored cable sheath.
        try ui.push(.{
            .rect = .{ a[0], a[1], b[0], b[1] },
            .radii = .{ 2.6, 0, 0, 0 },
            .fill_rgba = color,
            .kind = @backingInt(Kind.segment),
        });
    }

    // Animated CV/Audio pulse traveling through the patch cable.
    const pt = burin.node_graph.evalCubic(p0, p1, p2, p3, std.math.clamp(pulse_t, 0.0, 1.0));
    try ui.push(.{
        .rect = .{ pt[0] - 18.0, pt[1] - 18.0, 36.0, 36.0 },
        .fill_rgba = .{ color[0], color[1], color[2], 0.55 },
        .kind = @backingInt(Kind.glow),
    });
    try ui.push(.{
        .rect = .{ pt[0] - 4.0, pt[1] - 4.0, 8.0, 8.0 },
        .radii = .{ 4, 4, 4, 4 },
        .fill_rgba = col(255, 255, 255, 245),
    });

    // Jack plugs at endpoints.
    for ([_][2]f32{ p0, p3 }) |ep| {
        try ui.push(.{
            .rect = .{ ep[0] - 6.5, ep[1] - 6.5, 13.0, 13.0 },
            .radii = .{ 6.5, 6.5, 6.5, 6.5 },
            .fill_rgba = col(20, 26, 40, 255),
            .border_rgba = color,
            .border_width = 2.0,
        });
    }
}

pub fn main(init: std.process.Init) !void {
    const gpa = init.arena.allocator();
    const io = init.io;
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(io, "demo/frames_synth");

    const pixels = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const scratch = try gpa.alloc(u8, @as(usize, WIDTH) * @as(usize, HEIGHT) * 4);
    const png_buf = try gpa.alloc(u8, burin.cpu_raster.pngBufferSize(WIDTH, HEIGHT));
    var fb = burin.cpu_raster.Framebuffer.init(WIDTH, HEIGHT, pixels);

    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    ga.* = .{};
    ga.reset();

    // Spring-physics FFT peak-hold bars!
    var peak_springs: [FFT_BANDS]burin.spring.SpringTrack = undefined;
    var bar_springs: [FFT_BANDS]burin.spring.SpringTrack = undefined;
    for (&peak_springs) |*s| s.* = burin.spring.SpringTrack.initSettled(0.2, .SMOOTH);
    for (&bar_springs) |*s| s.* = burin.spring.SpringTrack.initSettled(0.2, .SNAPPY);

    const curr_buf = try gpa.alloc(Inst, MAX_INSTANCES);
    const bg = col(6, 9, 16, 255);
    const dark = burin.theme.resolve(true);

    const c_cyan = col(34, 211, 238, 255);
    const c_emerald = col(52, 211, 153, 255);
    const c_amber = col(251, 191, 36, 255);
    const c_magenta = col(244, 114, 182, 255);
    const c_violet = col(167, 139, 250, 255);

    var frame: u32 = 0;
    while (frame < FRAMES) : (frame += 1) {
        const t = @as(f32, @floatFromInt(frame)) / @as(f32, @floatFromInt(FRAMES));
        const phase = t * std.math.pi * 2.0;
        const step_idx: usize = (frame / 4) % 16;
        const beat_pulse: f32 = @exp(-@mod(@as(f32, @floatFromInt(frame)), 7.5) * 0.45);

        var ui = burin.kit.DrawBuilder.init(curr_buf, dark, ga);

        // Ambient synth rack glow under-lighting.
        try ui.push(.{
            .rect = .{ 250.0 - 310.0, 210.0 - 310.0, 620.0, 620.0 },
            .fill_rgba = col(34, 211, 238, @intFromFloat(45.0 + beat_pulse * 40.0)),
            .kind = @backingInt(Kind.glow),
        });
        try ui.push(.{
            .rect = .{ 720.0 - 300.0, 210.0 - 300.0, 600.0, 600.0 },
            .fill_rgba = col(244, 114, 182, @intFromFloat(40.0 + beat_pulse * 35.0)),
            .kind = @backingInt(Kind.glow),
        });

        // Top Rack Header.
        try ui.card(18, 14, 924, 48, 12, true);
        try ga.emitText(curr_buf, &ui.len, "BURIN // MODULAR SYNTHESIS + LISSAJOUS OSCILLOSCOPE", 36, 30, 15, col(241, 245, 249, 255), null);
        try ui.badge(580, 26, "128 BPM SYNC", c_amber);
        try ui.badge(708, 26, "SPRING FFT-28", c_cyan);
        try ui.badge(842, 26, "CV PATCH", c_magenta);

        // LEFT MODULE: Dual-Trace CRT Lissajous + Waveform Oscilloscope.
        try ui.card(18, 74, 454, 290, 16, true);
        try ga.emitText(curr_buf, &ui.len, "X-Y LISSAJOUS HARMONIC SCOPE (3:4 FM)", 36, 90, 11, col(148, 163, 184, 255), null);

        const scope_x: f32 = 34.0;
        const scope_y: f32 = 112.0;
        const scope_w: f32 = 422.0;
        const scope_h: f32 = 236.0;
        try ui.push(.{
            .rect = .{ scope_x, scope_y, scope_w, scope_h },
            .radii = .{ 12, 12, 12, 12 },
            .fill_rgba = col(5, 11, 18, 245),
            .border_rgba = col(34, 211, 238, 95),
            .border_width = 1.4,
        });
        // Graticule grid lines.
        var gx: u32 = 1;
        while (gx < 8) : (gx += 1) {
            const x_pos = scope_x + (@as(f32, @floatFromInt(gx)) / 8.0) * scope_w;
            try ui.push(.{ .rect = .{ x_pos, scope_y + 4, 1.0, scope_h - 8 }, .fill_rgba = col(34, 211, 238, 18) });
        }
        var gy: u32 = 1;
        while (gy < 6) : (gy += 1) {
            const y_pos = scope_y + (@as(f32, @floatFromInt(gy)) / 6.0) * scope_h;
            try ui.push(.{ .rect = .{ scope_x + 4, y_pos, scope_w - 8, 1.0 }, .fill_rgba = col(34, 211, 238, 18) });
        }

        // Lissajous phosphor figure on left half of CRT.
        const liss_cx = scope_x + 118.0;
        const liss_cy = scope_y + scope_h * 0.5;
        const liss_r: f32 = 84.0;
        const liss_pts: u32 = 64;
        var li: u32 = 0;
        while (li < liss_pts) : (li += 1) {
            const a0 = (@as(f32, @floatFromInt(li)) / @as(f32, @floatFromInt(liss_pts))) * std.math.pi * 2.0;
            const a1 = (@as(f32, @floatFromInt(li + 1)) / @as(f32, @floatFromInt(liss_pts))) * std.math.pi * 2.0;
            const x0 = liss_cx + @sin(3.0 * a0 + phase) * liss_r * (0.88 + 0.12 * beat_pulse);
            const y0 = liss_cy + @sin(4.0 * a0 + phase * 2.0) * liss_r * 0.85;
            const x1 = liss_cx + @sin(3.0 * a1 + phase) * liss_r * (0.88 + 0.12 * beat_pulse);
            const y1 = liss_cy + @sin(4.0 * a1 + phase * 2.0) * liss_r * 0.85;
            try ui.push(.{
                .rect = .{ x0, y0, x1, y1 },
                .radii = .{ 2.3, 0, 0, 0 },
                .fill_rgba = c_cyan,
                .kind = @backingInt(Kind.segment),
            });
        }
        try ui.push(.{
            .rect = .{ liss_cx - 120.0, liss_cy - 120.0, 240.0, 240.0 },
            .fill_rgba = col(34, 211, 238, 42),
            .kind = @backingInt(Kind.glow),
        });

        // Dual FM waveform trace on right half of CRT.
        const wv_x0 = scope_x + 224.0;
        const wv_w: f32 = 182.0;
        const wv_pts: u32 = 36;
        var wi: u32 = 0;
        while (wi < wv_pts) : (wi += 1) {
            const wu0 = @as(f32, @floatFromInt(wi)) / @as(f32, @floatFromInt(wv_pts));
            const wu1 = @as(f32, @floatFromInt(wi + 1)) / @as(f32, @floatFromInt(wv_pts));
            const env0 = @sin(wu0 * std.math.pi);
            const env1 = @sin(wu1 * std.math.pi);
            const y0_a = liss_cy - 36.0 + @sin(wu0 * 18.0 + phase * 3.0 + @sin(wu0 * 6.0) * 1.6) * 34.0 * env0;
            const y1_a = liss_cy - 36.0 + @sin(wu1 * 18.0 + phase * 3.0 + @sin(wu1 * 6.0) * 1.6) * 34.0 * env1;
            try ui.push(.{
                .rect = .{ wv_x0 + wu0 * wv_w, y0_a, wv_x0 + wu1 * wv_w, y1_a },
                .radii = .{ 2.0, 0, 0, 0 },
                .fill_rgba = c_emerald,
                .kind = @backingInt(Kind.segment),
            });

            const y0_b = liss_cy + 44.0 + @cos(wu0 * 12.0 - phase * 2.0) * 28.0 * env0 * (0.7 + 0.5 * beat_pulse);
            const y1_b = liss_cy + 44.0 + @cos(wu1 * 12.0 - phase * 2.0) * 28.0 * env1 * (0.7 + 0.5 * beat_pulse);
            try ui.push(.{
                .rect = .{ wv_x0 + wu0 * wv_w, y0_b, wv_x0 + wu1 * wv_w, y1_b },
                .radii = .{ 2.0, 0, 0, 0 },
                .fill_rgba = c_magenta,
                .kind = @backingInt(Kind.segment),
            });
        }

        // RIGHT MODULE: 28-Band Spring-Physics FFT Spectrum Analyzer + 4 Rotary Knobs.
        try ui.card(486, 74, 456, 290, 16, true);
        try ga.emitText(curr_buf, &ui.len, "28-BAND SPRING-PHYSICS FFT SPECTRUM + FILTER BANK", 504, 90, 11, col(148, 163, 184, 255), null);

        const fft_x: f32 = 504.0;
        const fft_y: f32 = 112.0;
        const fft_w: f32 = 420.0;
        const fft_h: f32 = 128.0;
        try ui.push(.{
            .rect = .{ fft_x, fft_y, fft_w, fft_h },
            .radii = .{ 10, 10, 10, 10 },
            .fill_rgba = col(6, 10, 19, 235),
            .border_rgba = col(255, 255, 255, 24),
            .border_width = 1.0,
        });

        const bw: f32 = (fft_w - 24.0) / @as(f32, @floatFromInt(FFT_BANDS));
        var bi: usize = 0;
        while (bi < FFT_BANDS) : (bi += 1) {
            const bf = @as(f32, @floatFromInt(bi)) / @as(f32, @floatFromInt(FFT_BANDS));
            const raw_amp = std.math.clamp(
                0.22 + 0.45 * beat_pulse * @exp(-bf * 2.5) +
                    0.38 * (0.5 + 0.5 * @sin(phase * 3.0 + bf * 14.0)) * (1.0 - bf * 0.35),
                0.08,
                0.96,
            );
            bar_springs[bi].retarget(raw_amp, .SNAPPY);
            _ = bar_springs[bi].step(33_333_333);
            const cur_h = std.math.clamp(bar_springs[bi].value, 0.06, 0.96);

            if (cur_h > peak_springs[bi].value) {
                peak_springs[bi].snap(cur_h);
            } else {
                peak_springs[bi].retarget(cur_h, .SMOOTH);
                _ = peak_springs[bi].step(16_000_000);
            }
            const pk_h = std.math.clamp(peak_springs[bi].value, cur_h, 0.98);

            const bx = fft_x + 12.0 + @as(f32, @floatFromInt(bi)) * bw;
            const bar_px = cur_h * (fft_h - 18.0);
            const bar_col = if (bf < 0.33) c_cyan else if (bf < 0.66) c_violet else c_magenta;

            try ui.push(.{
                .rect = .{ bx, fft_y + fft_h - 8.0 - bar_px, bw - 3.0, bar_px },
                .radii = .{ 3, 3, 1, 1 },
                .fill_rgba = .{ bar_col[0], bar_col[1], bar_col[2], 0.85 },
            });
            // Floating spring peak-hold cap.
            const pk_y = fft_y + fft_h - 11.0 - pk_h * (fft_h - 18.0);
            try ui.push(.{
                .rect = .{ bx, pk_y, bw - 3.0, 3.0 },
                .radii = .{ 1.5, 1.5, 1.5, 1.5 },
                .fill_rgba = c_amber,
            });
        }

        // 4 Tactile Rotary Knobs below FFT analyzer.
        try emitRotaryKnob(&ui, ga, 558, 294, 24, 0.55 + 0.35 * @sin(phase), "CUTOFF", c_cyan);
        try emitRotaryKnob(&ui, ga, 662, 294, 24, 0.48 + 0.38 * @cos(phase * 1.5), "RESONANCE", c_emerald);
        try emitRotaryKnob(&ui, ga, 766, 294, 24, 0.62 + 0.28 * @sin(phase * 2.0), "FM INDEX", c_magenta);
        try emitRotaryKnob(&ui, ga, 870, 294, 24, 0.42 + 0.35 * @cos(phase), "REVERB", c_amber);

        // BOTTOM MODULE: 16-Step Illuminated Sequencer + Patch Bay.
        try ui.card(18, 378, 924, 146, 16, true);
        try ga.emitText(curr_buf, &ui.len, "16-STEP POLYPHONIC SEQUENCER + MODULAR CV PATCH BAY", 36, 394, 11, col(148, 163, 184, 255), null);

        const pad_w: f32 = 48.0;
        const pad_gap: f32 = 8.0;
        const seq_x0: f32 = 36.0;
        const seq_y: f32 = 420.0;
        var si: usize = 0;
        while (si < 16) : (si += 1) {
            const px = seq_x0 + @as(f32, @floatFromInt(si)) * (pad_w + pad_gap);
            const is_active = (si == step_idx);
            const is_accent = (si % 4 == 0);
            const pcol = if (is_active) c_amber else if (is_accent) c_cyan else c_violet;
            try ui.push(.{
                .rect = .{ px, seq_y, pad_w, 64.0 },
                .radii = .{ 10, 10, 10, 10 },
                .fill_rgba = if (is_active)
                    .{ pcol[0], pcol[1], pcol[2], 0.85 }
                else if (is_accent)
                    .{ pcol[0], pcol[1], pcol[2], 0.25 }
                else
                    col(15, 22, 38, 190),
                .border_rgba = if (is_active) col(255, 255, 255, 240) else .{ pcol[0], pcol[1], pcol[2], 0.55 },
                .border_width = if (is_active) 1.8 else 1.0,
            });
            if (is_active) {
                try ui.push(.{
                    .rect = .{ px + pad_w * 0.5 - 56.0, seq_y + 32.0 - 56.0, 112.0, 112.0 },
                    .fill_rgba = .{ c_amber[0], c_amber[1], c_amber[2], 0.35 },
                    .kind = @backingInt(Kind.glow),
                });
            }
            var nbuf: [8]u8 = undefined;
            const nstr = std.fmt.bufPrint(&nbuf, "{d:0>2}", .{si + 1}) catch "00";
            try ga.emitText(curr_buf, &ui.len, nstr, px + 16.0, seq_y + 26.0, 12, if (is_active) col(10, 12, 20, 255) else col(203, 213, 225, 255), null);
        }

        // Draped Glowing Modular Patch Cables across the synth rack!
        try emitSaggyCable(&ui, .{ 106, 356 }, .{ 558, 354 }, 62.0, c_cyan, @mod(t * 3.0, 1.0));
        try emitSaggyCable(&ui, .{ 388, 356 }, .{ 766, 354 }, 78.0, c_magenta, @mod(t * 3.0 + 0.45, 1.0));
        try emitSaggyCable(&ui, .{ 662, 354 }, .{ 870, 496 }, 44.0, c_amber, @mod(t * 2.0 + 0.2, 1.0));

        burin.cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), bg, ga, scratch);

        var path_buf: [96]u8 = undefined;
        const frame_path = try std.fmt.bufPrint(&path_buf, "demo/frames_synth/frame_{d:0>3}.png", .{frame});
        const png_bytes = try burin.cpu_raster.encodePng(&fb, png_buf);
        try cwd.writeFile(io, .{ .sub_path = frame_path, .data = png_bytes });

        if (frame == 44) {
            try cwd.writeFile(io, .{ .sub_path = "demo/synth_cockpit.png", .data = png_bytes });
            const svg_buf = try gpa.alloc(u8, 262144);
            var sw = Io.Writer.fixed(svg_buf);
            try burin.svg_export.writeSvg(&sw, WIDTH, HEIGHT, bg, ui.slice());
            try cwd.writeFile(io, .{ .sub_path = "demo/synth_cockpit.svg", .data = sw.buffered() });
        }
    }

    std.debug.print("Modular Synth Cockpit rendered: {d} frames ({d}x{d})\n", .{ FRAMES, WIDTH, HEIGHT });
}
