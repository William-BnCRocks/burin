const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");

/// Exports a Burin `Instance` draw list into a self-contained, scalable SVG document.
/// Useful for lightweight repo previews, vector inspection, and headless CI diffs.
pub fn writeSvg(
    writer: anytype,
    width: u32,
    height: u32,
    clear_color: theme.Color,
    instances: []const instance.Instance,
) !void {
    return writeSvgWithAtlas(writer, width, height, clear_color, instances, atlas_mod.last_active_atlas);
}

pub fn writeSvgWithAtlas(
    writer: anytype,
    width: u32,
    height: u32,
    clear_color: theme.Color,
    instances: []const instance.Instance,
    atlas_opt: ?*const atlas_mod.GlyphAtlas,
) !void {
    assert(width > 0 and height > 0);
    theme.assertValidColor(clear_color);

    try writer.print(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {d} {d}\" width=\"{d}\" height=\"{d}\">\n",
        .{ width, height, width, height },
    );
    try writer.writeAll("<defs>\n");
    try writer.writeAll("  <filter id=\"b-blur\" x=\"-20%\" y=\"-20%\" width=\"140%\" height=\"140%\"><feGaussianBlur stdDeviation=\"12\"/></filter>\n");
    try writer.writeAll("  <filter id=\"b-glow\" x=\"-40%\" y=\"-40%\" width=\"180%\" height=\"180%\"><feGaussianBlur stdDeviation=\"18\"/></filter>\n");

    for (instances, 0..) |*inst, idx| {
        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
        if (k == .rect and inst.gradientEnabled()) {
            const c0 = colorHex(inst.fill_rgba);
            const c1 = colorHex(inst.border_rgba);
            try writer.print(
                "  <linearGradient id=\"g{d}\" x1=\"0%\" y1=\"0%\" x2=\"100%\" y2=\"100%\"><stop offset=\"0%\" stop-color=\"#{s}\" stop-opacity=\"{d:.2}\"/><stop offset=\"100%\" stop-color=\"#{s}\" stop-opacity=\"{d:.2}\"/></linearGradient>\n",
                .{ idx, c0, inst.fill_rgba[3], c1, inst.border_rgba[3] },
            );
        }
        if (k == .glow and inst.clipEnabled()) {
            const cw = @max(0.0, inst.clip_rect[2]);
            const ch = @max(0.0, inst.clip_rect[3]);
            try writer.print(
                "  <clipPath id=\"c{d}\"><rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\"/></clipPath>\n",
                .{ idx, inst.clip_rect[0], inst.clip_rect[1], cw, ch },
            );
        }
    }
    try writer.writeAll("</defs>\n");

    const bg_hex = colorHex(clear_color);
    try writer.print("<rect width=\"{d}\" height=\"{d}\" fill=\"#{s}\"/>\n", .{ width, height, bg_hex });

    for (instances, 0..) |*inst, idx| {
        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
        switch (k) {
            .glow => {
                if (inst.rect[2] <= 0.0 or inst.rect[3] <= 0.0 or inst.fill_rgba[3] <= 0.001) continue;
                if (inst.clipEnabled()) {
                    const cx0 = @max(inst.rect[0], inst.clip_rect[0]);
                    const cy0 = @max(inst.rect[1], inst.clip_rect[1]);
                    const cx1 = @min(inst.rect[0] + inst.rect[2], inst.clip_rect[0] + inst.clip_rect[2]);
                    const cy1 = @min(inst.rect[1] + inst.rect[3], inst.clip_rect[1] + inst.clip_rect[3]);
                    if (cx1 <= cx0 or cy1 <= cy0) continue;
                }
                const cx = inst.rect[0] + inst.rect[2] * 0.5;
                const cy = inst.rect[1] + inst.rect[3] * 0.5;
                const rx = inst.rect[2] * 0.35;
                const ry = inst.rect[3] * 0.35;
                const c = colorHex(inst.fill_rgba);
                if (inst.clipEnabled()) {
                    try writer.print(
                        "<ellipse cx=\"{d:.1}\" cy=\"{d:.1}\" rx=\"{d:.1}\" ry=\"{d:.1}\" fill=\"#{s}\" fill-opacity=\"{d:.2}\" filter=\"url(#b-glow)\" clip-path=\"url(#c{d})\"/>\n",
                        .{ cx, cy, rx, ry, c, inst.fill_rgba[3] * 0.65, idx },
                    );
                } else {
                    try writer.print(
                        "<ellipse cx=\"{d:.1}\" cy=\"{d:.1}\" rx=\"{d:.1}\" ry=\"{d:.1}\" fill=\"#{s}\" fill-opacity=\"{d:.2}\" filter=\"url(#b-glow)\"/>\n",
                        .{ cx, cy, rx, ry, c, inst.fill_rgba[3] * 0.65 },
                    );
                }
            },
            .rect, .backdrop_blur, .image => {
                if (inst.rect[2] <= 0.0 or inst.rect[3] <= 0.0) continue;
                const rad_src = if (k == .image) @max(0.0, inst.shadow_offset_x) else inst.radii[0];
                const r = @min(rad_src, @min(inst.rect[2], inst.rect[3]) * 0.5);
                const c = colorHex(inst.fill_rgba);
                const bc = colorHex(inst.border_rgba);
                if (k == .rect and inst.gradientEnabled()) {
                    try writer.print(
                        "<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"{d:.1}\" fill=\"url(#g{d})\"/>\n",
                        .{ inst.rect[0], inst.rect[1], inst.rect[2], inst.rect[3], r, idx },
                    );
                } else {
                    const has_stroke = inst.border_width > 0.01 and inst.border_rgba[3] > 0.01;
                    if (has_stroke) {
                        try writer.print(
                            "<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"{d:.1}\" fill=\"#{s}\" fill-opacity=\"{d:.2}\" stroke=\"#{s}\" stroke-opacity=\"{d:.2}\" stroke-width=\"{d:.1}\"/>\n",
                            .{ inst.rect[0], inst.rect[1], inst.rect[2], inst.rect[3], r, c, inst.fill_rgba[3], bc, inst.border_rgba[3], inst.border_width },
                        );
                    } else {
                        try writer.print(
                            "<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"{d:.1}\" fill=\"#{s}\" fill-opacity=\"{d:.2}\"/>\n",
                            .{ inst.rect[0], inst.rect[1], inst.rect[2], inst.rect[3], r, c, inst.fill_rgba[3] },
                        );
                    }
                }
            },
            .segment => {
                const c = colorHex(inst.fill_rgba);
                try writer.print(
                    "<line x1=\"{d:.1}\" y1=\"{d:.1}\" x2=\"{d:.1}\" y2=\"{d:.1}\" stroke=\"#{s}\" stroke-opacity=\"{d:.2}\" stroke-width=\"{d:.1}\" stroke-linecap=\"round\"/>\n",
                    .{ inst.rect[0], inst.rect[1], inst.rect[2], inst.rect[3], c, inst.fill_rgba[3], @max(1.0, inst.border_width) },
                );
            },
            .arc => {
                const cx = inst.rect[0];
                const cy = inst.rect[1];
                const rad = inst.rect[2];
                const thick = @max(1.0, inst.rect[3]);
                const start_a = inst.radii[0];
                const sweep = std.math.clamp(inst.radii[1], 0.0, std.math.pi * 1.999);
                const c = colorHex(inst.fill_rgba);
                if (sweep >= std.math.pi * 1.99) {
                    try writer.print(
                        "<circle cx=\"{d:.1}\" cy=\"{d:.1}\" r=\"{d:.1}\" fill=\"none\" stroke=\"#{s}\" stroke-opacity=\"{d:.2}\" stroke-width=\"{d:.1}\"/>\n",
                        .{ cx, cy, rad, c, inst.fill_rgba[3], thick },
                    );
                } else if (sweep > 0.01) {
                    const x0 = cx + @cos(start_a) * rad;
                    const y0 = cy + @sin(start_a) * rad;
                    const x1 = cx + @cos(start_a + sweep) * rad;
                    const y1 = cy + @sin(start_a + sweep) * rad;
                    const large: u8 = if (sweep > std.math.pi) 1 else 0;
                    try writer.print(
                        "<path d=\"M {d:.1} {d:.1} A {d:.1} {d:.1} 0 {d} 1 {d:.1} {d:.1}\" fill=\"none\" stroke=\"#{s}\" stroke-opacity=\"{d:.2}\" stroke-width=\"{d:.1}\" stroke-linecap=\"round\"/>\n",
                        .{ x0, y0, rad, rad, large, x1, y1, c, inst.fill_rgba[3], thick },
                    );
                }
            },
            .glyph => {
                if (inst.rect[2] <= 0.0 or inst.rect[3] <= 0.0 or inst.fill_rgba[3] <= 0.001) continue;
                var gx = inst.rect[0];
                var gy = inst.rect[1];
                var gw = inst.rect[2];
                var gh = inst.rect[3];
                if (inst.clipEnabled()) {
                    const cx0 = @max(gx, inst.clip_rect[0]);
                    const cy0 = @max(gy, inst.clip_rect[1]);
                    const cx1 = @min(gx + gw, inst.clip_rect[0] + inst.clip_rect[2]);
                    const cy1 = @min(gy + gh, inst.clip_rect[1] + inst.clip_rect[3]);
                    if (cx1 <= cx0 or cy1 <= cy0) continue;
                    gx = cx0;
                    gy = cy0;
                    gw = cx1 - cx0;
                    gh = cy1 - cy0;
                }
                const c = colorHex(inst.fill_rgba);
                const u0_f = inst.radii[0];
                const v0_f = inst.radii[1];
                const u1_f = inst.radii[2];
                const v1_f = inst.radii[3];
                if (atlas_opt != null and u1_f > u0_f and v1_f > v0_f and u0_f >= 0.0 and v0_f >= 0.0) {
                    const ga = atlas_opt.?;
                    const u_start: u32 = @intFromFloat(@floor(u0_f));
                    const v_start: u32 = @intFromFloat(@floor(v0_f));
                    const u_end: u32 = @min(atlas_mod.ATLAS_W, @as(u32, @intFromFloat(@ceil(u1_f))));
                    const v_end: u32 = @min(atlas_mod.ATLAS_H, @as(u32, @intFromFloat(@ceil(v1_f))));
                    if (u_end > u_start and v_end > v_start) {
                        const emitted = try writeAtlasGlyphPath(writer, inst, ga, u_start, v_start, u_end, v_end, c);
                        if (emitted) continue;
                    }
                }
                try writer.print(
                    "<rect data-kind=\"glyph\" x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"1.2\" fill=\"#{s}\" fill-opacity=\"{d:.2}\"/>\n",
                    .{ gx, gy, gw, gh, c, inst.fill_rgba[3] * 0.85 },
                );
            },
        }
    }

    try writer.writeAll("</svg>\n");
}

