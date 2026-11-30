const std = @import("std");
const instance = @import("instance.zig");
const cpu_raster = @import("cpu_raster.zig");
const atlas_mod = @import("atlas.zig");
const theme = @import("theme.zig");
const kit = @import("kit.zig");
const games3d = @import("games3d.zig");

pub const PH_W: usize = 336;
pub const PH_H: usize = 232;

pub var g_phantasm_fb: [PH_W * PH_H * 4]u8 = undefined;
pub var g_phantasm_tmp: [PH_W * PH_H * 4]u8 = undefined;
pub var g_phantasm_buf: [128]u8 = @splat(0);
pub var g_phantasm_len: u16 = 0;
pub var g_phantasm_fx: u8 = 0;
pub var g_phantasm_text_fx: u8 = 1;
pub var g_phantasm_chroma: bool = true;
pub var g_phantasm_freeze: bool = false;
pub var g_phantasm_pulse_x: f32 = 168.0;
pub var g_phantasm_pulse_y: f32 = 116.0;
pub var g_phantasm_pulse_ttl: f32 = 0.0;

pub fn clearPhantasmMirror() void {
    var i: usize = 0;
    while (i < g_phantasm_fb.len) : (i += 4) {
        g_phantasm_fb[i + 0] = 8;
        g_phantasm_fb[i + 1] = 5;
        g_phantasm_fb[i + 2] = 15;
        g_phantasm_fb[i + 3] = 255;
    }
}

pub fn setPhantasmDefault() void {
    const def = "Phantasm\nMirror";
    @memcpy(g_phantasm_buf[0..def.len], def);
    g_phantasm_len = @intCast(def.len);
}

