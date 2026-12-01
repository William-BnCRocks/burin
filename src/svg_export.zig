const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");

/// Exports a Burin `Instance` draw list into a self-contained, scalable SVG document.
/// Useful for lightweight repo previews, vector inspection, and headless CI diffs.
pub fn writeSvg(
    writer: anytype,
    width: u32,
    height: u32,
    clear_color: theme.Color,
    instances: []const instance.Instance,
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
    }
    try writer.writeAll("</defs>\n");

    const bg_hex = colorHex(clear_color);
    try writer.print("<rect width=\"{d}\" height=\"{d}\" fill=\"#{s}\"/>\n", .{ width, height, bg_hex });

    for (instances, 0..) |*inst, idx| {
        const k = std.enums.fromInt(instance.Kind, inst.kind) orelse continue;
        switch (k) {
            .glow => {
                const cx = inst.rect[0] + inst.rect[2] * 0.5;
                const cy = inst.rect[1] + inst.rect[3] * 0.5;
                const rx = inst.rect[2] * 0.35;
                const ry = inst.rect[3] * 0.35;
                const c = colorHex(inst.fill_rgba);
                try writer.print(
                    "<ellipse cx=\"{d:.1}\" cy=\"{d:.1}\" rx=\"{d:.1}\" ry=\"{d:.1}\" fill=\"#{s}\" fill-opacity=\"{d:.2}\" filter=\"url(#b-glow)\"/>\n",
                    .{ cx, cy, rx, ry, c, inst.fill_rgba[3] * 0.65 },
                );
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
                try writer.print(
                    "<rect data-kind=\"glyph\" x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"1.2\" fill=\"#{s}\" fill-opacity=\"{d:.2}\"/>\n",
                    .{ gx, gy, gw, gh, c, inst.fill_rgba[3] * 0.85 },
                );
            },
        }
    }

    try writer.writeAll("</svg>\n");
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

test "svg exporter emits visible glyph geometry for atlas-rendered text instances" {
    var out_buf: [2048]u8 = undefined;
    var fbs = std.Io.Writer.fixed(&out_buf);
    const insts = [_]instance.Instance{
        .{
            .rect = .{ 24, 36, 9, 14 },
            .clip_rect = .{ 20, 30, 100, 40 },
            .fill_rgba = theme.DARK.accent,
            .kind = @backingInt(instance.Kind.glyph),
            .flags = instance.Instance.FLAG_CLIP_ENABLED,
        },
    };
    try writeSvg(&fbs, 160, 80, theme.DARK.bg, &insts);
    try std.testing.expect(std.mem.indexOf(u8, fbs.buffered(), "data-kind=\"glyph\"") != null);
}