const ActiveGlyphRun = struct {
    tx0: u32 = 0,
    tx1: u32 = 0,
    ty0: u32 = 0,
    ty1: u32 = 0,
    matched: bool = false,
};

fn emitClippedGlyphRun(
    writer: anytype,
    inst: *const instance.Instance,
    uw: f32,
    vh: f32,
    run: ActiveGlyphRun,
    opened: *bool,
    color_hex: [6]u8,
) !void {
    var rx0 = inst.rect[0] + (@as(f32, @floatFromInt(run.tx0)) / uw) * inst.rect[2];
    var rx1 = inst.rect[0] + (@as(f32, @floatFromInt(run.tx1)) / uw) * inst.rect[2];
    var ry0 = inst.rect[1] + (@as(f32, @floatFromInt(run.ty0)) / vh) * inst.rect[3];
    var ry1 = inst.rect[1] + (@as(f32, @floatFromInt(run.ty1)) / vh) * inst.rect[3];
    if (inst.clipEnabled()) {
        rx0 = @max(rx0, inst.clip_rect[0]);
        ry0 = @max(ry0, inst.clip_rect[1]);
        rx1 = @min(rx1, inst.clip_rect[0] + inst.clip_rect[2]);
        ry1 = @min(ry1, inst.clip_rect[1] + inst.clip_rect[3]);
    }
    if (rx1 <= rx0 or ry1 <= ry0) return;
    if (!opened.*) {
        try writer.print(
            "<path data-kind=\"glyph\" fill=\"#{s}\" fill-opacity=\"{d:.2}\" d=\"",
            .{ color_hex, inst.fill_rgba[3] },
        );
        opened.* = true;
    }
    try writer.print(
        "M{d:.1} {d:.1}h{d:.1}v{d:.1}h-{d:.1}z",
        .{ rx0, ry0, rx1 - rx0, ry1 - ry0, rx1 - rx0 },
    );
}

