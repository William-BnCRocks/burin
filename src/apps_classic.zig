//! Classic flagship studio apps for Burin WASM32:
//! 01. Atelier (interactive TrueType Bezier specimen, zoom to 1,200 px/em, 8x8 bands, control pts, overflow toggle)
//! 02. Apex (BTC-USD Perp OHLC candlestick chart, live crosshair, order book depth, BUY/SELL)
//! 03. Prism (interactive 8-way kaleidoscope additive light painting + swatches + symmetry/lotus/clear)
//! 04. Lumen (cinema color grading RAW vs GRADED wipe, 4 film looks, sliders, live RGB histogram, 3-scene filmstrip)
//! 05. Orbital (draggable 3D wireframe planet, harmonic Lissajous scope, 3 hardware rotary knobs)
//! 06. Pop! (Neo-Brutalist physics ball playground with gravity flip, shockwave, rainbow pop, zero-G)

const std = @import("std");
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const kit = @import("kit.zig");
const atlas_mod = @import("atlas.zig");
const cpu_raster = @import("cpu_raster.zig");
const font_data = @import("font_data.zig");

const PRISM_W: usize = 336;
const PRISM_H: usize = 200;

pub const Ball = struct {
    x: f32 = 0,
    y: f32 = 0,
    vx: f32 = 0,
    vy: f32 = 0,
    r: f32 = 16,
    col_idx: u8 = 0,
};

pub const ClassicState = struct {
    // 01. Atelier
    atelier_word: [32]u8 = @splat(0),
    atelier_len: u8 = 5,
    atelier_px: f32 = 164.0,
    atelier_show_bands: bool = true,
    atelier_show_pts: bool = true,
    atelier_overflow_fit: bool = false,

    // 02. Apex BTC-USD Perp
    apex_pos_btc: f32 = 1.25,
    apex_price: f32 = 95093.67,

    // 03. Prism Kaleidoscope
    prism_buf: [PRISM_W * PRISM_H * 4]u8 = @splat(0),
    prism_sym: u8 = 8,
    prism_col_idx: u8 = 0,
    prism_drawing: bool = false,
    prism_prev_x: f32 = 0,
    prism_prev_y: f32 = 0,

    // 04. Lumen Cinema Grading
    lumen_wipe: f32 = 0.52,
    lumen_look: u8 = 0, // 0=PORTRA, 1=NOIR, 2=VELVIA, 3=B&W
    lumen_scene: u8 = 0, // 0..2
    lumen_exposure: f32 = 0.56,
    lumen_contrast: f32 = 0.58,
    lumen_warmth: f32 = 0.62,
    lumen_vignette: f32 = 0.45,
    lumen_dragging_wipe: bool = false,

    // 05. Orbital + Synth
    orb_yaw: f32 = 0.4,
    orb_pitch: f32 = 0.28,
    orb_zoom: f32 = 1.0,
    orb_dragging: bool = false,
    orb_drag_x: f32 = 0,
    orb_drag_y: f32 = 0,
    knob_freq: f32 = 0.45,
    knob_phase: f32 = 0.62,
    knob_orbit: f32 = 0.55,

    // 06. Pop! Physics Playground
    balls: [18]Ball = @splat(.{}),
    pop_gravity: f32 = 420.0,
    pop_zero_g: bool = false,
    pop_score: u32 = 128,

    pub fn init(self: *ClassicState) void {
        const w = "Burin";
        @memcpy(self.atelier_word[0..w.len], w);
        self.atelier_len = @intCast(w.len);
        self.atelier_px = 164.0;
        self.atelier_show_bands = true;
        self.atelier_show_pts = true;
        self.atelier_overflow_fit = false;

        self.apex_pos_btc = 1.25;
        self.apex_price = 95093.67;

        self.prism_sym = 8;
        self.prism_col_idx = 0;
        self.prism_drawing = false;
        self.seedPrismLotus();

        self.lumen_wipe = 0.52;
        self.lumen_look = 0;
        self.lumen_scene = 0;
        self.lumen_exposure = 0.56;
        self.lumen_contrast = 0.58;
        self.lumen_warmth = 0.62;
        self.lumen_vignette = 0.45;
        self.lumen_dragging_wipe = false;

        self.orb_yaw = 0.4;
        self.orb_pitch = 0.28;
        self.orb_zoom = 1.0;
        self.orb_dragging = false;
        self.knob_freq = 0.45;
        self.knob_phase = 0.62;
        self.knob_orbit = 0.55;

        self.pop_gravity = 420.0;
        self.pop_zero_g = false;
        self.pop_score = 128;
        var i: usize = 0;
        while (i < self.balls.len) : (i += 1) {
            const fi: f32 = @floatFromInt(i);
            self.balls[i] = .{
                .x = 120.0 + @mod(fi * 83.0, 700.0),
                .y = 140.0 + @mod(fi * 59.0, 220.0),
                .vx = @cos(fi * 1.9) * 140.0,
                .vy = @sin(fi * 2.3) * 110.0,
                .r = 12.0 + @mod(fi * 5.0, 14.0),
                .col_idx = @intCast(i % 5),
            };
        }
    }

    pub fn clearPrism(self: *ClassicState) void {
        var i: usize = 0;
        while (i < self.prism_buf.len) : (i += 4) {
            self.prism_buf[i + 0] = 6;
            self.prism_buf[i + 1] = 5;
            self.prism_buf[i + 2] = 13;
            self.prism_buf[i + 3] = 255;
        }
    }

    pub fn seedPrismLotus(self: *ClassicState) void {
        self.clearPrism();
        const cx: f32 = @as(f32, @floatFromInt(PRISM_W)) * 0.5;
        const cy: f32 = @as(f32, @floatFromInt(PRISM_H)) * 0.5;
        var s: usize = 0;
        while (s < 72) : (s += 1) {
            const t0 = @as(f32, @floatFromInt(s)) * (std.math.pi * 2.0 / 72.0);
            const t1 = @as(f32, @floatFromInt(s + 1)) * (std.math.pi * 2.0 / 72.0);
            const r0 = 36.0 + 38.0 * @sin(t0 * 4.0);
            const r1 = 36.0 + 38.0 * @sin(t1 * 4.0);
            self.paintPrismStroke(cx + @cos(t0) * r0, cy + @sin(t0) * r0, cx + @cos(t1) * r1, cy + @sin(t1) * r1, @intCast((s / 14) % 5));
        }
    }

    pub fn paintPrismStroke(self: *ClassicState, x0: f32, y0: f32, x1: f32, y1: f32, col_idx: u8) void {
        const pal = [5][3]u32{
            .{ 24, 240, 212 },
            .{ 255, 76, 168 },
            .{ 255, 198, 48 },
            .{ 142, 108, 255 },
            .{ 68, 212, 255 },
        };
        const c = pal[col_idx % 5];
        const cx: f32 = @as(f32, @floatFromInt(PRISM_W)) * 0.5;
        const cy: f32 = @as(f32, @floatFromInt(PRISM_H)) * 0.5;
        const sym: usize = @max(1, self.prism_sym);
        const step_a = std.math.pi * 2.0 / @as(f32, @floatFromInt(sym));
        const dx0 = x0 - cx;
        const dy0 = y0 - cy;
        const dx1 = x1 - cx;
        const dy1 = y1 - cy;
        var k: usize = 0;
        while (k < sym) : (k += 1) {
            const a = @as(f32, @floatFromInt(k)) * step_a;
            const ca = @cos(a);
            const sa = @sin(a);
            const ax = cx + dx0 * ca - dy0 * sa;
            const ay = cy + dx0 * sa + dy0 * ca;
            const bx = cx + dx1 * ca - dy1 * sa;
            const by = cy + dx1 * sa + dy1 * ca;
            drawAdditiveLine(&self.prism_buf, PRISM_W, PRISM_H, ax, ay, bx, by, c[0], c[1], c[2]);
            // Mirror reflection for true kaleidoscope symmetry
            const mx0 = cx + dx0 * ca + dy0 * sa;
            const my0 = cy + dx0 * sa - dy0 * ca;
            const mx1 = cx + dx1 * ca + dy1 * sa;
            const my1 = cy + dx1 * sa - dy1 * ca;
            drawAdditiveLine(&self.prism_buf, PRISM_W, PRISM_H, mx0, my0, mx1, my1, c[0], c[1], c[2]);
        }
    }

    pub fn stepPop(self: *ClassicState, dt: f32, ptr_x: f32, ptr_y: f32, ptr_active: bool) void {
        const min_x: f32 = 34.0;
        const max_x: f32 = 926.0;
        const min_y: f32 = 104.0;
        const max_y: f32 = 434.0;
        const grav: f32 = if (self.pop_zero_g) 0.0 else self.pop_gravity;

        for (&self.balls) |*b| {
            b.vy += grav * dt;
            if (ptr_active and ptr_x >= min_x and ptr_x <= max_x and ptr_y >= min_y and ptr_y <= max_y) {
                const dx = ptr_x - b.x;
                const dy = ptr_y - b.y;
                const d2 = dx * dx + dy * dy + 120.0;
                const inv_d = 1.0 / @sqrt(d2);
                b.vx += dx * inv_d * 260.0 * dt;
                b.vy += dy * inv_d * 260.0 * dt;
            }
            b.vx *= 0.994;
            b.vy *= 0.994;
            b.x += b.vx * dt;
            b.y += b.vy * dt;
            if (b.x - b.r < min_x) {
                b.x = min_x + b.r;
                b.vx = @abs(b.vx) * 0.86;
            }
            if (b.x + b.r > max_x) {
                b.x = max_x - b.r;
                b.vx = -@abs(b.vx) * 0.86;
            }
            if (b.y - b.r < min_y) {
                b.y = min_y + b.r;
                b.vy = @abs(b.vy) * 0.86;
            }
            if (b.y + b.r > max_y) {
                b.y = max_y - b.r;
                b.vy = -@abs(b.vy) * 0.86;
            }
        }
        // Pairwise elastic ball collisions.
        var i: usize = 0;
        while (i < self.balls.len) : (i += 1) {
            var j: usize = i + 1;
            while (j < self.balls.len) : (j += 1) {
                const dx = self.balls[j].x - self.balls[i].x;
                const dy = self.balls[j].y - self.balls[i].y;
                const min_d = self.balls[i].r + self.balls[j].r;
                const d2 = dx * dx + dy * dy;
                if (d2 < min_d * min_d and d2 > 0.01) {
                    const d = @sqrt(d2);
                    const nx = dx / d;
                    const ny = dy / d;
                    const pen = (min_d - d) * 0.5;
                    self.balls[i].x -= nx * pen;
                    self.balls[i].y -= ny * pen;
                    self.balls[j].x += nx * pen;
                    self.balls[j].y += ny * pen;
                    const rvx = self.balls[j].vx - self.balls[i].vx;
                    const rvy = self.balls[j].vy - self.balls[i].vy;
                    const vn = rvx * nx + rvy * ny;
                    if (vn < 0.0) {
                        self.balls[i].vx += nx * vn * 0.92;
                        self.balls[i].vy += ny * vn * 0.92;
                        self.balls[j].vx -= nx * vn * 0.92;
                        self.balls[j].vy -= ny * vn * 0.92;
                    }
                }
            }
        }
    }
};

