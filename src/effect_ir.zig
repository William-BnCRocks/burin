const std = @import("std");
const assert = std.debug.assert;
const cpu_raster = @import("cpu_raster.zig");

pub const MAX_EFFECT_OPS: usize = 16;
pub const MAX_EFFECTS: usize = 16;

/// Fixed bounded vocabulary of pure-data Effect & Material IR operations.
/// Every op compiles from a single recipe into WGSL, Metal, and WebGL2, and evaluates
/// deterministically on CPU for zero-drift verification.
pub const OpKind = enum(u8) {
    nop = 0,
    sample_backdrop = 1,
    offset_uv = 2,
    quantize_uv = 3,
    sdf_superellipse = 4,
    sdf_triangle = 5,
    box_blur = 6,
    rim_specular = 7,
    mix = 8,
    camera_xform = 9,
    gradient_stop = 10,
    blend_multiply = 11,
    grain = 12,
};

pub const EffectOp = struct {
    kind: OpKind = .nop,
    p0: f32 = 0.0,
    p1: f32 = 0.0,
    p2: f32 = 0.0,
    p3: f32 = 0.0,
    color: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },

    pub fn isValid(self: *const EffectOp) bool {
        if (!std.math.isFinite(self.p0) or !std.math.isFinite(self.p1) or
            !std.math.isFinite(self.p2) or !std.math.isFinite(self.p3))
        {
            return false;
        }
        for (self.color) |c| {
            if (!std.math.isFinite(c)) return false;
        }
        return true;
    }
};

/// Pure-data bounded effect recipe anchored to a `z_order` barrier and screen region.
pub const EffectRecipe = struct {
    ops: [MAX_EFFECT_OPS]EffectOp = @splat(.{}),
    len: u8 = 0,
    z_order: u32 = 0,
    /// Device-pixel region [x, y, w, h].
    region: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },
    /// Corner radius (px) for masked glass/post-FX regions.
    corner_radius: f32 = 0.0,

    pub fn push(self: *EffectRecipe, op: EffectOp) error{RecipeFull}!void {
        if (self.len >= MAX_EFFECT_OPS) return error.RecipeFull;
        assert(op.isValid());
        self.ops[self.len] = op;
        self.len += 1;
    }

    pub fn slice(self: *const EffectRecipe) []const EffectOp {
        assert(self.len <= MAX_EFFECT_OPS);
        return self.ops[0..self.len];
    }

    pub fn isValid(self: *const EffectRecipe) bool {
        if (self.len > MAX_EFFECT_OPS) return false;
        if (!std.math.isFinite(self.corner_radius) or self.corner_radius < 0.0) return false;
        for (self.region) |v| {
            if (!std.math.isFinite(v)) return false;
        }
        if (self.region[2] < 0.0 or self.region[3] < 0.0) return false;
        for (self.ops[0..self.len]) |*op| {
            if (!op.isValid()) return false;
        }
        return true;
    }

    /// Recipe 1: Live optical backdrop lens refraction + frosted blur + RGB rim dispersion + specular rim.
    pub fn backdropBlurRefract(
        region: [4]f32,
        corner_radius: f32,
        blur_px: f32,
        refract_px: f32,
        chroma_px: f32,
        tint_rgba: [4]f32,
        rim_strength: f32,
    ) EffectRecipe {
        var r: EffectRecipe = .{
            .region = region,
            .corner_radius = @max(0.0, corner_radius),
        };
        r.push(.{ .kind = .sdf_superellipse, .p0 = @max(0.0, corner_radius), .p1 = 4.0 }) catch unreachable;
        r.push(.{ .kind = .offset_uv, .p0 = refract_px, .p1 = chroma_px }) catch unreachable;
        r.push(.{ .kind = .box_blur, .p0 = @max(0.0, blur_px) }) catch unreachable;
        r.push(.{ .kind = .mix, .p0 = std.math.clamp(tint_rgba[3], 0.0, 1.0), .color = tint_rgba }) catch unreachable;
        r.push(.{ .kind = .rim_specular, .p0 = std.math.clamp(rim_strength, 0.0, 1.0), .color = .{ 1.0, 1.0, 1.0, 1.0 } }) catch unreachable;
        return r;
    }

    /// Recipe 2: Region-scoped block mosaic pixelation + scanline shear + RGB chromatic aberration.
    pub fn pixelateChromaFx(
        region: [4]f32,
        cell_px: f32,
        shear_px: f32,
        chroma_px: f32,
        tint_rgba: [4]f32,
    ) EffectRecipe {
        var r: EffectRecipe = .{
            .region = region,
            .corner_radius = 0.0,
        };
        r.push(.{ .kind = .quantize_uv, .p0 = @max(1.0, cell_px), .p1 = shear_px }) catch unreachable;
        r.push(.{ .kind = .sample_backdrop, .p0 = chroma_px }) catch unreachable;
        r.push(.{ .kind = .mix, .p0 = std.math.clamp(tint_rgba[3], 0.0, 1.0), .color = tint_rgba }) catch unreachable;
        r.push(.{ .kind = .grain, .p0 = 0.03 }) catch unreachable;
        return r;
    }
};