fn writeAtlasGlyphPath(
    writer: anytype,
    inst: *const instance.Instance,
    ga: *const atlas_mod.GlyphAtlas,
    u_start: u32,
    v_start: u32,
    u_end: u32,
    v_end: u32,
    color_hex: [6]u8,
) !bool {
    const gw_tex = u_end - u_start;
    const gh_tex = v_end - v_start;
    const uw: f32 = @floatFromInt(gw_tex);
    const vh: f32 = @floatFromInt(gh_tex);

    var active: [16]ActiveGlyphRun = @splat(.{});
    var active_len: usize = 0;
    var opened = false;

    var ty: u32 = 0;
    while (ty < gh_tex) : (ty += 1) {
        for (active[0..active_len]) |*ar| ar.matched = false;
        var next_runs: [16]ActiveGlyphRun = @splat(.{});
        var next_len: usize = 0;

        const row_base: usize = @as(usize, v_start + ty) * @as(usize, atlas_mod.ATLAS_W) + @as(usize, u_start);
        var tx: u32 = 0;
        while (tx < gw_tex) {
            while (tx < gw_tex and ga.pixels[row_base + tx] < 48) : (tx += 1) {}
            if (tx >= gw_tex) break;
            const tx0 = tx;
            while (tx < gw_tex and ga.pixels[row_base + tx] >= 48) : (tx += 1) {}
            const tx1 = tx;

            var extended = false;
            for (active[0..active_len]) |*ar| {
                if (!ar.matched and ar.tx0 == tx0 and ar.tx1 == tx1 and ar.ty1 == ty) {
                    ar.matched = true;
                    if (next_len < next_runs.len) {
                        next_runs[next_len] = .{
                            .tx0 = tx0,
                            .tx1 = tx1,
                            .ty0 = ar.ty0,
                            .ty1 = ty + 1,
                        };
                        next_len += 1;
                        extended = true;
                    }
                    break;
                }
            }
            if (!extended) {
                if (next_len < next_runs.len) {
                    next_runs[next_len] = .{
                        .tx0 = tx0,
                        .tx1 = tx1,
                        .ty0 = ty,
                        .ty1 = ty + 1,
                    };
                    next_len += 1;
                } else {
                    try emitClippedGlyphRun(writer, inst, uw, vh, .{
                        .tx0 = tx0,
                        .tx1 = tx1,
                        .ty0 = ty,
                        .ty1 = ty + 1,
                    }, &opened, color_hex);
                }
            }
        }

        for (active[0..active_len]) |ar| {
            if (!ar.matched) {
                try emitClippedGlyphRun(writer, inst, uw, vh, ar, &opened, color_hex);
            }
        }
        active = next_runs;
        active_len = next_len;
    }

    for (active[0..active_len]) |ar| {
        try emitClippedGlyphRun(writer, inst, uw, vh, ar, &opened, color_hex);
    }

    if (opened) {
        try writer.writeAll("\"/>\n");
    }
    return opened;
}