// ---------------------------------------------------------------------------
// 7. PHANTASM — Optical Feedback Mirror (0-char Backspace, Enter=NL, 5 Optical FX,
//    Chroma Drift, Freeze Mirror, Shed Skin, Click-to-Pulse, Breathing/Dodging Controls)
// ---------------------------------------------------------------------------
pub fn stepPhantasmMirror(dt: f32, g_phase: f32, g_pointer_x: f32, g_pointer_y: f32, g_atlas: *atlas_mod.GlyphAtlas) void {
    if (g_phantasm_pulse_ttl > 0.0) {
        g_phantasm_pulse_ttl = @max(0.0, g_phantasm_pulse_ttl - dt * 1.8);
    }
    if (g_phantasm_freeze) return;

    const wf: f32 = @floatFromInt(PH_W);
    const hf: f32 = @floatFromInt(PH_H);
    const cx = wf * 0.5;
    const cy = hf * 0.5;

    // Recursive optical feedback advection pass across all 5 optical shader modes.
    const ang: f32 = switch (g_phantasm_fx) {
        0 => 0.045, // VORTEX
        1 => 0.025, // KALEIDO
        2 => 0.0,   // LIQUID
        3 => -0.032, // SOLARIZE
        else => 0.015, // SHOCKWAVE
    };
    const ca = @cos(ang);
    const sa = @sin(ang);
    const zoom: f32 = switch (g_phantasm_fx) {
        0 => 0.968,
        1 => 0.974,
        2 => 0.985,
        3 => 0.972,
        else => 0.955,
    };

    var y: usize = 0;
    while (y < PH_H) : (y += 1) {
        const dy = @as(f32, @floatFromInt(y)) - cy;
        const row_off = y * PH_W * 4;
        var x: usize = 0;
        while (x < PH_W) : (x += 1) {
            const dx = @as(f32, @floatFromInt(x)) - cx;
            var sx: f32 = 0.0;
            var sy: f32 = 0.0;

            switch (g_phantasm_fx) {
                0 => { // 1/10 VORTEX
                    sx = cx + (dx * ca - dy * sa) * zoom;
                    sy = cy + (dx * sa + dy * ca) * zoom;
                },
                1 => { // 2/10 KALEIDO (4-quadrant mirror fold)
                    const adx = @abs(dx);
                    const ady = @abs(dy);
                    sx = cx + (adx * ca - ady * sa) * zoom;
                    sy = cy + (adx * sa + ady * ca) * zoom;
                },
                2 => { // 3/10 LIQUID
                    sx = @as(f32, @floatFromInt(x)) + @sin(@as(f32, @floatFromInt(y)) * 0.08 + g_phase * 2.4) * 2.6;
                    sy = @as(f32, @floatFromInt(y)) + @cos(@as(f32, @floatFromInt(x)) * 0.07 - g_phase * 2.0) * 2.4;
                },
                3 => { // 4/10 SOLARIZE
                    sx = cx + (dx * ca - dy * sa) * zoom;
                    sy = cy + (dx * sa + dy * ca) * zoom;
                },
                4 => { // 5/10 SHOCKWAVE
                    const r = @sqrt(dx * dx + dy * dy + 1.0);
                    const pull = 1.0 - (3.5 + 2.5 * @sin(r * 0.14 - g_phase * 4.5)) / (r + 12.0);
                    sx = cx + dx * pull;
                    sy = cy + dy * pull;
                },
                5 => { // 6/10 TUNNEL WARP (strong radial zoom pull)
                    sx = cx + dx * 0.925;
                    sy = cy + dy * 0.925;
                },
                6 => { // 7/10 PRISM SPLIT (horizontal mirror + diagonal shear)
                    sx = cx + @abs(dx) * 0.96 + dy * 0.05;
                    sy = cy + dy * 0.96 - @abs(dx) * 0.03;
                },
                7 => { // 8/10 MELT DRIP (downward viscous gravity drip)
                    sx = @as(f32, @floatFromInt(x)) + @sin(@as(f32, @floatFromInt(x)) * 0.09 + g_phase * 1.6) * 1.4;
                    sy = @as(f32, @floatFromInt(y)) - 2.6 - @abs(@sin(@as(f32, @floatFromInt(x)) * 0.06)) * 2.2;
                },
                8 => { // 9/10 GLITCH SCAN (alternating scanline shear)
                    const band_shift: f32 = if ((y / 6) % 2 == 0) 4.2 else -4.2;
                    sx = @as(f32, @floatFromInt(x)) + band_shift;
                    sy = @as(f32, @floatFromInt(y)) - 0.6;
                },
                else => { // 10/10 STARBURST (8-spoke rotational radial burst)
                    const a_sp = std.math.atan2(dy, dx);
                    const sp = 0.93 + 0.045 * @sin(a_sp * 8.0 + g_phase * 2.5);
                    sx = cx + dx * sp;
                    sy = cy + dy * sp;
                },
            }

            const ix: usize = @intFromFloat(std.math.clamp(sx, 0.0, wf - 1.0));
            const iy: usize = @intFromFloat(std.math.clamp(sy, 0.0, hf - 1.0));
            const src_off = (iy * PH_W + ix) * 4;
            var r_v: u32 = g_phantasm_fb[src_off + 0];
            var g_v: u32 = g_phantasm_fb[src_off + 1];
            var b_v: u32 = g_phantasm_fb[src_off + 2];

            // Gentle optical decay + optional Chroma Drift channel rotation.
            if (g_phantasm_chroma) {
                const nr = (r_v * 224 + g_v * 20) >> 8;
                const ng = (g_v * 224 + b_v * 20) >> 8;
                const nb = (b_v * 224 + r_v * 20) >> 8;
                r_v = nr;
                g_v = ng;
                b_v = nb;
            } else {
                r_v = (r_v * 238) >> 8;
                g_v = (g_v * 238) >> 8;
                b_v = (b_v * 238) >> 8;
            }
            if (g_phantasm_fx == 3 and r_v > 180) {
                r_v = 255 - (r_v - 180);
            }

            const dst_off = row_off + x * 4;
            g_phantasm_tmp[dst_off + 0] = @intCast(@min(255, r_v));
            g_phantasm_tmp[dst_off + 1] = @intCast(@min(255, g_v));
            g_phantasm_tmp[dst_off + 2] = @intCast(@min(255, b_v));
            g_phantasm_tmp[dst_off + 3] = 255;
        }
    }
    @memcpy(&g_phantasm_fb, &g_phantasm_tmp);

    // Stamp live pointer / click-to-pulse luminous orb into the feedback buffer.
    const orb_x = if (g_phantasm_pulse_ttl > 0.0) g_phantasm_pulse_x else std.math.clamp((g_pointer_x - 18.0) * 0.5, 16.0, wf - 16.0);
    const orb_y = if (g_phantasm_pulse_ttl > 0.0) g_phantasm_pulse_y else std.math.clamp((g_pointer_y - 60.0) * 0.5, 16.0, hf - 16.0);
    const orb_r: f32 = if (g_phantasm_pulse_ttl > 0.0) 10.0 + (1.0 - g_phantasm_pulse_ttl) * 26.0 else 7.5;
    const min_x: usize = @intFromFloat(@max(0.0, orb_x - orb_r - 2.0));
    const max_x: usize = @intFromFloat(@min(wf - 1.0, orb_x + orb_r + 2.0));
    const min_y: usize = @intFromFloat(@max(0.0, orb_y - orb_r - 2.0));
    const max_y: usize = @intFromFloat(@min(hf - 1.0, orb_y + orb_r + 2.0));
    var py: usize = min_y;
    while (py <= max_y) : (py += 1) {
        const fpy: f32 = @floatFromInt(py);
        var px: usize = min_x;
        while (px <= max_x) : (px += 1) {
            const fpx: f32 = @floatFromInt(px);
            const d = @sqrt((fpx - orb_x) * (fpx - orb_x) + (fpy - orb_y) * (fpy - orb_y));
            if (@abs(d - orb_r) < 2.6) {
                const off = (py * PH_W + px) * 4;
                g_phantasm_fb[off + 0] = 255;
                g_phantasm_fb[off + 1] = 228;
                g_phantasm_fb[off + 2] = 96;
            }
        }
    }

    // Stamp live multi-line quadratic Bezier text directly into the optical feedback mirror!
    const content = g_phantasm_buf[0..g_phantasm_len];
    if (content.len > 0) {
        const text_col: theme.Color = .{
            0.96,
            0.22 + 0.16 * @sin(g_phase * 1.4),
            0.64 + 0.20 * @cos(g_phase * 1.1),
            1.0,
        };
        const px_h: f32 = 44.0;
        const line_step: f32 = 50.0;
        var line_idx: usize = 0;
        var start: usize = 0;
        var pos: usize = 0;
        while (pos <= content.len and line_idx < 4) : (pos += 1) {
            if (pos == content.len or content[pos] == '\n') {
                const line = content[start..pos];
                const tw = atlas_mod.GlyphAtlas.measureWidth(line, @intFromFloat(px_h));
                const lx = @max(12.0, (wf - tw) * 0.5);
                const ly = 56.0 + @as(f32, @floatFromInt(line_idx)) * line_step;
                const cbox: [4]f32 = .{ 6.0, 6.0, wf - 12.0, hf - 12.0 };
                switch (g_phantasm_text_fx) {
                    0 => g_atlas.font_cache.renderTextClipped(&g_phantasm_fb, PH_W, PH_H, line, lx, ly, px_h, text_col, cbox),
                    1 => { // WAVE
                        var cx_t = lx;
                        for (line, 0..) |ch, ci| {
                            const wy = @sin(g_phase * 3.0 + @as(f32, @floatFromInt(ci)) * 0.65 + @as(f32, @floatFromInt(line_idx))) * 6.5;
                            const one = [1]u8{ch};
                            g_atlas.font_cache.renderTextClipped(&g_phantasm_fb, PH_W, PH_H, &one, cx_t, ly + wy, px_h, text_col, cbox);
                            cx_t += atlas_mod.GlyphAtlas.measureChar(ch, @intFromFloat(px_h));
                        }
                    },
                    2 => { // CHROMATIC SPLIT
                        const off = 3.0 + 1.5 * @sin(g_phase * 2.5);
                        g_atlas.font_cache.renderTextClipped(&g_phantasm_fb, PH_W, PH_H, line, lx - off, ly, px_h, .{ 1.0, 0.25, 0.45, 0.85 }, cbox);
                        g_atlas.font_cache.renderTextClipped(&g_phantasm_fb, PH_W, PH_H, line, lx + off, ly, px_h, .{ 0.22, 0.88, 1.0, 0.85 }, cbox);
                        g_atlas.font_cache.renderTextClipped(&g_phantasm_fb, PH_W, PH_H, line, lx, ly, px_h, .{ 1.0, 0.96, 0.98, 1.0 }, cbox);
                    },
                    3 => { // ECHO
                        g_atlas.font_cache.renderTextClipped(&g_phantasm_fb, PH_W, PH_H, line, lx + 8.0, ly + 6.0, px_h, .{ 0.98, 0.78, 0.25, 0.45 }, cbox);
                        g_atlas.font_cache.renderTextClipped(&g_phantasm_fb, PH_W, PH_H, line, lx + 4.0, ly + 3.0, px_h, .{ 0.95, 0.35, 0.68, 0.72 }, cbox);
                        g_atlas.font_cache.renderTextClipped(&g_phantasm_fb, PH_W, PH_H, line, lx, ly, px_h, .{ 1.0, 0.96, 1.0, 1.0 }, cbox);
                    },
                    4 => { // SCATTER
                        var cx_t = lx;
                        for (line, 0..) |ch, ci| {
                            const fci: f32 = @floatFromInt(ci);
                            const ox = @cos(g_phase * 2.2 + fci * 1.4) * 4.0;
                            const oy = @sin(g_phase * 2.6 + fci * 1.9) * 7.5;
                            const one = [1]u8{ch};
                            g_atlas.font_cache.renderTextClipped(&g_phantasm_fb, PH_W, PH_H, &one, cx_t + ox, ly + oy, px_h, if (ci % 2 == 0) .{ 1.0, 0.84, 0.32, 1.0 } else text_col, cbox);
                            cx_t += atlas_mod.GlyphAtlas.measureChar(ch, @intFromFloat(px_h));
                        }
                    },
                    else => { // EMBOSS
                        g_atlas.font_cache.renderTextClipped(&g_phantasm_fb, PH_W, PH_H, line, lx - 2.0, ly - 2.0, px_h, .{ 1.0, 0.86, 0.42, 1.0 }, cbox);
                        g_atlas.font_cache.renderTextClipped(&g_phantasm_fb, PH_W, PH_H, line, lx + 2.0, ly + 2.0, px_h, .{ 0.06, 0.04, 0.12, 1.0 }, cbox);
                        g_atlas.font_cache.renderTextClipped(&g_phantasm_fb, PH_W, PH_H, line, lx, ly, px_h, text_col, cbox);
                    },
                }
                start = pos + 1;
                line_idx += 1;
            }
        }
    }
}