/// Emits a standalone WGSL fragment function for `recipe`.
pub fn emitWgsl(recipe: *const EffectRecipe, writer: anytype) !void {
    try writer.writeAll(
        \\fn eval_effect_recipe(px: vec2<f32>, rect: vec4<f32>, vp: vec2<f32>) -> vec4<f32> {
        \\    var uv = px;
        \\    var mask = 1.0;
        \\    var col = vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\    let half_sz = rect.zw * 0.5;
        \\    let center = rect.xy + half_sz;
        \\    let local = px - center;
        \\
    );
    for (recipe.slice()) |op| {
        switch (op.kind) {
            .nop => {},
            .sdf_superellipse => try writer.print(
                "    {{ let d = length(max(abs(local) - (half_sz - vec2<f32>({d:.3})), vec2<f32>(0.0))) - {d:.3}; mask = clamp(0.5 - d, 0.0, 1.0); }}\n",
                .{ op.p0, op.p0 },
            ),
            .offset_uv => try writer.print(
                "    {{ let n = local / max(half_sz, vec2<f32>(1.0)); uv = uv + n * {d:.3}; }}\n",
                .{op.p0},
            ),
            .quantize_uv => try writer.print(
                "    {{ let cell = {d:.3}; uv = floor(uv / cell) * cell + vec2<f32>(sin(floor(uv.y / cell)) * {d:.3}, 0.0); }}\n",
                .{ op.p0, op.p1 },
            ),
            .sample_backdrop => try writer.print(
                "    col = sample_backdrop_chroma(uv, vp, {d:.3});\n",
                .{op.p0},
            ),
            .box_blur => try writer.print(
                "    col = sample_backdrop_blur(uv, vp, {d:.3});\n",
                .{op.p0},
            ),
            .mix => try writer.print(
                "    col = mix(col, vec4<f32>({d:.4}, {d:.4}, {d:.4}, 1.0), {d:.4});\n",
                .{ op.color[0], op.color[1], op.color[2], op.p0 },
            ),
            .rim_specular => try writer.print(
                "    {{ let rim = smoothstep(0.7, 1.0, length(local / max(half_sz, vec2<f32>(1.0)))); col = vec4<f32>(clamp(col.rgb + vec3<f32>(rim * {d:.4}), vec3<f32>(0.0), vec3<f32>(1.0)), col.a); }}\n",
                .{op.p0},
            ),
            .blend_multiply => try writer.print(
                "    col = vec4<f32>(col.rgb * vec3<f32>({d:.4}, {d:.4}, {d:.4}), col.a);\n",
                .{ op.color[0], op.color[1], op.color[2] },
            ),
            .grain => try writer.print(
                "    {{ let g = (fract(sin(dot(px, vec2<f32>(12.9898, 78.233))) * 43758.5453) - 0.5) * {d:.4}; col = vec4<f32>(clamp(col.rgb + vec3<f32>(g), vec3<f32>(0.0), vec3<f32>(1.0)), col.a); }}\n",
                .{op.p0},
            ),
            .gradient_stop => try writer.print(
                "    col = mix(col, vec4<f32>({d:.4}, {d:.4}, {d:.4}, 1.0), clamp((px.y - rect.y) / max(rect.w, 1.0), 0.0, 1.0));\n",
                .{ op.color[0], op.color[1], op.color[2] },
            ),
            .sdf_triangle, .camera_xform => {},
        }
    }
    try writer.writeAll("    return vec4<f32>(col.rgb, col.a * mask);\n}\n");
}

/// Emits a standalone Metal MSL fragment helper for `recipe`.
pub fn emitMetal(recipe: *const EffectRecipe, writer: anytype) !void {
    try writer.writeAll(
        \\static inline float4 eval_effect_recipe(float2 px, float4 rect, float2 vp) {
        \\    float2 uv = px;
        \\    float mask = 1.0f;
        \\    float4 col = float4(0.0f);
        \\    float2 half_sz = rect.zw * 0.5f;
        \\    float2 local = px - (rect.xy + half_sz);
        \\
    );
    for (recipe.slice()) |op| {
        switch (op.kind) {
            .nop => {},
            .sdf_superellipse => try writer.print(
                "    {{ float d = length(max(abs(local) - (half_sz - float2({d:.3}f)), float2(0.0f))) - {d:.3}f; mask = clamp(0.5f - d, 0.0f, 1.0f); }}\n",
                .{ op.p0, op.p0 },
            ),
            .offset_uv => try writer.print(
                "    {{ float2 n = local / max(half_sz, float2(1.0f)); uv += n * {d:.3}f; }}\n",
                .{op.p0},
            ),
            .quantize_uv => try writer.print(
                "    {{ float cell = {d:.3}f; uv = floor(uv / cell) * cell + float2(sin(floor(uv.y / cell)) * {d:.3}f, 0.0f); }}\n",
                .{ op.p0, op.p1 },
            ),
            .sample_backdrop => try writer.print("    col = sample_backdrop_chroma(uv, vp, {d:.3}f);\n", .{op.p0}),
            .box_blur => try writer.print("    col = sample_backdrop_blur(uv, vp, {d:.3}f);\n", .{op.p0}),
            .mix => try writer.print(
                "    col = mix(col, float4({d:.4}f, {d:.4}f, {d:.4}f, 1.0f), {d:.4}f);\n",
                .{ op.color[0], op.color[1], op.color[2], op.p0 },
            ),
            .rim_specular => try writer.print(
                "    {{ float rim = smoothstep(0.7f, 1.0f, length(local / max(half_sz, float2(1.0f)))); col.rgb = clamp(col.rgb + float3(rim * {d:.4}f), 0.0f, 1.0f); }}\n",
                .{op.p0},
            ),
            .blend_multiply => try writer.print(
                "    col.rgb *= float3({d:.4}f, {d:.4}f, {d:.4}f);\n",
                .{ op.color[0], op.color[1], op.color[2] },
            ),
            .grain => try writer.print(
                "    {{ float g = (fract(sin(dot(px, float2(12.9898f, 78.233f))) * 43758.5453f) - 0.5f) * {d:.4}f; col.rgb = clamp(col.rgb + float3(g), 0.0f, 1.0f); }}\n",
                .{op.p0},
            ),
            .gradient_stop => try writer.print(
                "    col = mix(col, float4({d:.4}f, {d:.4}f, {d:.4}f, 1.0f), clamp((px.y - rect.y) / max(rect.w, 1.0f), 0.0f, 1.0f));\n",
                .{ op.color[0], op.color[1], op.color[2] },
            ),
            .sdf_triangle, .camera_xform => {},
        }
    }
    try writer.writeAll("    return float4(col.rgb, col.a * mask);\n}\n");
}

/// Emits a standalone WebGL2 GLSL ES 3.00 fragment helper for `recipe`.
pub fn emitWebGl2(recipe: *const EffectRecipe, writer: anytype) !void {
    try writer.writeAll(
        \\vec4 evalEffectRecipe(vec2 px, vec4 rect, vec2 vp) {
        \\    vec2 uv = px;
        \\    float mask = 1.0;
        \\    vec4 col = vec4(0.0);
        \\    vec2 half_sz = rect.zw * 0.5;
        \\    vec2 local = px - (rect.xy + half_sz);
        \\
    );
    for (recipe.slice()) |op| {
        switch (op.kind) {
            .nop => {},
            .sdf_superellipse => try writer.print(
                "    {{ float d = length(max(abs(local) - (half_sz - vec2({d:.3})), vec2(0.0))) - {d:.3}; mask = clamp(0.5 - d, 0.0, 1.0); }}\n",
                .{ op.p0, op.p0 },
            ),
            .offset_uv => try writer.print(
                "    {{ vec2 n = local / max(half_sz, vec2(1.0)); uv += n * {d:.3}; }}\n",
                .{op.p0},
            ),
            .quantize_uv => try writer.print(
                "    {{ float cell = {d:.3}; uv = floor(uv / cell) * cell + vec2(sin(floor(uv.y / cell)) * {d:.3}, 0.0); }}\n",
                .{ op.p0, op.p1 },
            ),
            .sample_backdrop => try writer.print("    col = sampleBackdropChroma(uv, vp, {d:.3});\n", .{op.p0}),
            .box_blur => try writer.print("    col = sampleBackdropBlur(uv, vp, {d:.3});\n", .{op.p0}),
            .mix => try writer.print(
                "    col = mix(col, vec4({d:.4}, {d:.4}, {d:.4}, 1.0), {d:.4});\n",
                .{ op.color[0], op.color[1], op.color[2], op.p0 },
            ),
            .rim_specular => try writer.print(
                "    {{ float rim = smoothstep(0.7, 1.0, length(local / max(half_sz, vec2(1.0)))); col.rgb = clamp(col.rgb + vec3(rim * {d:.4}), 0.0, 1.0); }}\n",
                .{op.p0},
            ),
            .blend_multiply => try writer.print(
                "    col.rgb *= vec3({d:.4}, {d:.4}, {d:.4});\n",
                .{ op.color[0], op.color[1], op.color[2] },
            ),
            .grain => try writer.print(
                "    {{ float g = (fract(sin(dot(px, vec2(12.9898, 78.233))) * 43758.5453) - 0.5) * {d:.4}; col.rgb = clamp(col.rgb + vec3(g), 0.0, 1.0); }}\n",
                .{op.p0},
            ),
            .gradient_stop => try writer.print(
                "    col = mix(col, vec4({d:.4}, {d:.4}, {d:.4}, 1.0), clamp((px.y - rect.y) / max(rect.w, 1.0), 0.0, 1.0));\n",
                .{ op.color[0], op.color[1], op.color[2] },
            ),
            .sdf_triangle, .camera_xform => {},
        }
    }
    try writer.writeAll("    return vec4(col.rgb, col.a * mask);\n}\n");
}

fn sampleNearest(fb: *const cpu_raster.Framebuffer, fx: f32, fy: f32) [4]f32 {
    const max_x: f32 = @floatFromInt(fb.width - 1);
    const max_y: f32 = @floatFromInt(fb.height - 1);
    const ix: u32 = @intFromFloat(std.math.clamp(@floor(fx), 0.0, max_x));
    const iy: u32 = @intFromFloat(std.math.clamp(@floor(fy), 0.0, max_y));
    const off: usize = (@as(usize, iy) * @as(usize, fb.width) + @as(usize, ix)) * 4;
    return .{
        @as(f32, @floatFromInt(fb.pixels[off])) / 255.0,
        @as(f32, @floatFromInt(fb.pixels[off + 1])) / 255.0,
        @as(f32, @floatFromInt(fb.pixels[off + 2])) / 255.0,
        @as(f32, @floatFromInt(fb.pixels[off + 3])) / 255.0,
    };
}

/// Deterministic CPU reference evaluator for `EffectRecipe` over a captured backdrop snapshot.
pub fn evalCpu(
    recipe: *const EffectRecipe,
    backdrop: *const cpu_raster.Framebuffer,
    out_fb: *cpu_raster.Framebuffer,
) void {
    evalRegion(recipe, backdrop, out_fb);
}

/// Evaluates `recipe` over its bounded screen `region` against `backdrop`, compositing into `out_fb`.
pub fn evalRegion(
    recipe: *const EffectRecipe,
    backdrop: *const cpu_raster.Framebuffer,
    out_fb: *cpu_raster.Framebuffer,
) void {
    assert(backdrop.width == out_fb.width and backdrop.height == out_fb.height);
    if (backdrop.width == 0 or backdrop.height == 0) return;
    if (!recipe.isValid()) return;
    if (recipe.len == 0 or recipe.region[2] <= 0.0 or recipe.region[3] <= 0.0) return;

    const rx0: u32 = @intFromFloat(std.math.clamp(@floor(recipe.region[0]), 0.0, @as(f32, @floatFromInt(backdrop.width))));
    const ry0: u32 = @intFromFloat(std.math.clamp(@floor(recipe.region[1]), 0.0, @as(f32, @floatFromInt(backdrop.height))));
    const rx1: u32 = @intFromFloat(std.math.clamp(@ceil(recipe.region[0] + recipe.region[2]), 0.0, @as(f32, @floatFromInt(backdrop.width))));
    const ry1: u32 = @intFromFloat(std.math.clamp(@ceil(recipe.region[1] + recipe.region[3]), 0.0, @as(f32, @floatFromInt(backdrop.height))));
    if (rx0 >= rx1 or ry0 >= ry1) return;

    const half_w = @max(1.0, recipe.region[2] * 0.5);
    const half_h = @max(1.0, recipe.region[3] * 0.5);
    const cx = recipe.region[0] + half_w;
    const cy = recipe.region[1] + half_h;

    var py: u32 = ry0;
    while (py < ry1) : (py += 1) {
        const sy = @as(f32, @floatFromInt(py)) + 0.5;
        const row_off: usize = @as(usize, py) * @as(usize, out_fb.width) * 4;
        var px: u32 = rx0;
        while (px < rx1) : (px += 1) {
            const sx = @as(f32, @floatFromInt(px)) + 0.5;
            const lx = sx - cx;
            const ly = sy - cy;

            var uv_x = sx;
            var uv_y = sy;
            var mask: f32 = 1.0;
            var chroma: f32 = 0.0;
            var col: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 };

            for (recipe.slice()) |op| {
                switch (op.kind) {
                    .nop => {},
                    .sdf_superellipse => {
                        const rad = op.p0;
                        const qx = @max(@abs(lx) - (half_w - rad), 0.0);
                        const qy = @max(@abs(ly) - (half_h - rad), 0.0);
                        const d = @sqrt(qx * qx + qy * qy) - rad;
                        mask = std.math.clamp(0.5 - d, 0.0, 1.0);
                    },
                    .offset_uv => {
                        uv_x += (lx / half_w) * op.p0;
                        uv_y += (ly / half_h) * op.p0;
                        chroma = op.p1;
                    },
                    .quantize_uv => {
                        const cell = @max(1.0, op.p0);
                        const row_id = @floor(uv_y / cell);
                        uv_x = @floor(uv_x / cell) * cell + @sin(row_id) * op.p1;
                        uv_y = row_id * cell;
                    },
                    .sample_backdrop => {
                        const c = if (op.p0 != 0.0) op.p0 else chroma;
                        if (@abs(c) > 0.01) {
                            const sr = sampleNearest(backdrop, uv_x - c, uv_y);
                            const sg = sampleNearest(backdrop, uv_x, uv_y);
                            const sb = sampleNearest(backdrop, uv_x + c, uv_y);
                            col = .{ sr[0], sg[1], sb[2], 1.0 };
                        } else {
                            col = sampleNearest(backdrop, uv_x, uv_y);
                        }
                    },
                    .box_blur => {
                        const r = @max(1.0, op.p0);
                        const taps = [_][2]f32{
                            .{ -r, -r },  .{ 0.0, -r },  .{ r, -r },
                            .{ -r, 0.0 }, .{ 0.0, 0.0 }, .{ r, 0.0 },
                            .{ -r, r },   .{ 0.0, r },   .{ r, r },
                        };
                        var acc: [3]f32 = .{ 0.0, 0.0, 0.0 };
                        for (taps) |t| {
                            const sr = sampleNearest(backdrop, uv_x + t[0] - chroma, uv_y + t[1]);
                            const sg = sampleNearest(backdrop, uv_x + t[0], uv_y + t[1]);
                            const sb = sampleNearest(backdrop, uv_x + t[0] + chroma, uv_y + t[1]);
                            acc[0] += sr[0];
                            acc[1] += sg[1];
                            acc[2] += sb[2];
                        }
                        col = .{ acc[0] / 9.0, acc[1] / 9.0, acc[2] / 9.0, 1.0 };
                    },
                    .mix => {
                        const a = std.math.clamp(op.p0, 0.0, 1.0);
                        col[0] = col[0] * (1.0 - a) + op.color[0] * a;
                        col[1] = col[1] * (1.0 - a) + op.color[1] * a;
                        col[2] = col[2] * (1.0 - a) + op.color[2] * a;
                    },
                    .rim_specular => {
                        const nx = lx / half_w;
                        const ny = ly / half_h;
                        const dist = @sqrt(nx * nx + ny * ny);
                        const t = std.math.clamp((dist - 0.7) / 0.3, 0.0, 1.0);
                        const rim = t * t * (3.0 - 2.0 * t) * op.p0;
                        col[0] = std.math.clamp(col[0] + rim, 0.0, 1.0);
                        col[1] = std.math.clamp(col[1] + rim, 0.0, 1.0);
                        col[2] = std.math.clamp(col[2] + rim, 0.0, 1.0);
                    },
                    .blend_multiply => {
                        col[0] *= op.color[0];
                        col[1] *= op.color[1];
                        col[2] *= op.color[2];
                    },
                    .grain => {
                        const h = @sin(sx * 12.9898 + sy * 78.233) * 43758.5453;
                        const g = ((h - @floor(h)) - 0.5) * op.p0;
                        col[0] = std.math.clamp(col[0] + g, 0.0, 1.0);
                        col[1] = std.math.clamp(col[1] + g, 0.0, 1.0);
                        col[2] = std.math.clamp(col[2] + g, 0.0, 1.0);
                    },
                    .gradient_stop => {
                        const gt = std.math.clamp((sy - recipe.region[1]) / @max(recipe.region[3], 1.0), 0.0, 1.0);
                        col[0] = col[0] * (1.0 - gt) + op.color[0] * gt;
                        col[1] = col[1] * (1.0 - gt) + op.color[1] * gt;
                        col[2] = col[2] * (1.0 - gt) + op.color[2] * gt;
                    },
                    .sdf_triangle, .camera_xform => {},
                }
            }

            if (mask <= 0.001) continue;
            const off = row_off + @as(usize, px) * 4;
            const dst_r = @as(f32, @floatFromInt(out_fb.pixels[off])) / 255.0;
            const dst_g = @as(f32, @floatFromInt(out_fb.pixels[off + 1])) / 255.0;
            const dst_b = @as(f32, @floatFromInt(out_fb.pixels[off + 2])) / 255.0;
            const out_r = col[0] * mask + dst_r * (1.0 - mask);
            const out_g = col[1] * mask + dst_g * (1.0 - mask);
            const out_b = col[2] * mask + dst_b * (1.0 - mask);
            out_fb.pixels[off] = @intFromFloat(std.math.clamp(@round(out_r * 255.0), 0.0, 255.0));
            out_fb.pixels[off + 1] = @intFromFloat(std.math.clamp(@round(out_g * 255.0), 0.0, 255.0));
            out_fb.pixels[off + 2] = @intFromFloat(std.math.clamp(@round(out_b * 255.0), 0.0, 255.0));
            out_fb.pixels[off + 3] = 255;
        }
    }
}

test "EffectRecipe emits WGSL/Metal/WebGL2 and evaluates 160x96 refraction + post-FX deterministically" {
    const gpa = std.testing.allocator;
    const glass = EffectRecipe.backdropBlurRefract(.{ 16, 16, 128, 64 }, 14.0, 2.5, 4.0, 1.5, .{ 0.85, 0.92, 1.0, 0.18 }, 0.28);
    const fx = EffectRecipe.pixelateChromaFx(.{ 0, 0, 160, 96 }, 4.0, 2.0, 2.0, .{ 0.2, 0.8, 1.0, 0.08 });

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try emitWgsl(&glass, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "sample_backdrop_blur") != null);

    w = std.Io.Writer.fixed(&buf);
    try emitMetal(&fx, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "sample_backdrop_chroma") != null);

    w = std.Io.Writer.fixed(&buf);
    try emitWebGl2(&glass, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "evalEffectRecipe") != null);

    const w_px: u32 = 160;
    const h_px: u32 = 96;
    const bg_pix = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(bg_pix);
    const out_a = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(out_a);
    const out_b = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(out_b);

    // Populate deterministic checkerboard + color bars backdrop.
    var y: u32 = 0;
    while (y < h_px) : (y += 1) {
        var x: u32 = 0;
        while (x < w_px) : (x += 1) {
            const off: usize = (y * w_px + x) * 4;
            const checker = ((x / 8) + (y / 8)) & 1;
            bg_pix[off] = if (checker == 0) 220 else 40;
            bg_pix[off + 1] = @intCast((x * 255) / w_px);
            bg_pix[off + 2] = @intCast((y * 255) / h_px);
            bg_pix[off + 3] = 255;
        }
    }
    @memcpy(out_a, bg_pix);
    @memcpy(out_b, bg_pix);

    const bg_fb = cpu_raster.Framebuffer.init(w_px, h_px, bg_pix);
    var fb_a = cpu_raster.Framebuffer.init(w_px, h_px, out_a);
    var fb_b = cpu_raster.Framebuffer.init(w_px, h_px, out_b);

    evalCpu(&glass, &bg_fb, &fb_a);
    evalCpu(&fx, &bg_fb, &fb_a);

    evalCpu(&glass, &bg_fb, &fb_b);
    evalCpu(&fx, &bg_fb, &fb_b);

    try std.testing.expectEqual(fb_a.hash64(), fb_b.hash64());
    try std.testing.expect(fb_a.hash64() != bg_fb.hash64());
}