fn colorHex(c: theme.Color) [6]u8 {
    const hex_chars = "0123456789abcdef";
    const r: u8 = @intFromFloat(@round(std.math.clamp(c[0], 0.0, 1.0) * 255.0));
    const g: u8 = @intFromFloat(@round(std.math.clamp(c[1], 0.0, 1.0) * 255.0));
    const b: u8 = @intFromFloat(@round(std.math.clamp(c[2], 0.0, 1.0) * 255.0));
    return .{
        hex_chars[r >> 4], hex_chars[r & 0xF],
        hex_chars[g >> 4], hex_chars[g & 0xF],
        hex_chars[b >> 4], hex_chars[b & 0xF],
    };
}

test "svg exporter produces valid vector svg from instance list" {
    var out_buf: [2048]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&out_buf);
    const insts = [_]instance.Instance{
        .{
            .rect = .{ 10, 10, 80, 40 },
            .radii = .{ 8, 8, 8, 8 },
            .fill_rgba = theme.DARK.accent,
            .border_rgba = theme.DARK.border,
            .border_width = 1.0,
        },
    };
    try writeSvg(&fbs, 100, 60, theme.DARK.bg, &insts);
    const s = fbs.buffered();
    try std.testing.expect(std.mem.startsWith(u8, s, "<svg "));
    try std.testing.expect(std.mem.endsWith(u8, s, "</svg>\n"));
}