fn drawAdditiveLine(buf: []u8, w: usize, h: usize, x0: f32, y0: f32, x1: f32, y1: f32, r: u32, g: u32, b: u32) void {
    const wf: f32 = @floatFromInt(w);
    const hf: f32 = @floatFromInt(h);
    const dx = x1 - x0;
    const dy = y1 - y0;
    const steps: usize = @min(120, @max(1, @as(usize, @intFromFloat(@ceil(@max(@abs(dx), @abs(dy)))))));
    const inv = 1.0 / @as(f32, @floatFromInt(steps));
    var px = x0;
    var py = y0;
    var i: usize = 0;
    while (i <= steps) : (i += 1) {
        if (px >= 1.0 and px < wf - 1.0 and py >= 1.0 and py < hf - 1.0) {
            const ix: usize = @intFromFloat(px);
            const iy: usize = @intFromFloat(py);
            const off = (iy * w + ix) * 4;
            buf[off + 0] = @intCast(@min(255, @as(u32, buf[off + 0]) + (r * 3) / 4));
            buf[off + 1] = @intCast(@min(255, @as(u32, buf[off + 1]) + (g * 3) / 4));
            buf[off + 2] = @intCast(@min(255, @as(u32, buf[off + 2]) + (b * 3) / 4));
        }
        px += dx * inv;
        py += dy * inv;
    }
}

