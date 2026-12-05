const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const font_data = @import("font_data.zig");

const MAX_DEDUP_ATLAS_GLYPHS: usize = 256;

const AtlasGlyphDef = struct {
    u_start: u32 = 0,
    v_start: u32 = 0,
    u_end: u32 = 0,
    v_end: u32 = 0,
    has_geometry: bool = false,
    min_tx: u32 = 0,
    min_ty: u32 = 0,
    max_tx: u32 = 0,
    max_ty: u32 = 0,
};

/// Exports a Burin `Instance` draw list into a self-contained, scalable SVG document.
/// Self-describing `.glyph` instances (carrying packed Unicode codepoints in `Instance.flags`)
/// within the bundled printable ASCII range (`0x20..0x7E`) render as deduplicated quadratic Bezier
/// `<defs>` outlines with zero `GlyphAtlas` dependency, falling back to `<rect data-kind="glyph">`
/// outside that range; callers requiring full R8 atlas coverage can call `writeSvgWithAtlas`.
pub fn writeSvg(
    writer: anytype,
    width: u32,
    height: u32,
    clear_color: theme.Color,
    instances: []const instance.Instance,
) !void {
    return writeSvgWithAtlas(writer, width, height, clear_color, instances, null);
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

    var atlas_defs: [MAX_DEDUP_ATLAS_GLYPHS]AtlasGlyphDef = @splat(.{});
    var atlas_def_count: usize = 0;
    var cp_defined: [font_data.GLYPH_COUNT]bool = @splat(false);

    try writer.print(
        "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 {d} {d}\" width=\"{d}\" height=\"{d}\">\n",
        .{ width, height, width, height },
    );
    try writer.writeAll("<defs>\n");
    try writer.writeAll("  <filter id=\"b-blur\" x=\"-20%\" y=\"-20%\" width=\"140%\" height=\"140%\"><feGaussianBlur stdDeviation=\"12\"/></filter>\n");
    try writer.writeAll("  <filter id=\"b-glow\" x=\"-40%\" y=\"-40%\" width=\"180%\" height=\"180%\"><feGaussianBlur stdDeviation=\"18\"/></filter>\n");

    // Pass 1: emit gradients, clip paths, and deduplicated glyph vector/coverage <defs>.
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
        if ((k == .glow or k == .glyph or k == .shard) and inst.clipEnabled()) {
            const cw = @max(0.0, inst.clip_rect[2]);
            const ch = @max(0.0, inst.clip_rect[3]);
            try writer.print(
                "  <clipPath id=\"c{d}\"><rect x=\"{d:.3}\" y=\"{d:.3}\" width=\"{d:.3}\" height=\"{d:.3}\"/></clipPath>\n",
                .{ idx, inst.clip_rect[0], inst.clip_rect[1], cw, ch },
            );
        }
        if (k == .glyph) {
            if (inst.rect[2] <= 0.0 or inst.rect[3] <= 0.0 or inst.fill_rgba[3] <= 0.001) continue;
            if (atlas_opt) |ga| {
                const uv = atlasUvRegion(inst) orelse continue;
                if (findAtlasDef(atlas_defs[0..atlas_def_count], uv.u_start, uv.v_start, uv.u_end, uv.v_end) == null and
                    atlas_def_count < MAX_DEDUP_ATLAS_GLYPHS)
                {
                    const def_id = atlas_def_count;
                    const res = try writeAtlasGlyphDef(writer, def_id, ga, uv.u_start, uv.v_start, uv.u_end, uv.v_end);
                    atlas_defs[def_id] = .{
                        .u_start = uv.u_start,
                        .v_start = uv.v_start,
                        .u_end = uv.u_end,
                        .v_end = uv.v_end,
                        .has_geometry = res.has_geometry,
                        .min_tx = res.min_tx,
                        .min_ty = res.min_ty,
                        .max_tx = res.max_tx,
                        .max_ty = res.max_ty,
                    };
                    atlas_def_count += 1;
                }
            } else {
                const cp = inst.glyphCodepoint();
                if (cp >= font_data.FIRST_CODEPOINT and cp <= font_data.LAST_CODEPOINT) {
                    const gi: usize = @intCast(cp - font_data.FIRST_CODEPOINT);
                    if (!cp_defined[gi]) {
                        cp_defined[gi] = true;
                        try writeFontDataGlyphDef(writer, gi);
                    }
                }
            }
        }
    }
    try writer.writeAll("</defs>\n");

    const bg_hex = colorHex(clear_color);
    try writer.print("<rect width=\"{d}\" height=\"{d}\" fill=\"#{s}\"/>\n", .{ width, height, bg_hex });

    // Pass 2: emit draw records referencing deduplicated <defs>.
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
                const max_r = @min(inst.rect[2], inst.rect[3]) * 0.5;
                const r0 = if (k == .image) @min(@max(0.0, inst.shadow_offset_x), max_r) else std.math.clamp(inst.radii[0], 0.0, max_r);
                const r1 = if (k == .image) r0 else std.math.clamp(inst.radii[1], 0.0, max_r);
                const r2 = if (k == .image) r0 else std.math.clamp(inst.radii[2], 0.0, max_r);
                const r3 = if (k == .image) r0 else std.math.clamp(inst.radii[3], 0.0, max_r);
                const uniform_radii = (@abs(r0 - r1) <= 0.01 and @abs(r0 - r2) <= 0.01 and @abs(r0 - r3) <= 0.01);
                const c = colorHex(inst.fill_rgba);
                const bc = colorHex(inst.border_rgba);
                const has_stroke = inst.border_width > 0.01 and inst.border_rgba[3] > 0.01;
                if (uniform_radii) {
                    if (k == .rect and inst.gradientEnabled()) {
                        try writer.print(
                            "<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"{d:.1}\" fill=\"url(#g{d})\"/>\n",
                            .{ inst.rect[0], inst.rect[1], inst.rect[2], inst.rect[3], r0, idx },
                        );
                    } else if (has_stroke) {
                        try writer.print(
                            "<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"{d:.1}\" fill=\"#{s}\" fill-opacity=\"{d:.2}\" stroke=\"#{s}\" stroke-opacity=\"{d:.2}\" stroke-width=\"{d:.1}\"/>\n",
                            .{ inst.rect[0], inst.rect[1], inst.rect[2], inst.rect[3], r0, c, inst.fill_rgba[3], bc, inst.border_rgba[3], inst.border_width },
                        );
                    } else {
                        try writer.print(
                            "<rect x=\"{d:.1}\" y=\"{d:.1}\" width=\"{d:.1}\" height=\"{d:.1}\" rx=\"{d:.1}\" fill=\"#{s}\" fill-opacity=\"{d:.2}\"/>\n",
                            .{ inst.rect[0], inst.rect[1], inst.rect[2], inst.rect[3], r0, c, inst.fill_rgba[3] },
                        );
                    }
                } else {
                    const x0 = inst.rect[0];
                    const y0 = inst.rect[1];
                    const x1 = x0 + inst.rect[2];
                    const y1 = y0 + inst.rect[3];
                    try writer.print(
                        "<path d=\"M {d:.1} {d:.1} L {d:.1} {d:.1} A {d:.1} {d:.1} 0 0 1 {d:.1} {d:.1} L {d:.1} {d:.1} A {d:.1} {d:.1} 0 0 1 {d:.1} {d:.1} L {d:.1} {d:.1} A {d:.1} {d:.1} 0 0 1 {d:.1} {d:.1} L {d:.1} {d:.1} A {d:.1} {d:.1} 0 0 1 {d:.1} {d:.1} Z\" ",
                        .{
                            x0 + r0, y0,
                            x1 - r1, y0,
                            r1,      r1,
                            x1,      y0 + r1,
                            x1,      y1 - r2,
                            r2,      r2,
                            x1 - r2, y1,
                            x0 + r3, y1,
                            r3,      r3,
                            x0,      y1 - r3,
                            x0,      y0 + r0,
                            r0,      r0,
                            x0 + r0, y0,
                        },
                    );
                    if (k == .rect and inst.gradientEnabled()) {
                        try writer.print("fill=\"url(#g{d})\"/>\n", .{idx});
                    } else if (has_stroke) {
                        try writer.print(
                            "fill=\"#{s}\" fill-opacity=\"{d:.2}\" stroke=\"#{s}\" stroke-opacity=\"{d:.2}\" stroke-width=\"{d:.1}\"/>\n",
                            .{ c, inst.fill_rgba[3], bc, inst.border_rgba[3], inst.border_width },
                        );
                    } else {
                        try writer.print(
                            "fill=\"#{s}\" fill-opacity=\"{d:.2}\"/>\n",
                            .{ c, inst.fill_rgba[3] },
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
            .bezier_glyph => {},
            .shard => {
                if (inst.fill_rgba[3] <= 0.001 and inst.border_rgba[3] <= 0.001) continue;
                const x0 = inst.rect[0];
                const y0 = inst.rect[1];
                const x1 = inst.rect[2];
                const y1 = inst.rect[3];
                const x2 = inst.radii[0];
                const y2 = inst.radii[1];
                const e0x = x1 - x0;
                const e0y = y1 - y0;
                const e2x = x0 - x2;
                const e2y = y0 - y2;
                if (@abs(e0x * e2y - e0y * e2x) <= 1e-4) continue;
                if (inst.clipEnabled()) {
                    const pad = @max(0.5, inst.border_width * 0.5) + 2.0;
                    const min_x = @min(@min(x0, x1), x2) - pad;
                    const min_y = @min(@min(y0, y1), y2) - pad;
                    const max_x = @max(@max(x0, x1), x2) + pad;
                    const max_y = @max(@max(y0, y1), y2) + pad;
                    const cx0 = @max(min_x, inst.clip_rect[0]);
                    const cy0 = @max(min_y, inst.clip_rect[1]);
                    const cx1 = @min(max_x, inst.clip_rect[0] + inst.clip_rect[2]);
                    const cy1 = @min(max_y, inst.clip_rect[1] + inst.clip_rect[3]);
                    if (cx1 <= cx0 or cy1 <= cy0) continue;
                }
                const fill_hex = colorHex(inst.fill_rgba);
                try writer.print(
                    "<polygon points=\"{d:.1},{d:.1} {d:.1},{d:.1} {d:.1},{d:.1}\" fill=\"#{s}\" fill-opacity=\"{d:.2}\"",
                    .{ x0, y0, x1, y1, x2, y2, fill_hex, inst.fill_rgba[3] },
                );
                if (inst.border_width > 0.05 and inst.border_rgba[3] > 0.001) {
                    const stroke_hex = colorHex(inst.border_rgba);
                    try writer.print(
                        " stroke=\"#{s}\" stroke-opacity=\"{d:.2}\" stroke-width=\"{d:.1}\"",
                        .{ stroke_hex, inst.border_rgba[3], inst.border_width },
                    );
                }
                if (inst.clipEnabled()) {
                    try writer.print(" clip-path=\"url(#c{d})\"", .{idx});
                }
                try writer.writeAll("/>\n");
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

                if (atlas_opt) |ga| {
                    if (atlasUvRegion(inst)) |uv| {
                        if (findAtlasDef(atlas_defs[0..atlas_def_count], uv.u_start, uv.v_start, uv.u_end, uv.v_end)) |def_id| {
                            const def = atlas_defs[def_id];
                            if (!def.has_geometry) continue;
                            const uw: f32 = @floatFromInt(uv.u_end - uv.u_start);
                            const vh: f32 = @floatFromInt(uv.v_end - uv.v_start);
                            if (inst.clipEnabled()) {
                                const bx0 = inst.rect[0] + (@as(f32, @floatFromInt(def.min_tx)) / uw) * inst.rect[2];
                                const by0 = inst.rect[1] + (@as(f32, @floatFromInt(def.min_ty)) / vh) * inst.rect[3];
                                const bx1 = inst.rect[0] + (@as(f32, @floatFromInt(def.max_tx)) / uw) * inst.rect[2];
                                const by1 = inst.rect[1] + (@as(f32, @floatFromInt(def.max_ty)) / vh) * inst.rect[3];
                                const ix0 = @max(bx0, inst.clip_rect[0]);
                                const iy0 = @max(by0, inst.clip_rect[1]);
                                const ix1 = @min(bx1, inst.clip_rect[0] + inst.clip_rect[2]);
                                const iy1 = @min(by1, inst.clip_rect[1] + inst.clip_rect[3]);
                                if (ix1 <= ix0 or iy1 <= iy0) continue;
                            }
                            const sx = inst.rect[2] / uw;
                            const sy = inst.rect[3] / vh;
                            if (inst.clipEnabled()) {
                                try writer.print(
                                    "<g clip-path=\"url(#c{d})\"><use data-kind=\"glyph\" href=\"#ga{d}\" transform=\"translate({d:.1},{d:.1}) scale({d:.3},{d:.3})\" fill=\"#{s}\" fill-opacity=\"{d:.2}\"/></g>\n",
                                    .{ idx, def_id, inst.rect[0], inst.rect[1], sx, sy, c, inst.fill_rgba[3] },
                                );
                            } else {
                                try writer.print(
                                    "<use data-kind=\"glyph\" href=\"#ga{d}\" transform=\"translate({d:.1},{d:.1}) scale({d:.3},{d:.3})\" fill=\"#{s}\" fill-opacity=\"{d:.2}\"/>\n",
                                    .{ def_id, inst.rect[0], inst.rect[1], sx, sy, c, inst.fill_rgba[3] },
                                );
                            }
                            continue;
                        }
                        _ = try writeAtlasGlyphPath(writer, inst, ga, uv.u_start, uv.v_start, uv.u_end, uv.v_end, c, if (inst.clipEnabled()) idx else null);
                        continue;
                    }
                } else {
                    const cp = inst.glyphCodepoint();
                    if (cp >= font_data.FIRST_CODEPOINT and cp <= font_data.LAST_CODEPOINT) {
                        const gi: usize = @intCast(cp - font_data.FIRST_CODEPOINT);
                        const rec = font_data.GLYPHS[gi];
                        if (rec.curve_len == 0) continue;
                        const em_span: f32 = @floatFromInt(font_data.ASCENDER - font_data.DESCENDER);
                        const x_min_em: f32 = @min(0.0, @as(f32, @floatFromInt(rec.x_min)));
                        const gx0 = inst.rect[0] + ((@as(f32, @floatFromInt(rec.x_min)) - x_min_em) / em_span) * inst.rect[3];
                        const gx1 = inst.rect[0] + ((@as(f32, @floatFromInt(rec.x_max)) - x_min_em) / em_span) * inst.rect[3];
                        const gy0 = inst.rect[1] + ((@as(f32, @floatFromInt(font_data.ASCENDER)) - @as(f32, @floatFromInt(rec.y_max))) / em_span) * inst.rect[3];
                        const gy1 = inst.rect[1] + ((@as(f32, @floatFromInt(font_data.ASCENDER)) - @as(f32, @floatFromInt(rec.y_min))) / em_span) * inst.rect[3];
                        if (inst.clipEnabled()) {
                            const ix0 = @max(gx0, inst.clip_rect[0]);
                            const iy0 = @max(gy0, inst.clip_rect[1]);
                            const ix1 = @min(gx1, inst.clip_rect[0] + inst.clip_rect[2]);
                            const iy1 = @min(gy1, inst.clip_rect[1] + inst.clip_rect[3]);
                            if (ix1 <= ix0 or iy1 <= iy0) continue;
                            try writer.print(
                                "<g clip-path=\"url(#c{d})\"><use data-kind=\"glyph\" href=\"#gc{d}\" transform=\"translate({d:.1},{d:.1}) scale({d:.2},{d:.2})\" fill=\"#{s}\" fill-opacity=\"{d:.2}\"/></g>\n",
                                .{ idx, gi, inst.rect[0], inst.rect[1], inst.rect[3], inst.rect[3], c, inst.fill_rgba[3] },
                            );
                        } else {
                            try writer.print(
                                "<use data-kind=\"glyph\" href=\"#gc{d}\" transform=\"translate({d:.1},{d:.1}) scale({d:.2},{d:.2})\" fill=\"#{s}\" fill-opacity=\"{d:.2}\"/>\n",
                                .{ gi, inst.rect[0], inst.rect[1], inst.rect[3], inst.rect[3], c, inst.fill_rgba[3] },
                            );
                        }
                        continue;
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

const UvRegion = struct {
    u_start: u32,
    v_start: u32,
    u_end: u32,
    v_end: u32,
};

fn atlasUvRegion(inst: *const instance.Instance) ?UvRegion {
    const u0_f = inst.radii[0];
    const v0_f = inst.radii[1];
    const u1_f = inst.radii[2];
    const v1_f = inst.radii[3];
    if (!std.math.isFinite(u0_f) or !std.math.isFinite(v0_f) or
        !std.math.isFinite(u1_f) or !std.math.isFinite(v1_f)) return null;
    const max_w_f: f32 = @floatFromInt(atlas_mod.ATLAS_W);
    const max_h_f: f32 = @floatFromInt(atlas_mod.ATLAS_H);
    if (!(u1_f > u0_f and v1_f > v0_f and u0_f >= 0.0 and v0_f >= 0.0)) return null;
    if (u0_f >= max_w_f or v0_f >= max_h_f) return null;
    const u_start: u32 = @intFromFloat(@floor(u0_f));
    const v_start: u32 = @intFromFloat(@floor(v0_f));
    const u_end: u32 = @intFromFloat(@ceil(@min(u1_f, max_w_f)));
    const v_end: u32 = @intFromFloat(@ceil(@min(v1_f, max_h_f)));
    if (u_end <= u_start or v_end <= v_start) return null;
    return .{ .u_start = u_start, .v_start = v_start, .u_end = u_end, .v_end = v_end };
}

fn findAtlasDef(defs: []const AtlasGlyphDef, u_start: u32, v_start: u32, u_end: u32, v_end: u32) ?usize {
    for (defs, 0..) |d, i| {
        if (d.u_start == u_start and d.v_start == v_start and d.u_end == u_end and d.v_end == v_end) return i;
    }
    return null;
}

fn writeFontDataGlyphDef(writer: anytype, glyph_idx: usize) !void {
    const rec = font_data.GLYPHS[glyph_idx];
    if (rec.curve_len == 0) return;
    const em_span: f32 = @floatFromInt(@max(@as(i32, 1), font_data.ASCENDER - font_data.DESCENDER));
    const x_origin_f: f32 = @min(0.0, @as(f32, @floatFromInt(rec.x_min)));
    const asc_f: f32 = @floatFromInt(font_data.ASCENDER);
    const curves = font_data.CURVES[rec.curve_start .. rec.curve_start + rec.curve_len];

    try writer.print("  <path id=\"gc{d}\" d=\"", .{glyph_idx});
    var have_cur = false;
    var cur_x: i16 = 0;
    var cur_y: i16 = 0;
    for (curves) |c| {
        const x0 = (@as(f32, @floatFromInt(c.x0)) - x_origin_f) / em_span;
        const y0 = (asc_f - @as(f32, @floatFromInt(c.y0))) / em_span;
        const cx = (@as(f32, @floatFromInt(c.cx)) - x_origin_f) / em_span;
        const cy = (asc_f - @as(f32, @floatFromInt(c.cy))) / em_span;
        const x1 = (@as(f32, @floatFromInt(c.x1)) - x_origin_f) / em_span;
        const y1 = (asc_f - @as(f32, @floatFromInt(c.y1))) / em_span;
        if (!have_cur or c.x0 != cur_x or c.y0 != cur_y) {
            if (have_cur) try writer.writeByte('Z');
            try writer.print("M{d:.3} {d:.3}", .{ x0, y0 });
            have_cur = true;
        }
        try writer.print("Q{d:.3} {d:.3} {d:.3} {d:.3}", .{ cx, cy, x1, y1 });
        cur_x = c.x1;
        cur_y = c.y1;
    }
    if (have_cur) try writer.writeByte('Z');
    try writer.writeAll("\"/>\n");
}

const ActiveGlyphRun = struct {
    tx0: u32 = 0,
    tx1: u32 = 0,
    ty0: u32 = 0,
    ty1: u32 = 0,
    matched: bool = false,
};

const AtlasDefResult = struct {
    has_geometry: bool = false,
    min_tx: u32 = std.math.maxInt(u32),
    min_ty: u32 = std.math.maxInt(u32),
    max_tx: u32 = 0,
    max_ty: u32 = 0,
};

fn emitTexelRun(
    writer: anytype,
    def_id: usize,
    run: ActiveGlyphRun,
    res: *AtlasDefResult,
) !void {
    if (!res.has_geometry) {
        try writer.print("  <path id=\"ga{d}\" d=\"", .{def_id});
        res.has_geometry = true;
    }
    res.min_tx = @min(res.min_tx, run.tx0);
    res.min_ty = @min(res.min_ty, run.ty0);
    res.max_tx = @max(res.max_tx, run.tx1);
    res.max_ty = @max(res.max_ty, run.ty1);
    try writer.print(
        "M{d} {d}h{d}v{d}h-{d}z",
        .{ run.tx0, run.ty0, run.tx1 - run.tx0, run.ty1 - run.ty0, run.tx1 - run.tx0 },
    );
}

fn walkAtlasGlyphRuns(
    ga: *const atlas_mod.GlyphAtlas,
    u_start: u32,
    v_start: u32,
    u_end: u32,
    v_end: u32,
    ctx: anytype,
    comptime onRun: fn (@TypeOf(ctx), ActiveGlyphRun) anyerror!void,
) !void {
    const gw_tex = u_end - u_start;
    const gh_tex = v_end - v_start;

    var active: [16]ActiveGlyphRun = @splat(.{});
    var active_len: usize = 0;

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
                    if (next_len < next_runs.len) {
                        ar.matched = true;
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
                    try onRun(ctx, .{
                        .tx0 = tx0,
                        .tx1 = tx1,
                        .ty0 = ty,
                        .ty1 = ty + 1,
                    });
                }
            }
        }

        for (active[0..active_len]) |ar| {
            if (!ar.matched) {
                try onRun(ctx, ar);
            }
        }
        active = next_runs;
        active_len = next_len;
    }

    for (active[0..active_len]) |ar| {
        try onRun(ctx, ar);
    }
}

fn writeAtlasGlyphDef(
    writer: anytype,
    def_id: usize,
    ga: *const atlas_mod.GlyphAtlas,
    u_start: u32,
    v_start: u32,
    u_end: u32,
    v_end: u32,
) !AtlasDefResult {
    var res: AtlasDefResult = .{};
    const DefCtx = struct {
        w: @TypeOf(writer),
        id: usize,
        out: *AtlasDefResult,
        fn emit(c: @This(), run: ActiveGlyphRun) anyerror!void {
            try emitTexelRun(c.w, c.id, run, c.out);
        }
    };
    try walkAtlasGlyphRuns(
        ga,
        u_start,
        v_start,
        u_end,
        v_end,
        DefCtx{ .w = writer, .id = def_id, .out = &res },
        DefCtx.emit,
    );
    if (res.has_geometry) {
        try writer.writeAll("\"/>\n");
    }
    return res;
}

fn emitClippedGlyphRun(
    writer: anytype,
    inst: *const instance.Instance,
    uw: f32,
    vh: f32,
    run: ActiveGlyphRun,
    opened: *bool,
    color_hex: [6]u8,
    clip_idx: ?usize,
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
        if (clip_idx) |cidx| {
            try writer.print(
                "<path data-kind=\"glyph\" fill=\"#{s}\" fill-opacity=\"{d:.2}\" clip-path=\"url(#c{d})\" d=\"",
                .{ color_hex, inst.fill_rgba[3], cidx },
            );
        } else {
            try writer.print(
                "<path data-kind=\"glyph\" fill=\"#{s}\" fill-opacity=\"{d:.2}\" d=\"",
                .{ color_hex, inst.fill_rgba[3] },
            );
        }
        opened.* = true;
    }
    try writer.print(
        "M{d:.3} {d:.3}h{d:.3}v{d:.3}h-{d:.3}z",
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
    clip_idx: ?usize,
) !bool {
    const uw: f32 = @floatFromInt(u_end - u_start);
    const vh: f32 = @floatFromInt(v_end - v_start);
    var opened = false;
    const PathCtx = struct {
        w: @TypeOf(writer),
        i: *const instance.Instance,
        u_w: f32,
        v_h: f32,
        open_ptr: *bool,
        hex: [6]u8,
        cidx: ?usize,
        fn emit(c: @This(), run: ActiveGlyphRun) anyerror!void {
            try emitClippedGlyphRun(c.w, c.i, c.u_w, c.v_h, run, c.open_ptr, c.hex, c.cidx);
        }
    };
    try walkAtlasGlyphRuns(
        ga,
        u_start,
        v_start,
        u_end,
        v_end,
        PathCtx{
            .w = writer,
            .i = inst,
            .u_w = uw,
            .v_h = vh,
            .open_ptr = &opened,
            .hex = color_hex,
            .cidx = clip_idx,
        },
        PathCtx.emit,
    );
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

test "svg exporter emits deduplicated Bezier glyphs standalone even after atlas teardown" {
    const gpa = std.testing.allocator;
    var insts: [8]instance.Instance = @splat(.{});
    var len: u32 = 0;
    {
        const ga = try gpa.create(atlas_mod.GlyphAtlas);
        defer gpa.destroy(ga);
        ga.* = .{};
        ga.reset();
        try ga.emitText(&insts, &len, "AOA", 12, 20, 14, theme.DARK.accent, null);
    }
    // Atlas is now destroyed; standalone writeSvg must succeed using packed codepoints in Instance.flags.
    var out_buf: [8192]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);
    try writeSvg(&w, 160, 80, theme.DARK.bg, insts[0..len]);
    const svg = w.buffered();
    // 'A' (0x41 - 0x20 = 33) and 'O' (0x4F - 0x20 = 47) are each defined once in <defs>.
    try std.testing.expect(std.mem.indexOf(u8, svg, "<path id=\"gc33\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, svg, "<path id=\"gc47\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, svg, "<use data-kind=\"glyph\" href=\"#gc33\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, svg, "<use data-kind=\"glyph\" href=\"#gc47\"") != null);
    // 'A' appears twice in "AOA" but its <path id="gc33"> definition appears only once.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, svg, "id=\"gc33\""));
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, svg, "href=\"#gc33\""));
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
    try writeSvgWithAtlas(&w_a, 160, 80, theme.DARK.bg, insts_a[0..len_a], ga);

    _ = try ga.uploadGlyphR8('A', 8, .regular, 8, 8, 8.0, &ring_bmp, 8);
    var insts_b: [2]instance.Instance = @splat(.{});
    var len_b: u32 = 0;
    try ga.emitText(&insts_b, &len_b, "A", 24, 36, 8, theme.DARK.accent, .{ 20, 30, 100, 40 });

    var buf_b: [2048]u8 = undefined;
    var w_b = std.Io.Writer.fixed(&buf_b);
    try writeSvgWithAtlas(&w_b, 160, 80, theme.DARK.bg, insts_b[0..len_b], ga);

    const svg_a = w_a.buffered();
    const svg_b = w_b.buffered();
    const ga0_a_start = std.mem.indexOf(u8, svg_a, "<path id=\"ga0\"") orelse return error.TestUnexpectedResult;
    const ga0_a_end = std.mem.indexOfPos(u8, svg_a, ga0_a_start, "/>") orelse return error.TestUnexpectedResult;
    const ga0_b_start = std.mem.indexOf(u8, svg_b, "<path id=\"ga0\"") orelse return error.TestUnexpectedResult;
    const ga0_b_end = std.mem.indexOfPos(u8, svg_b, ga0_b_start, "/>") orelse return error.TestUnexpectedResult;
    try std.testing.expect(!std.mem.eql(u8, svg_a[ga0_a_start..ga0_a_end], svg_b[ga0_b_start..ga0_b_end]));
    try std.testing.expect(std.mem.indexOf(u8, svg_a, "<g clip-path=\"url(#c0)\"><use data-kind=\"glyph\" href=\"#ga0\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, svg_a, "clip-path=\"url(#c1)\"") != null);
}

test "svg exporter skips blank clipped glyphs without fallback boxes and flushes overflowed scanline runs" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.* = .{};
    ga.reset();

    // Left half solid, right half empty; clip strictly to the empty right half.
    var half_bmp: [64]u8 = @splat(0);
    var y: usize = 0;
    while (y < 8) : (y += 1) {
        var x: usize = 0;
        while (x < 4) : (x += 1) {
            half_bmp[y * 8 + x] = 255;
        }
    }
    _ = try ga.uploadGlyphR8('B', 8, .regular, 8, 8, 8.0, &half_bmp, 8);
    var insts: [1]instance.Instance = @splat(.{});
    var len: u32 = 0;
    try ga.emitText(&insts, &len, "B", 10, 10, 8, theme.DARK.accent, .{ 14, 10, 4, 8 });
    var out_buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);
    try writeSvgWithAtlas(&w, 64, 64, theme.DARK.bg, insts[0..len], ga);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "data-kind=\"glyph\"") == null);

    // 34x3 glyph with a run at x=32..33 on row 0 and 17 1px runs on row 1.
    var wide_bmp: [34 * 3]u8 = @splat(0);
    wide_bmp[32] = 255;
    wide_bmp[33] = 255;
    var rx: usize = 0;
    while (rx < 32) : (rx += 2) {
        wide_bmp[34 + rx] = 255;
    }
    wide_bmp[34 + 32] = 255;
    wide_bmp[34 + 33] = 255;
    _ = try ga.uploadGlyphR8('C', 8, .regular, 34, 3, 34.0, &wide_bmp, 34);
    len = 0;
    try ga.emitText(&insts, &len, "C", 0, 0, 8, theme.DARK.accent, .{ 0, 0, 64, 64 });
    var w2_buf: [4096]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&w2_buf);
    try writeSvgWithAtlas(&w2, 64, 64, theme.DARK.bg, insts[0..len], ga);
    // Row 0 segment at x=32..33 must be flushed (M32 0) even when row 1 fills all 16 slots first.
    try std.testing.expect(std.mem.indexOf(u8, w2.buffered(), "M32 0") != null);
}