test "svg exporter emits distinct atlas coverage glyph paths and clips glow ellipses" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.* = .{};
    ga.reset();

    var solid_bmp: [64]u8 = @splat(255);
    var ring_bmp: [64]u8 = @splat(255);
    var y: usize = 1;
    while (y < 7) : (y += 1) {
        var x: usize = 1;
        while (x < 7) : (x += 1) {
            ring_bmp[y * 8 + x] = 0;
        }
    }

    _ = try ga.uploadGlyphR8('A', 8, .regular, 8, 8, 8.0, &solid_bmp, 8);
    var insts_a: [2]instance.Instance = @splat(.{});
    var len_a: u32 = 0;
    try ga.emitText(&insts_a, &len_a, "A", 24, 36, 8, theme.DARK.accent, .{ 20, 30, 100, 40 });
    insts_a[len_a] = .{
        .rect = .{ 10, 10, 40, 40 },
        .clip_rect = .{ 15, 15, 20, 20 },
        .fill_rgba = theme.DARK.accent,
        .kind = @backingInt(instance.Kind.glow),
        .flags = instance.Instance.FLAG_CLIP_ENABLED,
    };
    len_a += 1;

    var buf_a: [2048]u8 = undefined;
    var w_a = std.Io.Writer.fixed(&buf_a);
    try writeSvg(&w_a, 160, 80, theme.DARK.bg, insts_a[0..len_a]);

    _ = try ga.uploadGlyphR8('A', 8, .regular, 8, 8, 8.0, &ring_bmp, 8);
    var insts_b: [2]instance.Instance = @splat(.{});
    var len_b: u32 = 0;
    try ga.emitText(&insts_b, &len_b, "A", 24, 36, 8, theme.DARK.accent, .{ 20, 30, 100, 40 });

    var buf_b: [2048]u8 = undefined;
    var w_b = std.Io.Writer.fixed(&buf_b);
    try writeSvg(&w_b, 160, 80, theme.DARK.bg, insts_b[0..len_b]);

    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "<path data-kind=\"glyph\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "clip-path=\"url(#c1)\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_b.buffered(), "<path data-kind=\"glyph\"") != null);
    try std.testing.expect(!std.mem.eql(u8, w_a.buffered(), w_b.buffered()));
}