pub fn renderPhantasm(fb: *cpu_raster.Framebuffer, ui: *kit.DrawBuilder, g_atlas: *atlas_mod.GlyphAtlas, scratch: []u8, w: u32, h: u32, g_phase: f32, g_pointer_x: f32, g_pointer_y: f32, last_clear: *theme.Color) void {
    const bg: theme.Color = .{ 0.024, 0.016, 0.043, 1.0 }; // #06040b
    const panel: theme.Color = .{ 0.063, 0.043, 0.106, 1.0 }; // #100b1b
    const border: theme.Color = .{ 0.18, 0.133, 0.29, 1.0 };
    const ivory: theme.Color = .{ 0.96, 0.94, 1.0, 1.0 };
    const muted: theme.Color = .{ 0.68, 0.62, 0.84, 1.0 };
    const orchid: theme.Color = .{ 0.91, 0.47, 0.98, 1.0 };
    const ink: theme.Color = .{ 0.05, 0.04, 0.08, 1.0 };
    last_clear.* = bg;

    // Top bar.
    ui.push(.{ .rect = .{ 18, 12, 924, 38 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.2 }) catch {};
    ui.textBox(34, 24, 410, 16, "PHANTASM // OPTICAL FEEDBACK MIRROR", 12, orchid, .clip, 0) catch {};
    ui.textBox(460, 25, 464, 14, "TYPE + ENTER FOR NEW LINES | BACKSPACE TO 0 | CLICK TO PULSE", 10, muted, .clip, 0) catch {};

    // Left: Optical Feedback Mirror frame (actual pixel feedback buffer blitted below).
    ui.registerCursor(18, 60, 672, 464, .text);

    // Right: Living Mirror State inspector + 4 breathing/dodging controls!
    ui.push(.{ .rect = .{ 702, 60, 240, 464 }, .radii = .{ 14, 14, 14, 14 }, .fill_rgba = panel, .border_rgba = border, .border_width = 1.4 }) catch {};
    ui.textBox(720, 80, 204, 14, "LIVING MIRROR STATE", 11, orchid, .clip, 0) catch {};

    // Cleanly sanitize newlines into " / " for single-line preview.
    var prev_buf: [64]u8 = undefined;
    var prev_len: usize = 0;
    for (g_phantasm_buf[0..g_phantasm_len]) |ch| {
        if (prev_len + 3 >= prev_buf.len) break;
        if (ch == '\n') {
            prev_buf[prev_len] = ' ';
            prev_buf[prev_len + 1] = '/';
            prev_buf[prev_len + 2] = ' ';
            prev_len += 3;
        } else {
            prev_buf[prev_len] = ch;
            prev_len += 1;
        }
    }
    const prev_str = if (prev_len == 0) "(empty - 0 chars)" else prev_buf[0..prev_len];
    ui.textBox(720, 106, 204, 18, prev_str, 13, ivory, .ellipsis, 0) catch {};

    var lbuf: [40]u8 = undefined;
    const lstr = std.fmt.bufPrint(&lbuf, "{d} / 128 CHARS (ENTER=NL)", .{g_phantasm_len}) catch "CHARS";
    ui.textBox(720, 136, 204, 14, lstr, 10, muted, .clip, 0) catch {};
    ui.textBox(720, 166, 204, 14, "10 MIRROR FX x 6 TEXT FX", 10, muted, .clip, 0) catch {};
    ui.textBox(720, 186, 204, 14, "BEZIER TTF -> LIQUID ECHO", 10, muted, .clip, 0) catch {};
    ui.textBox(720, 214, 204, 14, if (g_phantasm_freeze) "FEEDBACK: FROZEN" else "FEEDBACK: RECURSIVE", 11, orchid, .clip, 0) catch {};
    ui.textBox(720, 240, 204, 14, "CONTROLS BREATHE & DODGE", 10, muted, .clip, 0) catch {};

    // 5 interactive breathing & cursor-dodging buttons (5 Optical FX x 6 Text FX = 30 combos)!
    const fx_labels = [10][]const u8{ "MIRROR 1/10: VORTEX", "MIRROR 2/10: KALEIDO", "MIRROR 3/10: LIQUID", "MIRROR 4/10: SOLARIZE", "MIRROR 5/10: SHOCKWAVE", "MIRROR 6/10: TUNNEL", "MIRROR 7/10: PRISM", "MIRROR 8/10: MELT DRIP", "MIRROR 9/10: GLITCH", "MIRROR 10/10: STARBURST" };
    const tx_labels = [6][]const u8{ "TEXT FX: SOLID", "TEXT FX: WAVE", "TEXT FX: CHROMA", "TEXT FX: ECHO", "TEXT FX: SCATTER", "TEXT FX: EMBOSS" };
    const btn_labels = [5][]const u8{
        fx_labels[g_phantasm_fx % 10],
        tx_labels[g_phantasm_text_fx % 6],
        if (g_phantasm_chroma) "CHROMA DRIFT: ON" else "CHROMA DRIFT: OFF",
        if (g_phantasm_freeze) "UNFREEZE MIRROR" else "FREEZE MIRROR",
        "SHED SKIN",
    };
    const btn_cols = [5]theme.Color{
        .{ 0.88, 0.50, 0.98, 1.0 },
        .{ 0.44, 0.96, 0.72, 1.0 },
        .{ 0.24, 0.76, 0.96, 1.0 },
        .{ 0.96, 0.65, 0.12, 1.0 },
        .{ 1.0, 0.36, 0.50, 1.0 },
    };
    var bi: usize = 0;
    while (bi < 5) : (bi += 1) {
        const fbi: f32 = @floatFromInt(bi);
        const by = 258.0 + fbi * 52.0;
        const breathe = @sin(g_phase * 2.2 + fbi * 1.1) * 3.5;
        const dist_y = @abs(g_pointer_y - (by + 20.0));
        const dodge: f32 = if (g_pointer_x > 690.0 and dist_y < 24.0) @sin(g_phase * 6.0 + fbi) * 5.0 else 0.0;
        const bx = 716.0 + breathe + dodge;
        ui.registerCursor(710.0, by, 222.0, 42.0, .pointer);
        ui.push(.{ .rect = .{ bx, by, 210, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = btn_cols[bi] }) catch {};
        ui.textBox(bx + 14.0, by + 13.0, 182.0, 16.0, btn_labels[bi], 11, ink, .fit, 0) catch {};
    }

    cpu_raster.rasterizeWithAtlas(fb, ui.slice(), bg, g_atlas, scratch);

    // Blit 2x upscaled persistent Optical Feedback Mirror into (18, 60, 672, 464)!
    var my: usize = 0;
    while (my < PH_H) : (my += 1) {
        const sy0 = 60 + my * 2;
        const sy1 = sy0 + 1;
        if (sy1 >= h) break;
        const src_row = my * PH_W * 4;
        const dst_row0 = sy0 * @as(usize, w) * 4 + 18 * 4;
        const dst_row1 = sy1 * @as(usize, w) * 4 + 18 * 4;
        var mx: usize = 0;
        while (mx < PH_W) : (mx += 1) {
            const s_off = src_row + mx * 4;
            const r0 = g_phantasm_fb[s_off + 0];
            const g0 = g_phantasm_fb[s_off + 1];
            const b0 = g_phantasm_fb[s_off + 2];
            const dx_off = mx * 8;
            // 2x2 pixel block
            fb.pixels[dst_row0 + dx_off + 0] = r0;
            fb.pixels[dst_row0 + dx_off + 1] = g0;
            fb.pixels[dst_row0 + dx_off + 2] = b0;
            fb.pixels[dst_row0 + dx_off + 3] = 255;
            fb.pixels[dst_row0 + dx_off + 4] = r0;
            fb.pixels[dst_row0 + dx_off + 5] = g0;
            fb.pixels[dst_row0 + dx_off + 6] = b0;
            fb.pixels[dst_row0 + dx_off + 7] = 255;
            fb.pixels[dst_row1 + dx_off + 0] = r0;
            fb.pixels[dst_row1 + dx_off + 1] = g0;
            fb.pixels[dst_row1 + dx_off + 2] = b0;
            fb.pixels[dst_row1 + dx_off + 3] = 255;
            fb.pixels[dst_row1 + dx_off + 4] = r0;
            fb.pixels[dst_row1 + dx_off + 5] = g0;
            fb.pixels[dst_row1 + dx_off + 6] = b0;
            fb.pixels[dst_row1 + dx_off + 7] = 255;
        }
    }

    // If 0 chars, show crisp empty-buffer prompt directly on top of the mirror.
    if (g_phantasm_len == 0) {
        g_atlas.font_cache.renderTextClipped(fb.pixels, w, h, "0 CHARS - TYPE OR PRESS ENTER", 148.0, 276.0, 24.0, ivory, .{ 24, 66, 660, 452 });
    }
}


// ---------------------------------------------------------------------------
// 8..10. 3D GAMES — Transparent RGBA HUD Overlays for WebGL2 GPU SDF Raymarching
// ---------------------------------------------------------------------------
pub fn renderGameHud(fb: *cpu_raster.Framebuffer, ui: *kit.DrawBuilder, g_atlas: *atlas_mod.GlyphAtlas, scratch: []u8, w: u32, h: u32, g_game: *const games3d.GameSim, kind: games3d.GameKind, last_clear: *theme.Color) void {
    const clear_transparent: theme.Color = .{ 0.0, 0.0, 0.0, 0.0 };
    last_clear.* = .{ 0.08, 0.08, 0.10, 1.0 };

    switch (kind) {
        .aether_ball => {
            const marble: theme.Color = .{ 0.96, 0.94, 0.90, 0.92 };
            const terra: theme.Color = .{ 0.56, 0.17, 0.07, 1.0 };
            const ink: theme.Color = .{ 0.12, 0.10, 0.08, 1.0 };
            const p1_blue: theme.Color = .{ 0.10, 0.36, 0.78, 1.0 };

            // Top-left: clear player identity badge ("YOU: P1 BLUE").
            ui.push(.{ .rect = .{ 16, 12, 340, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = marble, .border_rgba = terra, .border_width = 1.6 }) catch {};
            ui.push(.{ .rect = .{ 28, 22, 20, 20 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = p1_blue, .border_rgba = ink, .border_width = 1.2 }) catch {};
            ui.textBox(56, 25, 290, 16, "YOU ARE: P1 (BLUE SPHERE)", 12, p1_blue, .clip, 0) catch {};

            // Top-right: 4-player live scoreboard.
            var sbuf: [64]u8 = undefined;
            const sstr = std.fmt.bufPrint(&sbuf, "P1:{d}  |  P2:{d}  |  P3:{d}  |  P4:{d}", .{ g_game.players[0].score, g_game.players[1].score, g_game.players[2].score, g_game.players[3].score }) catch "SCORE";
            ui.push(.{ .rect = .{ @as(f32, @floatFromInt(w)) - 316.0, 12, 300, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = marble, .border_rgba = terra, .border_width = 1.6 }) catch {};
            ui.textBox(@as(f32, @floatFromInt(w)) - 300.0, 25, 268, 16, sstr, 12, terra, .fit, 0) catch {};

            // Bottom bar: explicit controls legend + Turbo Slam charge bar.
            ui.push(.{ .rect = .{ 16, @as(f32, @floatFromInt(h)) - 46.0, 928, 34 }, .radii = .{ 9, 9, 9, 9 }, .fill_rgba = marble, .border_rgba = terra, .border_width = 1.4 }) catch {};
            ui.textBox(28, @as(f32, @floatFromInt(h)) - 35.0, 660, 14, "WASD/ARROWS: ROLL | SPACE/SHIFT/CLICK: TURBO SLAM | ORB (+1) & KNOCK-OFF (+1)", 10, ink, .clip, 0) catch {};
            ui.textBox(704, @as(f32, @floatFromInt(h)) - 35.0, 68, 14, "SLAM:", 10, terra, .clip, 0) catch {};
            ui.progressBar(756, @as(f32, @floatFromInt(h)) - 33.0, 172, 10, g_game.players[0].boost, p1_blue, terra) catch {};
        },
        .pixel_chase => {
            const panel: theme.Color = .{ 0.05, 0.06, 0.11, 0.90 };
            const cyan: theme.Color = .{ 0.24, 0.90, 1.0, 1.0 };
            const gold: theme.Color = .{ 1.0, 0.84, 0.24, 1.0 };
            const pink: theme.Color = .{ 1.0, 0.34, 0.68, 1.0 };
            const white: theme.Color = .{ 0.96, 0.98, 1.0, 1.0 };

            // Top-left: PIXEL CHASE badge + Power Mode indicator
            ui.push(.{ .rect = .{ 16, 12, 360, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = panel, .border_rgba = if (g_game.aux0 > 0.0) gold else cyan, .border_width = 1.6 }) catch {};
            if (g_game.aux0 > 0.0) {
                var pbuf: [48]u8 = undefined;
                const pstr = std.fmt.bufPrint(&pbuf, "POWER MODE! RAM GHOSTS ({d:.1}s)", .{g_game.aux0}) catch "POWER MODE!";
                ui.textBox(30, 25, 332, 16, pstr, 12, gold, .clip, 0) catch {};
            } else {
                ui.textBox(30, 25, 332, 16, "PIXEL CHASE 3D // NEON CITY MAZE", 12, cyan, .clip, 0) catch {};
            }

            // Top-right: Score, Pellets Left, Lives
            var sbuf: [64]u8 = undefined;
            const sstr = std.fmt.bufPrint(&sbuf, "SCORE:{d} | DOTS:{d}/25 | LIVES:{d}", .{ g_game.players[0].score, g_game.pellets_left, g_game.chase_lives }) catch "SCORE";
            ui.push(.{ .rect = .{ @as(f32, @floatFromInt(w)) - 344.0, 12, 328, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = panel, .border_rgba = pink, .border_width = 1.6 }) catch {};
            ui.textBox(@as(f32, @floatFromInt(w)) - 328.0, 25, 296, 16, sstr, 12, white, .fit, 0) catch {};

            // Bottom bar: driving controls + Nitro boost bar
            ui.push(.{ .rect = .{ 16, @as(f32, @floatFromInt(h)) - 46.0, 928, 34 }, .radii = .{ 9, 9, 9, 9 }, .fill_rgba = panel, .border_rgba = cyan, .border_width = 1.4 }) catch {};
            ui.textBox(28, @as(f32, @floatFromInt(h)) - 35.0, 660, 14, "W/S OR UP/DOWN: DRIVE | A/D OR LEFT/RIGHT: STEER | SPACE: NITRO | CORNER ORB = RAM GHOSTS", 10, white, .clip, 0) catch {};
            ui.textBox(702, @as(f32, @floatFromInt(h)) - 35.0, 68, 14, "NITRO:", 10, gold, .clip, 0) catch {};
            ui.progressBar(760, @as(f32, @floatFromInt(h)) - 33.0, 168, 10, g_game.players[0].boost, cyan, pink) catch {};
        },
        .sanctum_fps => {
            const obs: theme.Color = .{ 0.055, 0.055, 0.075, 0.88 };
            const gold: theme.Color = .{ 0.92, 0.75, 0.36, 1.0 };
            const ivory: theme.Color = .{ 0.96, 0.94, 0.88, 1.0 };
            const crimson: theme.Color = .{ 0.96, 0.24, 0.22, 1.0 };
            const hit_col: theme.Color = if (g_game.fps_hit_ttl > 0.0) gold else .{ 0.96, 0.94, 0.88, 0.92 };

            // Top-left title.
            ui.push(.{ .rect = .{ 16, 12, 340, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = obs, .border_rgba = gold, .border_width = 1.4 }) catch {};
            ui.textBox(30, 25, 312, 16, "SANCTUM ARENA // 4P BOT DEATHMATCH", 12, ivory, .clip, 0) catch {};

            // Top-right 4-player arena frag scoreboard.
            var sbuf: [72]u8 = undefined;
            const sstr = std.fmt.bufPrint(&sbuf, "YOU:{d} | VEX:{d} | KORA:{d} | NIX:{d}", .{
                g_game.fps_kills,
                g_game.players[0].score,
                g_game.players[1].score,
                g_game.players[2].score,
            }) catch "FRAGS";
            ui.push(.{ .rect = .{ @as(f32, @floatFromInt(w)) - 344.0, 12, 328, 40 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = obs, .border_rgba = gold, .border_width = 1.4 }) catch {};
            ui.textBox(@as(f32, @floatFromInt(w)) - 328.0, 25, 296, 16, sstr, 12, gold, .fit, 0) catch {};

            // Precision center FPS reticle (expands & flashes gold on bot hit!).
            const cx: f32 = @as(f32, @floatFromInt(w)) * 0.5;
            const cy: f32 = @as(f32, @floatFromInt(h)) * 0.5;
            const gap: f32 = 6.0 + g_game.fps_recoil * 7.0;
            ui.push(.{ .rect = .{ cx - gap - 9.0, cy - 1.0, 9.0, 2.0 }, .fill_rgba = hit_col }) catch {};
            ui.push(.{ .rect = .{ cx + gap, cy - 1.0, 9.0, 2.0 }, .fill_rgba = hit_col }) catch {};
            ui.push(.{ .rect = .{ cx - 1.0, cy - gap - 9.0, 2.0, 9.0 }, .fill_rgba = hit_col }) catch {};
            ui.push(.{ .rect = .{ cx - 1.0, cy + gap, 2.0, 9.0 }, .fill_rgba = hit_col }) catch {};
            ui.push(.{ .rect = .{ cx - 1.5, cy - 1.5, 3.0, 3.0 }, .fill_rgba = if (g_game.fps_hurt_ttl > 0.0) crimson else gold }) catch {};

            // Bottom bar: HP + explicit FPS controls.
            ui.push(.{ .rect = .{ 16, @as(f32, @floatFromInt(h)) - 46.0, 928, 34 }, .radii = .{ 9, 9, 9, 9 }, .fill_rgba = obs, .border_rgba = if (g_game.fps_hurt_ttl > 0.0) crimson else gold, .border_width = 1.4 }) catch {};
            ui.textBox(30, @as(f32, @floatFromInt(h)) - 35.0, 44, 14, "HP:", 11, if (g_game.fps_hp < 35.0) crimson else gold, .clip, 0) catch {};
            ui.progressBar(68, @as(f32, @floatFromInt(h)) - 33.0, 140, 10, g_game.fps_hp / 100.0, if (g_game.fps_hp < 35.0) crimson else gold, ivory) catch {};
            ui.textBox(228, @as(f32, @floatFromInt(h)) - 35.0, 704, 14, "CLICK ARENA: MOUSE LOCK | WASD: MOVE | SPACE: JUMP | LMB: FIRE | ESC: PAUSE | F: FULLSCREEN", 10, ivory, .clip, 0) catch {};
        },
    }

    if (g_game.paused) {
        const card_bg: theme.Color = .{ 0.05, 0.06, 0.09, 0.94 };
        const gold_b: theme.Color = .{ 0.92, 0.75, 0.36, 1.0 };
        const ivory_t: theme.Color = .{ 0.96, 0.96, 0.98, 1.0 };
        ui.push(.{ .rect = .{ 290, 204, 380, 108 }, .radii = .{ 12, 12, 12, 12 }, .fill_rgba = card_bg, .border_rgba = gold_b, .border_width = 2.0 }) catch {};
        ui.textBox(314, 224, 332, 24, "PAUSED", 20, gold_b, .clip, 0) catch {};
        ui.textBox(314, 258, 332, 16, "Click arena or press Resume to play", 12, ivory_t, .clip, 0) catch {};
        ui.textBox(314, 282, 332, 14, "Press F for Fullscreen | Click any tab to switch", 11, .{ 0.72, 0.78, 0.90, 1.0 }, .clip, 0) catch {};
    }

    cpu_raster.rasterizeWithAtlas(fb, ui.slice(), clear_transparent, g_atlas, scratch);
}