test "svg exporter normalizes standalone Bezier glyphs to shared em height and uniform inst.rect[3] scale" {
    const insts = [_]instance.Instance{
        .{
            .rect = .{ 12, 24, 6, 16 },
            .radii = .{ 0, 0, 0, 0 },
            .fill_rgba = .{ 1.0, 1.0, 1.0, 1.0 },
            .kind = @backingInt(instance.Kind.glyph),
            .flags = instance.Instance.packGlyphCodepoint('.'),
        },
        .{
            .rect = .{ 20, 24, 10, 16 },
            .radii = .{ 0, 0, 0, 0 },
            .fill_rgba = .{ 1.0, 1.0, 1.0, 1.0 },
            .kind = @backingInt(instance.Kind.glyph),
            .flags = instance.Instance.packGlyphCodepoint('A'),
        },
    };
    var out_buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);
    try writeSvg(&w, 64, 64, .{ 0.05, 0.06, 0.09, 1.0 }, &insts);
    const svg = w.buffered();
    // Both '.' (width 6, height 16) and 'A' (width 10, height 16) scale uniformly by inst.rect[3] = 16.00.
    try std.testing.expect(std.mem.indexOf(u8, svg, "scale(16.00,16.00)") != null);
    try std.testing.expect(std.mem.indexOf(u8, svg, "scale(6.00,16.00)") == null);
    // Period '.' top edge is well below cap height (not stretched to y=0.000).
    const gc_dot_id = "id=\"gc14\" d=\"M";
    const m_pos = std.mem.indexOf(u8, svg, gc_dot_id) orelse return error.TestUnexpectedResult;
    const coords_start = m_pos + gc_dot_id.len;
    const sp_pos = std.mem.indexOfPos(u8, svg, coords_start, " ") orelse return error.TestUnexpectedResult;
    const q_pos = std.mem.indexOfPos(u8, svg, sp_pos + 1, "Q") orelse return error.TestUnexpectedResult;
    const y0 = try std.fmt.parseFloat(f32, svg[sp_pos + 1 .. q_pos]);
    try std.testing.expect(y0 > 0.5);
}