// ---------------------------------------------------------------------------
// 01. CLASSIC ATELIER — Interactive Giant Bezier Specimen (Zoom up to 1,200 px/em)
// ---------------------------------------------------------------------------
pub fn renderClassicAtelier(
    st: *const ClassicState,
    fb: *cpu_raster.Framebuffer,
    ui: *kit.DrawBuilder,
    ga: *atlas_mod.GlyphAtlas,
    scratch: []u8,
    w: u32,
    h: u32,
    out_clear: *theme.Color,
) void {
    const bg: theme.Color = .{ 0.937, 0.910, 0.855, 1.0 }; // #efe8da warm editorial paper
    const card: theme.Color = .{ 1.0, 0.992, 0.973, 1.0 };
    const ink: theme.Color = .{ 0.08, 0.07, 0.06, 1.0 };
    const muted: theme.Color = .{ 0.34, 0.30, 0.26, 1.0 };
    const rust: theme.Color = .{ 0.68, 0.14, 0.08, 1.0 };
    const border: theme.Color = .{ 0.82, 0.78, 0.72, 1.0 };
    out_clear.* = bg;

    // Top bar.
    ui.push(.{ .rect = .{ 18, 12, 924, 38 }, .radii = .{ 8, 8, 8, 8 }, .fill_rgba = card, .border_rgba = border, .border_width = 1.2 }) catch {};
    ui.textBox(32, 24, 180, 16, "ATELIER // ISSUE 01", 11, rust, .clip, 0) catch {};
    ui.textBox(220, 24, 290, 16, "Band-Indexed TrueType Beziers", 11, ink, .clip, 0) catch {};
    ui.textBox(530, 25, 396, 14, "ZERO BITMAP ATLAS | TYPE ANY WORD | SCROLL TO ZOOM", 10, muted, .clip, 0) catch {};

    // Left specimen canvas.
    ui.registerCursor(18, 60, 672, 464, .text);
    ui.push(.{ .rect = .{ 18, 60, 672, 464 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = card, .border_rgba = border, .border_width = 1.2 }) catch {};
    // Subtle 8x8 horizontal band guide lines when enabled (strictly above footer text!).
    if (st.atelier_show_bands) {
        var bi: usize = 0;
        while (bi < 8) : (bi += 1) {
            const by = 112.0 + @as(f32, @floatFromInt(bi)) * 38.0;
            ui.push(.{ .rect = .{ 30, by, 648, 1 }, .fill_rgba = .{ 0.88, 0.84, 0.78, 0.85 } }) catch {};
        }
    }
    ui.textBox(34, 444, 640, 18, "Every glyph evaluates exact quadratic Bezier winding directly on the framebuffer.", 12, ink, .clip, 0) catch {};
    ui.textBox(34, 472, 640, 16, "1,477 TrueType outlines across 95 proportional ASCII glyphs. Zero heap allocations.", 11, muted, .clip, 0) catch {};

    // Right Specimen Inspector.
    ui.push(.{ .rect = .{ 702, 60, 240, 464 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = card, .border_rgba = border, .border_width = 1.2 }) catch {};
    ui.textBox(720, 76, 204, 14, "SPECIMEN INSPECTOR", 11, rust, .clip, 0) catch {};
    ui.textBox(720, 106, 204, 14, "Optical Size", 10, muted, .clip, 0) catch {};
    var szbuf: [32]u8 = undefined;
    const szstr = std.fmt.bufPrint(&szbuf, "{d} px / em", .{@as(u32, @intFromFloat(st.atelier_px))}) catch "164 px";
    ui.textBox(720, 126, 204, 24, szstr, 18, ink, .clip, 0) catch {};

    ui.textBox(720, 160, 204, 14, "Active Word (Type)", 10, muted, .clip, 0) catch {};
    const word = if (st.atelier_len > 0) st.atelier_word[0..st.atelier_len] else "(empty)";
    ui.textBox(720, 178, 204, 18, word, 13, rust, .ellipsis, 0) catch {};

    // Interactive toggle buttons.
    ui.registerCursor(718, 212, 208, 34, .pointer);
    ui.push(.{ .rect = .{ 718, 212, 208, 34 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = if (st.atelier_show_bands) rust else muted }) catch {};
    ui.textBox(732, 223, 180, 14, if (st.atelier_show_bands) "8x8 Bezier Bands: ON" else "8x8 Bezier Bands: OFF", 11, .{ 1, 1, 1, 1 }, .clip, 0) catch {};

    ui.registerCursor(718, 256, 208, 34, .pointer);
    ui.push(.{ .rect = .{ 718, 256, 208, 34 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = if (st.atelier_show_pts) ink else muted }) catch {};
    ui.textBox(732, 267, 180, 14, if (st.atelier_show_pts) "Bezier Control Pts: ON" else "Bezier Control Pts: OFF", 11, .{ 1, 1, 1, 1 }, .clip, 0) catch {};

    // Zoom slider.
    ui.textBox(720, 306, 204, 14, "Zoom Slider (Scroll / Click)", 10, muted, .clip, 0) catch {};
    ui.registerCursor(718, 326, 208, 24, .ew_resize);
    ui.push(.{ .rect = .{ 718, 334, 208, 6 }, .radii = .{ 3, 3, 3, 3 }, .fill_rgba = border }) catch {};
    const zt = std.math.clamp((st.atelier_px - 48.0) / 1152.0, 0.0, 1.0);
    ui.push(.{ .rect = .{ 718, 334, zt * 208.0, 6 }, .radii = .{ 3, 3, 3, 3 }, .fill_rgba = rust }) catch {};
    ui.push(.{ .rect = .{ 712 + zt * 208.0, 329, 14, 16 }, .radii = .{ 7, 7, 7, 7 }, .fill_rgba = rust }) catch {};

    // Micro-scale specimens.
    ui.textBox(720, 366, 204, 14, "12px AaBbCcDdEeFf 0123", 11, ink, .clip, 0) catch {};
    ui.textBox(720, 390, 204, 18, "16px Burin Engine", 14, ink, .clip, 0) catch {};
    ui.textBox(720, 418, 204, 24, "22px TrueType", 18, rust, .clip, 0) catch {};

    // Overflow mode toggle button at bottom of inspector.
    ui.registerCursor(718, 464, 208, 36, .pointer);
    ui.push(.{ .rect = .{ 718, 464, 208, 36 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = bg, .border_rgba = border, .border_width = 1.2 }) catch {};
    ui.textBox(732, 476, 180, 14, if (st.atelier_overflow_fit) "Overflow: FIT (Click)" else "Overflow: CLIP (Click)", 11, ink, .clip, 0) catch {};

    cpu_raster.rasterizeWithAtlas(fb, ui.slice(), bg, ga, scratch);

    // Direct resolution-independent quadratic Bezier hero word inside (30, 80, 648, 340)!
    if (st.atelier_len > 0) {
        const wslice = st.atelier_word[0..st.atelier_len];
        var draw_px = st.atelier_px;
        if (st.atelier_overflow_fit) {
            const meas = atlas_mod.GlyphAtlas.measureWidth(wslice, @intFromFloat(@min(500.0, draw_px)));
            if (meas > 600.0) draw_px = @max(28.0, draw_px * (600.0 / meas));
        }
        const clip_box: [4]f32 = .{ 26.0, 70.0, 656.0, 356.0 };
        const base_y = 248.0 - draw_px * 0.45;
        // First glyph in signature vermilion rust, rest in deep ink!
        ga.font_cache.renderTextClipped(fb.pixels, w, h, wslice[0..1], 88.0, base_y, draw_px, rust, clip_box);
        if (wslice.len > 1) {
            const first_adv = @as(f32, @floatFromInt(font_data.GLYPHS[wslice[0] - font_data.FIRST_CODEPOINT].advance)) * (draw_px / @as(f32, @floatFromInt(font_data.ASCENDER - font_data.DESCENDER)));
            ga.font_cache.renderTextClipped(fb.pixels, w, h, wslice[1..], 88.0 + first_adv, base_y, draw_px, ink, clip_box);
        }
    }
}

// ---------------------------------------------------------------------------
// 02. CLASSIC APEX — BTC-USD Perp OHLC Candlesticks + Order Book + BUY/SELL
// ---------------------------------------------------------------------------
pub fn renderClassicApex(
    st: *const ClassicState,
    fb: *cpu_raster.Framebuffer,
    ui: *kit.DrawBuilder,
    ga: *atlas_mod.GlyphAtlas,
    scratch: []u8,
    phase: f32,
    ptr_x: f32,
    ptr_y: f32,
    out_clear: *theme.Color,
) void {
    const bg: theme.Color = .{ 0.016, 0.027, 0.047, 1.0 }; // #04070c
    const card: theme.Color = .{ 0.043, 0.063, 0.106, 1.0 };
    const border: theme.Color = .{ 0.12, 0.17, 0.26, 1.0 };
    const green: theme.Color = .{ 0.08, 0.88, 0.48, 1.0 };
    const red: theme.Color = .{ 0.96, 0.30, 0.42, 1.0 };
    const sky: theme.Color = .{ 0.35, 0.80, 1.0, 1.0 };
    const text_hi: theme.Color = .{ 0.92, 0.96, 1.0, 1.0 };
    const muted: theme.Color = .{ 0.56, 0.66, 0.80, 1.0 };
    const ink: theme.Color = .{ 0.03, 0.05, 0.08, 1.0 };
    out_clear.* = bg;

    // Top ticker bar.
    ui.push(.{ .rect = .{ 18, 12, 924, 38 }, .radii = .{ 8, 8, 8, 8 }, .fill_rgba = card, .border_rgba = border, .border_width = 1.2 }) catch {};
    ui.textBox(32, 24, 200, 16, "APEX // BTC-USD PERP", 12, text_hi, .clip, 0) catch {};
    var pbuf: [32]u8 = undefined;
    const pstr = std.fmt.bufPrint(&pbuf, "${d:.2}", .{st.apex_price + @sin(phase) * 14.5}) catch "$95093";
    ui.textBox(242, 23, 120, 18, pstr, 13, green, .clip, 0) catch {};
    ui.textBox(372, 25, 110, 14, "+4.82% (24H)", 10, green, .clip, 0) catch {};
    ui.textBox(498, 25, 220, 14, "VOL 28.4B | OI $9.12B", 10, muted, .clip, 0) catch {};
    var posbuf: [32]u8 = undefined;
    const posstr = std.fmt.bufPrint(&posbuf, "POS: {d:.2} BTC", .{st.apex_pos_btc}) catch "POS";
    ui.textBox(786, 24, 140, 16, posstr, 11, sky, .clip, 0) catch {};

    // Left: OHLC Candlestick chart + EMA curve + volume bars.
    ui.registerCursor(18, 60, 672, 464, .crosshair);
    ui.push(.{ .rect = .{ 18, 60, 672, 464 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = card, .border_rgba = border, .border_width = 1.2 }) catch {};
    ui.textBox(34, 72, 420, 14, "O 97002  H 97388  L 96692  C 97170  EMA9", 10, muted, .clip, 0) catch {};

    // 32 procedural deterministic candlesticks + volume histogram.
    var prev_ex: f32 = 0;
    var prev_ey: f32 = 0;
    var ci: usize = 0;
    while (ci < 32) : (ci += 1) {
        const fci: f32 = @floatFromInt(ci);
        const cx = 42.0 + fci * 18.8;
        const v0 = 0.5 + 0.28 * @sin(fci * 0.28 + phase * 0.15) + 0.12 * @cos(fci * 0.65);
        const v1 = 0.5 + 0.28 * @sin((fci + 1.0) * 0.28 + phase * 0.15) + 0.12 * @cos((fci + 1.0) * 0.65);
        const up = v1 >= v0;
        const col = if (up) green else red;
        const y_top = 112.0 + (1.0 - @max(v0, v1)) * 270.0;
        const y_bot = 112.0 + (1.0 - @min(v0, v1)) * 270.0;
        const body_h = @max(5.0, y_bot - y_top);
        // Wick
        ui.push(.{ .rect = .{ cx + 4.0, y_top - 14.0, 2.0, body_h + 28.0 }, .fill_rgba = col }) catch {};
        // Body
        ui.push(.{ .rect = .{ cx, y_top, 10.0, body_h }, .radii = .{ 2, 2, 2, 2 }, .fill_rgba = col }) catch {};
        // Volume bar
        const vh = 14.0 + 46.0 * @abs(@sin(fci * 1.3 + 0.5));
        ui.push(.{ .rect = .{ cx, 508.0 - vh, 10.0, vh }, .fill_rgba = .{ col[0], col[1], col[2], 0.40 } }) catch {};
        // EMA9 line
        const ey = (y_top + y_bot) * 0.5 + 6.0;
        if (ci > 0) {
            ui.push(.{ .rect = .{ prev_ex, prev_ey, cx + 5.0, ey }, .fill_rgba = sky, .border_width = 1.6, .kind = @backingInt(instance.Kind.segment) }) catch {};
        }
        prev_ex = cx + 5.0;
        prev_ey = ey;
    }

    // Live interactive crosshair inside chart (kept strictly inside chart area, never over price labels).
    if (ptr_x > 36.0 and ptr_x < 640.0 and ptr_y > 96.0 and ptr_y < 490.0) {
        ui.push(.{ .rect = .{ ptr_x, 94.0, 1.0, 412.0 }, .fill_rgba = .{ 1, 1, 1, 0.25 } }) catch {};
        ui.push(.{ .rect = .{ 30.0, ptr_y, 648.0, 1.0 }, .fill_rgba = .{ 1, 1, 1, 0.25 } }) catch {};
    }

    // Right: Order Book Depth + BUY / SELL market buttons.
    ui.push(.{ .rect = .{ 702, 60, 240, 464 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = card, .border_rgba = border, .border_width = 1.2 }) catch {};
    ui.textBox(718, 76, 208, 14, "ORDER BOOK DEPTH", 11, text_hi, .clip, 0) catch {};
    ui.textBox(718, 98, 96, 12, "PRICE", 10, muted, .clip, 0) catch {};
    ui.textBox(836, 98, 90, 12, "SIZE (BTC)", 10, muted, .clip, 0) catch {};

    const asks = [5][]const u8{ "95223.2", "95204.7", "95186.2", "95167.7", "95149.2" };
    const bids = [5][]const u8{ "95075.2", "95056.7", "95038.2", "95019.7", "95001.2" };
    const szs = [5][]const u8{ "4.179", "3.658", "3.137", "2.616", "2.095" };
    var oi: usize = 0;
    while (oi < 5) : (oi += 1) {
        const ay = 120.0 + @as(f32, @floatFromInt(oi)) * 26.0;
        ui.textBox(718, ay, 96, 14, asks[oi], 11, red, .clip, 0) catch {};
        ui.textBox(846, ay, 76, 14, szs[oi], 11, text_hi, .clip, 0) catch {};
        const by = 292.0 + @as(f32, @floatFromInt(oi)) * 26.0;
        ui.textBox(718, by, 96, 14, bids[oi], 11, green, .clip, 0) catch {};
        ui.textBox(846, by, 76, 14, szs[4 - oi], 11, text_hi, .clip, 0) catch {};
    }
    ui.textBox(718, 258, 208, 16, "$95093.67   SPREAD $0.50", 12, green, .clip, 0) catch {};

    // BUY +0.25 and SELL -0.25 buttons.
    ui.registerCursor(716, 462, 102, 42, .pointer);
    ui.push(.{ .rect = .{ 716, 462, 102, 42 }, .radii = .{ 8, 8, 8, 8 }, .fill_rgba = green }) catch {};
    ui.textBox(730, 477, 78, 14, "BUY +0.25", 11, ink, .fit, 0) catch {};

    ui.registerCursor(826, 462, 102, 42, .pointer);
    ui.push(.{ .rect = .{ 826, 462, 102, 42 }, .radii = .{ 8, 8, 8, 8 }, .fill_rgba = red }) catch {};
    ui.textBox(838, 477, 78, 14, "SELL -0.25", 11, ink, .fit, 0) catch {};

    cpu_raster.rasterizeWithAtlas(fb, ui.slice(), bg, ga, scratch);
}

// ---------------------------------------------------------------------------
// 03. CLASSIC PRISM — Interactive 8-Way Kaleidoscope Light Studio
// ---------------------------------------------------------------------------
pub fn renderClassicPrism(
    st: *const ClassicState,
    fb: *cpu_raster.Framebuffer,
    ui: *kit.DrawBuilder,
    ga: *atlas_mod.GlyphAtlas,
    scratch: []u8,
    w: u32,
    h: u32,
    out_clear: *theme.Color,
) void {
    const bg: theme.Color = .{ 0.016, 0.012, 0.035, 1.0 }; // #040309
    const dock: theme.Color = .{ 0.063, 0.067, 0.114, 1.0 };
    const border: theme.Color = .{ 0.173, 0.196, 0.314, 1.0 };
    const mint: theme.Color = .{ 0.18, 0.96, 0.84, 1.0 };
    const muted: theme.Color = .{ 0.64, 0.70, 0.82, 1.0 };
    const text_hi: theme.Color = .{ 0.95, 0.97, 1.0, 1.0 };
    out_clear.* = bg;

    ui.textBox(24, 18, 360, 16, "PRISM // KALEIDOSCOPE LIGHT STUDIO", 12, mint, .clip, 0) catch {};
    ui.textBox(540, 19, 396, 14, "DRAG ANYWHERE TO PAINT SYMMETRIC ADDITIVE LIGHT", 10, muted, .clip, 0) catch {};
    ui.registerCursor(144, 48, 672, 400, .crosshair);

    // Floating bottom tool dock.
    ui.push(.{ .rect = .{ 206, 464, 548, 56 }, .radii = .{ 28, 28, 28, 28 }, .fill_rgba = dock, .border_rgba = border, .border_width = 1.4 }) catch {};
    const sw_cols = [5]theme.Color{
        .{ 0.10, 0.94, 0.82, 1.0 },
        .{ 1.0, 0.30, 0.66, 1.0 },
        .{ 1.0, 0.78, 0.20, 1.0 },
        .{ 0.56, 0.42, 1.0, 1.0 },
        .{ 0.26, 0.82, 1.0, 1.0 },
    };
    var si: usize = 0;
    while (si < 5) : (si += 1) {
        const sx = 228.0 + @as(f32, @floatFromInt(si)) * 34.0;
        ui.registerCursor(sx, 478, 26, 26, .pointer);
        ui.push(.{
            .rect = .{ sx, 478, 26, 26 },
            .radii = .{ 13, 13, 13, 13 },
            .fill_rgba = sw_cols[si],
            .border_rgba = if (si == st.prism_col_idx) .{ 1, 1, 1, 1 } else .{ 0, 0, 0, 0 },
            .border_width = if (si == st.prism_col_idx) 2.2 else 0.0,
        }) catch {};
    }

    var symbuf: [24]u8 = undefined;
    const symstr = std.fmt.bufPrint(&symbuf, "SYMMETRY: {d}X", .{st.prism_sym}) catch "SYMMETRY";
    ui.registerCursor(414, 474, 126, 36, .pointer);
    ui.push(.{ .rect = .{ 414, 474, 126, 36 }, .radii = .{ 18, 18, 18, 18 }, .fill_rgba = .{ 0.10, 0.12, 0.20, 1.0 }, .border_rgba = mint, .border_width = 1.2 }) catch {};
    ui.textBox(430, 486, 94, 14, symstr, 11, text_hi, .fit, 0) catch {};

    ui.registerCursor(552, 474, 90, 36, .pointer);
    ui.push(.{ .rect = .{ 552, 474, 90, 36 }, .radii = .{ 18, 18, 18, 18 }, .fill_rgba = .{ 0.10, 0.12, 0.20, 1.0 }, .border_rgba = border, .border_width = 1.2 }) catch {};
    ui.textBox(574, 486, 52, 14, "LOTUS", 11, text_hi, .clip, 0) catch {};

    ui.registerCursor(652, 474, 84, 36, .pointer);
    ui.push(.{ .rect = .{ 652, 474, 84, 36 }, .radii = .{ 18, 18, 18, 18 }, .fill_rgba = .{ 0.10, 0.12, 0.20, 1.0 }, .border_rgba = .{ 0.96, 0.34, 0.56, 0.8 }, .border_width = 1.2 }) catch {};
    ui.textBox(672, 486, 50, 14, "CLEAR", 11, .{ 1.0, 0.62, 0.76, 1.0 }, .clip, 0) catch {};

    cpu_raster.rasterizeWithAtlas(fb, ui.slice(), bg, ga, scratch);

    // Blit 2x upscaled kaleidoscope buffer into center canvas (144, 48, 672, 400).
    var py: usize = 0;
    while (py < PRISM_H) : (py += 1) {
        const sy0 = 48 + py * 2;
        if (sy0 + 1 >= h) break;
        const srow = py * PRISM_W * 4;
        const drow0 = sy0 * @as(usize, w) * 4 + 144 * 4;
        const drow1 = (sy0 + 1) * @as(usize, w) * 4 + 144 * 4;
        var px: usize = 0;
        while (px < PRISM_W) : (px += 1) {
            const soff = srow + px * 4;
            const r0 = st.prism_buf[soff + 0];
            const g0 = st.prism_buf[soff + 1];
            const b0 = st.prism_buf[soff + 2];
            const dx = px * 8;
            fb.pixels[drow0 + dx + 0] = r0;
            fb.pixels[drow0 + dx + 1] = g0;
            fb.pixels[drow0 + dx + 2] = b0;
            fb.pixels[drow0 + dx + 4] = r0;
            fb.pixels[drow0 + dx + 5] = g0;
            fb.pixels[drow0 + dx + 6] = b0;
            fb.pixels[drow1 + dx + 0] = r0;
            fb.pixels[drow1 + dx + 1] = g0;
            fb.pixels[drow1 + dx + 2] = b0;
            fb.pixels[drow1 + dx + 4] = r0;
            fb.pixels[drow1 + dx + 5] = g0;
            fb.pixels[drow1 + dx + 6] = b0;
        }
    }
}

// ---------------------------------------------------------------------------
// 04. CLASSIC LUMEN — Cinema Color Grading Suite (RAW vs GRADED Wipe + Histogram)
// ---------------------------------------------------------------------------
pub fn renderClassicLumen(
    st: *const ClassicState,
    fb: *cpu_raster.Framebuffer,
    ui: *kit.DrawBuilder,
    ga: *atlas_mod.GlyphAtlas,
    scratch: []u8,
    w: u32,
    h: u32,
    out_clear: *theme.Color,
) void {
    _ = h;
    const bg: theme.Color = .{ 0.051, 0.055, 0.071, 1.0 }; // #0d0e12
    const card: theme.Color = .{ 0.090, 0.098, 0.122, 1.0 };
    const border: theme.Color = .{ 0.18, 0.20, 0.26, 1.0 };
    const amber: theme.Color = .{ 0.96, 0.62, 0.06, 1.0 };
    const text_hi: theme.Color = .{ 0.95, 0.96, 0.98, 1.0 };
    const muted: theme.Color = .{ 0.62, 0.66, 0.74, 1.0 };
    const ink: theme.Color = .{ 0.05, 0.05, 0.07, 1.0 };
    out_clear.* = bg;

    ui.textBox(24, 16, 360, 16, "LUMEN // CINEMA COLOR GRADING SUITE", 12, amber, .clip, 0) catch {};
    ui.textBox(540, 17, 396, 14, "DRAG PHOTO FOR BEFORE/AFTER WIPE | LIVE RGB HISTOGRAM", 10, muted, .clip, 0) catch {};

    // Left main photo viewport border + RAW / GRADED badges.
    ui.registerCursor(20, 44, 670, 356, .ew_resize);

    // 3-scene filmstrip at bottom-left.
    var fi: usize = 0;
    while (fi < 3) : (fi += 1) {
        const fx = 20.0 + @as(f32, @floatFromInt(fi)) * 228.0;
        ui.registerCursor(fx, 414, 214, 108, .pointer);
        ui.push(.{
            .rect = .{ fx, 414, 214, 108 },
            .radii = .{ 8, 8, 8, 8 },
            .fill_rgba = if (fi == 0) .{ 0.16, 0.20, 0.30, 1.0 } else if (fi == 1) .{ 0.08, 0.20, 0.28, 1.0 } else .{ 0.18, 0.10, 0.26, 1.0 },
            .border_rgba = if (fi == st.lumen_scene) amber else border,
            .border_width = if (fi == st.lumen_scene) 2.2 else 1.2,
        }) catch {};
        const sname = if (fi == 0) "01 ALPINE DAWN" else if (fi == 1) "02 AURORA SEA" else "03 DUSK RIDGE";
        ui.textBox(fx + 14, 494, 186, 14, sname, 10, text_hi, .clip, 0) catch {};
    }

    // Right grading panel.
    ui.push(.{ .rect = .{ 704, 44, 238, 478 }, .radii = .{ 10, 10, 10, 10 }, .fill_rgba = card, .border_rgba = border, .border_width = 1.2 }) catch {};
    ui.textBox(720, 60, 206, 14, "FILM LOOK PRESETS", 11, amber, .clip, 0) catch {};
    ui.textBox(720, 80, 206, 12, "35MM RAW PIPELINE", 10, muted, .clip, 0) catch {};

    const looks = [4][]const u8{ "PORTRA", "NOIR", "VELVIA", "B&W" };
    var li: usize = 0;
    while (li < 4) : (li += 1) {
        const lx = 718.0 + @as(f32, @floatFromInt(li)) * 53.0;
        const active = (li == st.lumen_look);
        ui.registerCursor(lx, 104, 49, 28, .pointer);
        ui.push(.{ .rect = .{ lx, 104, 49, 28 }, .radii = .{ 5, 5, 5, 5 }, .fill_rgba = if (active) amber else bg, .border_rgba = border, .border_width = 1.0 }) catch {};
        ui.textBox(lx + 4, 112, 41, 12, looks[li], 9, if (active) ink else text_hi, .fit, 0) catch {};
    }

    // 4 grading sliders.
    const sl_names = [4][]const u8{ "EXPOSURE", "CONTRAST", "WARMTH", "VIGNETTE" };
    const sl_vals = [4]f32{ st.lumen_exposure, st.lumen_contrast, st.lumen_warmth, st.lumen_vignette };
    var si: usize = 0;
    while (si < 4) : (si += 1) {
        const sy = 152.0 + @as(f32, @floatFromInt(si)) * 54.0;
        ui.textBox(720, sy, 120, 12, sl_names[si], 10, muted, .clip, 0) catch {};
        var vbuf: [16]u8 = undefined;
        const vstr = std.fmt.bufPrint(&vbuf, "{d}%", .{@as(u32, @intFromFloat(sl_vals[si] * 100.0))}) catch "50%";
        ui.textBox(888, sy, 40, 12, vstr, 10, text_hi, .clip, 0) catch {};
        ui.registerCursor(720, sy + 18, 206, 20, .ew_resize);
        ui.push(.{ .rect = .{ 720, sy + 24, 206, 6 }, .radii = .{ 3, 3, 3, 3 }, .fill_rgba = border }) catch {};
        ui.push(.{ .rect = .{ 720, sy + 24, sl_vals[si] * 206.0, 6 }, .radii = .{ 3, 3, 3, 3 }, .fill_rgba = amber }) catch {};
        ui.push(.{ .rect = .{ 714 + sl_vals[si] * 206.0, sy + 20, 12, 14 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = text_hi }) catch {};
    }

    // Live RGB Histogram box.
    ui.textBox(720, 382, 200, 12, "LIVE RGB HISTOGRAM", 10, muted, .clip, 0) catch {};
    ui.push(.{ .rect = .{ 720, 402, 206, 104 }, .radii = .{ 6, 6, 6, 6 }, .fill_rgba = bg, .border_rgba = border, .border_width = 1.0 }) catch {};
    var hi: usize = 0;
    while (hi < 24) : (hi += 1) {
        const fh: f32 = @floatFromInt(hi);
        const bx = 726.0 + fh * 8.2;
        const bh = 16.0 + 72.0 * @abs(@sin(fh * 0.25 + st.lumen_warmth * 3.0)) * (0.6 + st.lumen_contrast * 0.4);
        const hcol: theme.Color = if (hi % 3 == 0) .{ 0.90, 0.30, 0.32, 0.85 } else if (hi % 3 == 1) .{ 0.26, 0.84, 0.46, 0.85 } else .{ 0.32, 0.56, 0.96, 0.85 };
        ui.push(.{ .rect = .{ bx, 502.0 - bh, 6.0, bh }, .fill_rgba = hcol }) catch {};
    }

    cpu_raster.rasterizeWithAtlas(fb, ui.slice(), bg, ga, scratch);

    // Render procedural Alpine Dawn mountain lake photograph with live RAW vs GRADED wipe!
    const px0: usize = 20;
    const py0: usize = 44;
    const pw: usize = 670;
    const ph: usize = 356;
    const wipe_x: usize = @intFromFloat(@as(f32, @floatFromInt(pw)) * st.lumen_wipe);
    var y: usize = 0;
    while (y < ph) : (y += 1) {
        const ny = @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(ph));
        const row_off = (py0 + y) * @as(usize, w) * 4;
        var x: usize = 0;
        while (x < pw) : (x += 1) {
            const nx = @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(pw));
            // Procedural sunset mountain + lake reflection.
            const sun_d = @sqrt((nx - 0.62) * (nx - 0.62) + (ny - 0.30) * (ny - 0.30));
            const ridge = 0.56 - 0.16 * @sin(nx * 5.2 + @as(f32, @floatFromInt(st.lumen_scene))) - 0.07 * @cos(nx * 12.0);
            var r: f32 = 0.20 + 0.52 * (1.0 - ny) + @exp(-sun_d * 5.0) * 0.65;
            var g: f32 = 0.28 + 0.44 * (1.0 - ny) + @exp(-sun_d * 5.0) * 0.52;
            var b: f32 = 0.50 + 0.30 * (1.0 - ny) + @exp(-sun_d * 7.0) * 0.25;
            if (ny > ridge and ny < 0.72) {
                r *= 0.36;
                g *= 0.34;
                b *= 0.44;
            } else if (ny >= 0.72) {
                // Lake reflection
                r *= 0.48;
                g *= 0.45;
                b *= 0.58;
            }

            // Apply live film look grading to the right of wipe_x!
            if (x > wipe_x) {
                const exp_m = 0.6 + st.lumen_exposure * 0.85;
                r *= exp_m;
                g *= exp_m;
                b *= exp_m;
                const ctr = 0.6 + st.lumen_contrast * 0.9;
                r = (r - 0.5) * ctr + 0.5;
                g = (g - 0.5) * ctr + 0.5;
                b = (b - 0.5) * ctr + 0.5;
                if (st.lumen_look == 0) { // PORTRA warm film
                    r += st.lumen_warmth * 0.16;
                    g += st.lumen_warmth * 0.06;
                    b -= st.lumen_warmth * 0.08;
                } else if (st.lumen_look == 1 or st.lumen_look == 3) { // NOIR / B&W
                    const lum = 0.299 * r + 0.587 * g + 0.114 * b;
                    r = lum;
                    g = lum;
                    b = lum;
                } else { // VELVIA vivid
                    r *= 1.12;
                    g *= 1.04;
                    b *= 1.16;
                }
                const vig = 1.0 - st.lumen_vignette * 0.65 * ((nx - 0.5) * (nx - 0.5) + (ny - 0.5) * (ny - 0.5));
                r *= vig;
                g *= vig;
                b *= vig;
            }
            const off = row_off + (px0 + x) * 4;
            if (x == wipe_x or x == wipe_x + 1) {
                fb.pixels[off + 0] = 245;
                fb.pixels[off + 1] = 178;
                fb.pixels[off + 2] = 48;
                fb.pixels[off + 3] = 255;
            } else {
                fb.pixels[off + 0] = @intFromFloat(std.math.clamp(r, 0.0, 1.0) * 255.0);
                fb.pixels[off + 1] = @intFromFloat(std.math.clamp(g, 0.0, 1.0) * 255.0);
                fb.pixels[off + 2] = @intFromFloat(std.math.clamp(b, 0.0, 1.0) * 255.0);
                fb.pixels[off + 3] = 255;
            }
        }
    }
}

// ---------------------------------------------------------------------------
// 05. CLASSIC ORBITAL — Draggable 3D Planet + Lissajous Scope + 3 Rotary Knobs
// ---------------------------------------------------------------------------
pub fn renderClassicOrbital(
    st: *const ClassicState,
    fb: *cpu_raster.Framebuffer,
    ui: *kit.DrawBuilder,
    ga: *atlas_mod.GlyphAtlas,
    scratch: []u8,
    phase: f32,
    out_clear: *theme.Color,
) void {
    const bg: theme.Color = .{ 0.016, 0.024, 0.063, 1.0 }; // #040610
    const card: theme.Color = .{ 0.043, 0.071, 0.141, 1.0 };
    const border: theme.Color = .{ 0.12, 0.18, 0.32, 1.0 };
    const cyan: theme.Color = .{ 0.18, 0.84, 0.96, 1.0 };
    const amber: theme.Color = .{ 0.96, 0.68, 0.22, 1.0 };
    const violet: theme.Color = .{ 0.68, 0.44, 0.98, 1.0 };
    const muted: theme.Color = .{ 0.56, 0.68, 0.84, 1.0 };
    out_clear.* = bg;

    ui.textBox(24, 16, 360, 16, "ORBITAL // 3D TELEMETRY & SYNTH COCKPIT", 12, cyan, .clip, 0) catch {};
    ui.textBox(540, 17, 396, 14, "DRAG PLANET TO ORBIT | SCROLL TO ZOOM | CLICK KNOBS", 10, muted, .clip, 0) catch {};

    // Left: Draggable 3D Wireframe Planet viewport.
    ui.registerCursor(18, 44, 574, 480, if (st.orb_dragging) .grabbing else .grab);
    ui.push(.{ .rect = .{ 18, 44, 574, 480 }, .radii = .{ 12, 12, 12, 12 }, .fill_rgba = bg, .border_rgba = border, .border_width = 1.2 }) catch {};
    const pcx: f32 = 305.0;
    const pcy: f32 = 286.0;
    const pr: f32 = 126.0 * st.orb_zoom;
    const yaw = st.orb_yaw + phase * (0.2 + st.knob_orbit * 0.5);
    var li: usize = 0;
    while (li < 6) : (li += 1) {
        const lat = (@as(f32, @floatFromInt(li)) - 2.5) * 0.42;
        const rl = pr * @cos(lat);
        const yl = pr * @sin(lat);
        var s: usize = 0;
        while (s < 18) : (s += 1) {
            const a0 = yaw + @as(f32, @floatFromInt(s)) * (std.math.pi * 2.0 / 18.0);
            const a1 = yaw + @as(f32, @floatFromInt(s + 1)) * (std.math.pi * 2.0 / 18.0);
            const x0 = pcx + rl * @cos(a0);
            const y0 = pcy + yl + rl * @sin(a0) * st.orb_pitch;
            const x1 = pcx + rl * @cos(a1);
            const y1 = pcy + yl + rl * @sin(a1) * st.orb_pitch;
            ui.push(.{ .rect = .{ x0, y0, x1, y1 }, .fill_rgba = .{ cyan[0], cyan[1], cyan[2], 0.50 }, .border_width = 1.2, .kind = @backingInt(instance.Kind.segment) }) catch {};
        }
    }
    // Inclined golden orbital ring.
    var rs: usize = 0;
    while (rs < 28) : (rs += 1) {
        const a0 = @as(f32, @floatFromInt(rs)) * (std.math.pi * 2.0 / 28.0);
        const a1 = @as(f32, @floatFromInt(rs + 1)) * (std.math.pi * 2.0 / 28.0);
        ui.push(.{
            .rect = .{ pcx + @cos(a0) * pr * 1.55, pcy + @sin(a0) * pr * 0.36, pcx + @cos(a1) * pr * 1.55, pcy + @sin(a1) * pr * 0.36 },
            .fill_rgba = .{ amber[0], amber[1], amber[2], 0.72 },
            .border_width = 1.4,
            .kind = @backingInt(instance.Kind.segment),
        }) catch {};
    }

    // Top-right: Harmonic Lissajous Scope.
    ui.push(.{ .rect = .{ 608, 44, 334, 286 }, .radii = .{ 12, 12, 12, 12 }, .fill_rgba = card, .border_rgba = border, .border_width = 1.2 }) catch {};
    ui.textBox(626, 60, 260, 14, "HARMONIC LISSAJOUS SCOPE", 11, cyan, .clip, 0) catch {};
    const lcx: f32 = 775.0;
    const lcy: f32 = 198.0;
    const fx = 2.0 + @floor(st.knob_freq * 4.0);
    const fy = 3.0;
    var ls: usize = 0;
    while (ls < 64) : (ls += 1) {
        const t0 = @as(f32, @floatFromInt(ls)) * (std.math.pi * 2.0 / 64.0);
        const t1 = @as(f32, @floatFromInt(ls + 1)) * (std.math.pi * 2.0 / 64.0);
        const x0 = lcx + @sin(t0 * fx + st.knob_phase * 6.28 + phase * 0.5) * 114.0;
        const y0 = lcy + @sin(t0 * fy) * 94.0;
        const x1 = lcx + @sin(t1 * fx + st.knob_phase * 6.28 + phase * 0.5) * 114.0;
        const y1 = lcy + @sin(t1 * fy) * 94.0;
        ui.push(.{ .rect = .{ x0, y0, x1, y1 }, .fill_rgba = .{ cyan[0], cyan[1], cyan[2], 0.78 }, .border_width = 1.4, .kind = @backingInt(instance.Kind.segment) }) catch {};
    }

    // Bottom-right: 3 Hardware Rotary Knobs (FREQ, PHASE, ORBIT).
    ui.push(.{ .rect = .{ 608, 344, 334, 180 }, .radii = .{ 12, 12, 12, 12 }, .fill_rgba = card, .border_rgba = border, .border_width = 1.2 }) catch {};
    ui.textBox(626, 360, 280, 14, "HARDWARE SYNTH CONTROLS (CLICK)", 11, muted, .clip, 0) catch {};
    const kvals = [3]f32{ st.knob_freq, st.knob_phase, st.knob_orbit };
    const kcols = [3]theme.Color{ cyan, amber, violet };
    const klbls = [3][]const u8{ "FREQ", "PHASE", "ORBIT" };
    var ki: usize = 0;
    while (ki < 3) : (ki += 1) {
        const kx = 668.0 + @as(f32, @floatFromInt(ki)) * 106.0;
        const ky: f32 = 434.0;
        ui.registerCursor(kx - 36, ky - 36, 72, 72, .pointer);
        ui.radialGauge(kx, ky, 30.0, 5.0, kvals[ki], kcols[ki]) catch {};
        const ka = -std.math.pi * 0.5 + kvals[ki] * std.math.pi * 1.8;
        ui.push(.{ .rect = .{ kx, ky, kx + @cos(ka) * 20.0, ky + @sin(ka) * 20.0 }, .fill_rgba = kcols[ki], .border_width = 2.0, .kind = @backingInt(instance.Kind.segment) }) catch {};
        ui.textBox(kx - 24, 488, 56, 14, klbls[ki], 11, muted, .clip, 0) catch {};
    }

    cpu_raster.rasterizeWithAtlas(fb, ui.slice(), bg, ga, scratch);
}

// ---------------------------------------------------------------------------
// 06. CLASSIC POP! — Neo-Brutalist Physics Playground
// ---------------------------------------------------------------------------
pub fn renderClassicPop(
    st: *const ClassicState,
    fb: *cpu_raster.Framebuffer,
    ui: *kit.DrawBuilder,
    ga: *atlas_mod.GlyphAtlas,
    scratch: []u8,
    out_clear: *theme.Color,
) void {
    const yellow: theme.Color = .{ 0.96, 0.86, 0.0, 1.0 }; // #f5dc00
    const paper: theme.Color = .{ 1.0, 0.992, 0.96, 1.0 };
    const ink: theme.Color = .{ 0.067, 0.067, 0.067, 1.0 };
    const white: theme.Color = .{ 1.0, 1.0, 1.0, 1.0 };
    const pink: theme.Color = .{ 0.96, 0.24, 0.58, 1.0 };
    const blue: theme.Color = .{ 0.16, 0.44, 0.92, 1.0 };
    const mint: theme.Color = .{ 0.08, 0.78, 0.52, 1.0 };
    const orange: theme.Color = .{ 0.96, 0.56, 0.08, 1.0 };
    out_clear.* = yellow;

    // Header bar.
    ui.hardShadowCard(22, 16, 916, 46, 6, paper, ink, ink, 5, 5, 2.8) catch {};
    ui.textBox(42, 32, 480, 18, "POP! // NEO-BRUTALIST PHYSICS PLAYGROUND", 14, ink, .clip, 0) catch {};
    var sbuf: [24]u8 = undefined;
    const sstr = std.fmt.bufPrint(&sbuf, "SCORE: {d}", .{st.pop_score}) catch "SCORE";
    ui.hardShadowCard(782, 23, 140, 32, 6, pink, ink, ink, 3, 3, 2.2) catch {};
    ui.textBox(798, 33, 112, 14, sstr, 12, ink, .fit, 0) catch {};

    // Physics ball arena.
    ui.registerCursor(22, 76, 916, 368, .crosshair);
    ui.hardShadowCard(22, 76, 916, 368, 8, paper, ink, ink, 6, 6, 2.8) catch {};
    ui.textBox(40, 88, 520, 14, "CLICK OR HOLD INSIDE ARENA TO MAGNET / BLAST BALLS!", 11, ink, .clip, 0) catch {};

    const bcols = [5]theme.Color{ pink, blue, mint, orange, .{ 0.56, 0.34, 0.96, 1.0 } };
    for (st.balls) |b| {
        const d = b.r * 2.0;
        ui.push(.{ .rect = .{ b.x - b.r + 3.0, b.y - b.r + 3.0, d, d }, .radii = .{ b.r, b.r, b.r, b.r }, .fill_rgba = ink }) catch {};
        ui.push(.{ .rect = .{ b.x - b.r, b.y - b.r, d, d }, .radii = .{ b.r, b.r, b.r, b.r }, .fill_rgba = bcols[b.col_idx % 5], .border_rgba = ink, .border_width = 2.4 }) catch {};
    }

    // 4 bold Neo-Brutalist action buttons at bottom!
    const btns = [4][]const u8{ "GRAVITY FLIP", "SHOCKWAVE!", "RAINBOW POP", if (st.pop_zero_g) "ZERO-G: ON" else "ZERO-G MODE" };
    const fills = [4]theme.Color{ pink, blue, mint, orange };
    const tcols = [4]theme.Color{ ink, white, ink, ink };
    var bi: usize = 0;
    while (bi < 4) : (bi += 1) {
        const bx = 22.0 + @as(f32, @floatFromInt(bi)) * 234.0;
        ui.registerCursor(bx, 464, 214, 52, .pointer);
        ui.hardShadowCard(bx, 464, 214, 52, 8, fills[bi], ink, ink, 5, 5, 2.8) catch {};
        ui.textBox(bx + 20, 483, 174, 16, btns[bi], 13, tcols[bi], .fit, 0) catch {};
    }

    cpu_raster.rasterizeWithAtlas(fb, ui.slice(), yellow, ga, scratch);
}