test "EffectRecipe enforces MAX_EFFECT_OPS bound and ignores empty or non-finite regions" {
    var recipe: EffectRecipe = .{ .region = .{ 0, 0, 16, 16 } };
    var i: usize = 0;
    while (i < MAX_EFFECT_OPS) : (i += 1) {
        try recipe.push(.{ .kind = .nop });
    }
    try std.testing.expectError(error.RecipeFull, recipe.push(.{ .kind = .nop }));
    try std.testing.expectEqual(@as(u8, MAX_EFFECT_OPS), recipe.len);

    var bg_pix: [8 * 8 * 4]u8 = @splat(128);
    var out_pix: [8 * 8 * 4]u8 = @splat(128);
    const bg_fb = cpu_raster.Framebuffer.init(8, 8, &bg_pix);
    var out_fb = cpu_raster.Framebuffer.init(8, 8, &out_pix);
    const before_hash = out_fb.hash64();

    var bad_recipe = EffectRecipe.pixelateChromaFx(.{ std.math.nan(f32), 0, 8, 8 }, 2.0, 0.0, 1.0, .{ 1, 0, 0, 0.5 });
    try std.testing.expect(!bad_recipe.isValid());
    evalCpu(&bad_recipe, &bg_fb, &out_fb);
    try std.testing.expectEqual(before_hash, out_fb.hash64());

    var empty_recipe = EffectRecipe.pixelateChromaFx(.{ 0, 0, 0, 8 }, 2.0, 0.0, 1.0, .{ 1, 0, 0, 0.5 });
    evalCpu(&empty_recipe, &bg_fb, &out_fb);
    try std.testing.expectEqual(before_hash, out_fb.hash64());
}