test "svg exporter emits <path> with per-corner arcs for asymmetric radii and <rect> for uniform radii" {
    const insts = [_]instance.Instance{
        .{
            .rect = .{ 10, 20, 100, 40 },
            .radii = .{ 8, 8, 8, 8 },
            .fill_rgba = .{ 0.2, 0.4, 0.8, 1.0 },
            .kind = @backingInt(instance.Kind.rect),
        },
        .{
            .rect = .{ 10, 80, 100, 40 },
            .radii = .{ 12, 4, 0, 8 },
            .fill_rgba = .{ 0.8, 0.4, 0.2, 1.0 },
            .kind = @backingInt(instance.Kind.rect),
        },
    };
    var out_buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);
    try writeSvg(&w, 160, 160, .{ 0.05, 0.06, 0.09, 1.0 }, &insts);
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "<rect x=\"10.0\" y=\"20.0\" width=\"100.0\" height=\"40.0\" rx=\"8.0\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<path d=\"M 22.0 80.0 L 106.0 80.0 A 4.0 4.0 0 0 1 110.0 84.0") != null);
}

test "svg exporter clips shard polygons and skips degenerate collinear shards" {
    const insts = [_]instance.Instance{
        // Valid clipped shard (idx 0)
        .{
            .rect = .{ 10, 10, 50, 10 },
            .radii = .{ 30, 40, 0, 0 },
            .fill_rgba = .{ 0.2, 0.7, 0.9, 1.0 },
            .border_rgba = .{ 1.0, 1.0, 1.0, 0.8 },
            .border_width = 1.5,
            .clip_rect = .{ 0, 0, 40, 40 },
            .kind = @backingInt(instance.Kind.shard),
            .flags = instance.Instance.FLAG_CLIP_ENABLED,
        },
        // Degenerate collinear shard (idx 1) — must be skipped
        .{
            .rect = .{ 10, 10, 20, 20 },
            .radii = .{ 30, 30, 0, 0 },
            .fill_rgba = .{ 1.0, 0.0, 0.0, 1.0 },
            .kind = @backingInt(instance.Kind.shard),
        },
        // Completely clipped-out shard (idx 2) — must be skipped
        .{
            .rect = .{ 100, 100, 120, 100 },
            .radii = .{ 110, 120, 0, 0 },
            .fill_rgba = .{ 0.0, 1.0, 0.0, 1.0 },
            .clip_rect = .{ 0, 0, 40, 40 },
            .kind = @backingInt(instance.Kind.shard),
            .flags = instance.Instance.FLAG_CLIP_ENABLED,
        },
    };
    var out_buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&out_buf);
    try writeSvg(&w, 160, 160, .{ 0.05, 0.06, 0.09, 1.0 }, &insts);
    const out = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, out, "<clipPath id=\"c0\">") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<polygon points=\"10.0,10.0 50.0,10.0 30.0,40.0\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "clip-path=\"url(#c0)\"/>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "10.0,10.0 20.0,20.0 30.0,30.0") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "100.0,100.0") == null);
}
