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
    box_blur = 5,
    rim_specular = 6,
    mix = 7,
    gradient_stop = 8,
    blend_multiply = 9,
    grain = 10,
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

fn isFiniteRect(rect: [4]f32) bool {
    for (rect) |v| {
        if (!std.math.isFinite(v)) return false;
    }
    if (rect[2] < 0.0 or rect[3] < 0.0) return false;
    if (!std.math.isFinite(rect[0] + rect[2]) or !std.math.isFinite(rect[1] + rect[3])) return false;
    return true;
}

fn isFiniteColor(c: [4]f32) bool {
    for (c) |v| {
        if (!std.math.isFinite(v)) return false;
    }
    return true;
}

/// Pure-data bounded effect recipe anchored to a `z_order` barrier and screen region.
pub const EffectRecipe = struct {
    ops: [MAX_EFFECT_OPS]EffectOp = @splat(.{}),
    len: u8 = 0,
    z_order: u32 = 0,
    /// Device-pixel region [x, y, w, h].
    region: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },
    /// Corner radius (px) for masked glass/post-FX regions.
    corner_radius: f32 = 0.0,

    pub fn push(self: *EffectRecipe, op: EffectOp) error{ RecipeFull, InvalidEffectOp }!void {
        if (!op.isValid()) return error.InvalidEffectOp;
        if (self.len >= MAX_EFFECT_OPS) return error.RecipeFull;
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
        if (!isFiniteRect(self.region)) return false;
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
    ) error{InvalidEffectRecipe}!EffectRecipe {
        if (!isFiniteRect(region) or !isFiniteColor(tint_rgba)) return error.InvalidEffectRecipe;
        if (!std.math.isFinite(corner_radius) or !std.math.isFinite(blur_px) or
            !std.math.isFinite(refract_px) or !std.math.isFinite(chroma_px) or
            !std.math.isFinite(rim_strength))
        {
            return error.InvalidEffectRecipe;
        }
        var r: EffectRecipe = .{
            .region = region,
            .corner_radius = @max(0.0, corner_radius),
        };
        r.push(.{ .kind = .sdf_superellipse, .p0 = @max(0.0, corner_radius), .p1 = 4.0 }) catch return error.InvalidEffectRecipe;
        r.push(.{ .kind = .offset_uv, .p0 = refract_px, .p1 = chroma_px }) catch return error.InvalidEffectRecipe;
        r.push(.{ .kind = .box_blur, .p0 = @max(0.0, blur_px) }) catch return error.InvalidEffectRecipe;
        r.push(.{ .kind = .mix, .p0 = std.math.clamp(tint_rgba[3], 0.0, 1.0), .color = tint_rgba }) catch return error.InvalidEffectRecipe;
        r.push(.{ .kind = .rim_specular, .p0 = std.math.clamp(rim_strength, 0.0, 1.0), .color = .{ 1.0, 1.0, 1.0, 1.0 } }) catch return error.InvalidEffectRecipe;
        if (!r.isValid()) return error.InvalidEffectRecipe;
        return r;
    }

    /// Recipe 2: Region-scoped block mosaic pixelation + scanline shear + RGB chromatic aberration.
    pub fn pixelateChromaFx(
        region: [4]f32,
        cell_px: f32,
        shear_px: f32,
        chroma_px: f32,
        tint_rgba: [4]f32,
    ) error{InvalidEffectRecipe}!EffectRecipe {
        if (!isFiniteRect(region) or !isFiniteColor(tint_rgba)) return error.InvalidEffectRecipe;
        if (!std.math.isFinite(cell_px) or !std.math.isFinite(shear_px) or !std.math.isFinite(chroma_px)) {
            return error.InvalidEffectRecipe;
        }
        var r: EffectRecipe = .{
            .region = region,
            .corner_radius = 0.0,
        };
        r.push(.{ .kind = .quantize_uv, .p0 = @max(1.0, cell_px), .p1 = shear_px }) catch return error.InvalidEffectRecipe;
        r.push(.{ .kind = .sample_backdrop, .p0 = chroma_px }) catch return error.InvalidEffectRecipe;
        r.push(.{ .kind = .mix, .p0 = std.math.clamp(tint_rgba[3], 0.0, 1.0), .color = tint_rgba }) catch return error.InvalidEffectRecipe;
        r.push(.{ .kind = .grain, .p0 = 0.03 }) catch return error.InvalidEffectRecipe;
        if (!r.isValid()) return error.InvalidEffectRecipe;
        return r;
    }
};

/// Emits a WGSL fragment shader snippet (including backdrop sampling helpers and
/// `eval_effect_recipe`) for `recipe`. Expects host bindings `backdrop_tex: texture_2d<f32>`
/// and `backdrop_sampler: sampler` in the enclosing shader module.
pub fn emitWgsl(recipe: *const EffectRecipe, writer: anytype) !void {
    if (!recipe.isValid()) return error.InvalidEffectRecipe;
    try writer.writeAll(
        \\fn sample_backdrop_chroma(uv: vec2<f32>, vp: vec2<f32>, chroma: f32) -> vec4<f32> {
        \\    let inv_vp = vec2<f32>(1.0) / max(vp, vec2<f32>(1.0));
        \\    if (abs(chroma) > 0.01) {
        \\        let sr = textureSampleLevel(backdrop_tex, backdrop_sampler, clamp((uv - vec2<f32>(chroma, 0.0)) * inv_vp, vec2<f32>(0.0), vec2<f32>(1.0)), 0.0);
        \\        let sg = textureSampleLevel(backdrop_tex, backdrop_sampler, clamp(uv * inv_vp, vec2<f32>(0.0), vec2<f32>(1.0)), 0.0);
        \\        let sb = textureSampleLevel(backdrop_tex, backdrop_sampler, clamp((uv + vec2<f32>(chroma, 0.0)) * inv_vp, vec2<f32>(0.0), vec2<f32>(1.0)), 0.0);
        \\        return vec4<f32>(sr.r, sg.g, sb.b, 1.0);
        \\    }
        \\    return textureSampleLevel(backdrop_tex, backdrop_sampler, clamp(uv * inv_vp, vec2<f32>(0.0), vec2<f32>(1.0)), 0.0);
        \\}
        \\
        \\fn sample_backdrop_blur(uv: vec2<f32>, vp: vec2<f32>, radius: f32, chroma: f32) -> vec4<f32> {
        \\    let r = max(1.0, radius);
        \\    var acc = vec3<f32>(0.0);
        \\    for (var dy: i32 = -1; dy <= 1; dy = dy + 1) {
        \\        for (var dx: i32 = -1; dx <= 1; dx = dx + 1) {
        \\            let tap = uv + vec2<f32>(f32(dx) * r, f32(dy) * r);
        \\            acc = acc + sample_backdrop_chroma(tap, vp, chroma).rgb;
        \\        }
        \\    }
        \\    return vec4<f32>(acc / 9.0, 1.0);
        \\}
        \\
        \\fn eval_effect_recipe(px: vec2<f32>, rect: vec4<f32>, vp: vec2<f32>) -> vec4<f32> {
        \\    var uv = px;
        \\    var mask = 1.0;
        \\    var chroma = 0.0;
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
                "    {{ let q = abs(local) - (half_sz - vec2<f32>({d:.3})); let d = length(max(q, vec2<f32>(0.0))) + min(max(q.x, q.y), 0.0) - {d:.3}; mask = clamp(0.5 - d, 0.0, 1.0); }}\n",
                .{ op.p0, op.p0 },
            ),
            .offset_uv => try writer.print(
                "    {{ let n = local / max(half_sz, vec2<f32>(1.0)); uv = uv + n * {d:.3}; chroma = {d:.3}; }}\n",
                .{ op.p0, op.p1 },
            ),
            .quantize_uv => try writer.print(
                "    {{ let cell = {d:.3}; uv = floor(uv / cell) * cell + vec2<f32>(sin(floor(uv.y / cell)) * {d:.3}, 0.0); }}\n",
                .{ @max(1.0, op.p0), op.p1 },
            ),
            .sample_backdrop => if (op.p0 != 0.0) {
                try writer.print("    col = sample_backdrop_chroma(uv, vp, {d:.3});\n", .{op.p0});
            } else {
                try writer.writeAll("    col = sample_backdrop_chroma(uv, vp, chroma);\n");
            },
            .box_blur => try writer.print(
                "    col = sample_backdrop_blur(uv, vp, {d:.3}, chroma);\n",
                .{op.p0},
            ),
            .mix => try writer.print(
                "    col = mix(col, vec4<f32>({d:.4}, {d:.4}, {d:.4}, 1.0), {d:.4});\n",
                .{ op.color[0], op.color[1], op.color[2], std.math.clamp(op.p0, 0.0, 1.0) },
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
        }
    }
    try writer.writeAll("    return vec4<f32>(col.rgb, col.a * mask);\n}\n");
}

/// Emits a Metal MSL fragment shader snippet (including backdrop sampling helpers and
/// `eval_effect_recipe`) for `recipe`. The caller supplies `backdrop_tex` and `backdrop_sampler`.
pub fn emitMetal(recipe: *const EffectRecipe, writer: anytype) !void {
    if (!recipe.isValid()) return error.InvalidEffectRecipe;
    try writer.writeAll(
        \\static inline float4 sample_backdrop_chroma(texture2d<float> backdrop_tex, sampler backdrop_sampler, float2 uv, float2 vp, float chroma) {
        \\    float2 inv_vp = float2(1.0f) / max(vp, float2(1.0f));
        \\    if (abs(chroma) > 0.01f) {
        \\        float4 sr = backdrop_tex.sample(backdrop_sampler, clamp((uv - float2(chroma, 0.0f)) * inv_vp, float2(0.0f), float2(1.0f)));
        \\        float4 sg = backdrop_tex.sample(backdrop_sampler, clamp(uv * inv_vp, float2(0.0f), float2(1.0f)));
        \\        float4 sb = backdrop_tex.sample(backdrop_sampler, clamp((uv + float2(chroma, 0.0f)) * inv_vp, float2(0.0f), float2(1.0f)));
        \\        return float4(sr.r, sg.g, sb.b, 1.0f);
        \\    }
        \\    return backdrop_tex.sample(backdrop_sampler, clamp(uv * inv_vp, float2(0.0f), float2(1.0f)));
        \\}
        \\
        \\static inline float4 sample_backdrop_blur(texture2d<float> backdrop_tex, sampler backdrop_sampler, float2 uv, float2 vp, float radius, float chroma) {
        \\    float r = max(1.0f, radius);
        \\    float3 acc = float3(0.0f);
        \\    for (int dy = -1; dy <= 1; ++dy) {
        \\        for (int dx = -1; dx <= 1; ++dx) {
        \\            float2 tap = uv + float2(float(dx) * r, float(dy) * r);
        \\            acc += sample_backdrop_chroma(backdrop_tex, backdrop_sampler, tap, vp, chroma).rgb;
        \\        }
        \\    }
        \\    return float4(acc / 9.0f, 1.0f);
        \\}
        \\
        \\static inline float4 eval_effect_recipe(texture2d<float> backdrop_tex, sampler backdrop_sampler, float2 px, float4 rect, float2 vp) {
        \\    float2 uv = px;
        \\    float mask = 1.0f;
        \\    float chroma = 0.0f;
        \\    float4 col = float4(0.0f);
        \\    float2 half_sz = rect.zw * 0.5f;
        \\    float2 local = px - (rect.xy + half_sz);
        \\
    );
    for (recipe.slice()) |op| {
        switch (op.kind) {
            .nop => {},
            .sdf_superellipse => try writer.print(
                "    {{ float2 q = abs(local) - (half_sz - float2({d:.3}f)); float d = length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - {d:.3}f; mask = clamp(0.5f - d, 0.0f, 1.0f); }}\n",
                .{ op.p0, op.p0 },
            ),
            .offset_uv => try writer.print(
                "    {{ float2 n = local / max(half_sz, float2(1.0f)); uv += n * {d:.3}f; chroma = {d:.3}f; }}\n",
                .{ op.p0, op.p1 },
            ),
            .quantize_uv => try writer.print(
                "    {{ float cell = {d:.3}f; uv = floor(uv / cell) * cell + float2(sin(floor(uv.y / cell)) * {d:.3}f, 0.0f); }}\n",
                .{ @max(1.0, op.p0), op.p1 },
            ),
            .sample_backdrop => if (op.p0 != 0.0) {
                try writer.print("    col = sample_backdrop_chroma(backdrop_tex, backdrop_sampler, uv, vp, {d:.3}f);\n", .{op.p0});
            } else {
                try writer.writeAll("    col = sample_backdrop_chroma(backdrop_tex, backdrop_sampler, uv, vp, chroma);\n");
            },
            .box_blur => try writer.print(
                "    col = sample_backdrop_blur(backdrop_tex, backdrop_sampler, uv, vp, {d:.3}f, chroma);\n",
                .{op.p0},
            ),
            .mix => try writer.print(
                "    col = mix(col, float4({d:.4}f, {d:.4}f, {d:.4}f, 1.0f), {d:.4}f);\n",
                .{ op.color[0], op.color[1], op.color[2], std.math.clamp(op.p0, 0.0, 1.0) },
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
        }
    }
    try writer.writeAll("    return float4(col.rgb, col.a * mask);\n}\n");
}

/// Emits a WebGL2 GLSL ES 3.00 fragment shader snippet (including backdrop sampling helpers and
/// `evalEffectRecipe`) for `recipe`. The caller supplies `sampler2D backdrop_tex`.
pub fn emitWebGl2(recipe: *const EffectRecipe, writer: anytype) !void {
    if (!recipe.isValid()) return error.InvalidEffectRecipe;
    try writer.writeAll(
        \\vec4 sampleBackdropChroma(sampler2D backdrop_tex, vec2 uv, vec2 vp, float chroma) {
        \\    vec2 inv_vp = vec2(1.0) / max(vp, vec2(1.0));
        \\    if (abs(chroma) > 0.01) {
        \\        vec4 sr = texture(backdrop_tex, clamp((uv - vec2(chroma, 0.0)) * inv_vp, vec2(0.0), vec2(1.0)));
        \\        vec4 sg = texture(backdrop_tex, clamp(uv * inv_vp, vec2(0.0), vec2(1.0)));
        \\        vec4 sb = texture(backdrop_tex, clamp((uv + vec2(chroma, 0.0)) * inv_vp, vec2(0.0), vec2(1.0)));
        \\        return vec4(sr.r, sg.g, sb.b, 1.0);
        \\    }
        \\    return texture(backdrop_tex, clamp(uv * inv_vp, vec2(0.0), vec2(1.0)));
        \\}
        \\
        \\vec4 sampleBackdropBlur(sampler2D backdrop_tex, vec2 uv, vec2 vp, float radius, float chroma) {
        \\    float r = max(1.0, radius);
        \\    vec3 acc = vec3(0.0);
        \\    for (int dy = -1; dy <= 1; ++dy) {
        \\        for (int dx = -1; dx <= 1; ++dx) {
        \\            vec2 tap = uv + vec2(float(dx) * r, float(dy) * r);
        \\            acc += sampleBackdropChroma(backdrop_tex, tap, vp, chroma).rgb;
        \\        }
        \\    }
        \\    return vec4(acc / 9.0, 1.0);
        \\}
        \\
        \\vec4 evalEffectRecipe(sampler2D backdrop_tex, vec2 px, vec4 rect, vec2 vp) {
        \\    vec2 uv = px;
        \\    float mask = 1.0;
        \\    float chroma = 0.0;
        \\    vec4 col = vec4(0.0);
        \\    vec2 half_sz = rect.zw * 0.5;
        \\    vec2 local = px - (rect.xy + half_sz);
        \\
    );
    for (recipe.slice()) |op| {
        switch (op.kind) {
            .nop => {},
            .sdf_superellipse => try writer.print(
                "    {{ vec2 q = abs(local) - (half_sz - vec2({d:.3})); float d = length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - {d:.3}; mask = clamp(0.5 - d, 0.0, 1.0); }}\n",
                .{ op.p0, op.p0 },
            ),
            .offset_uv => try writer.print(
                "    {{ vec2 n = local / max(half_sz, vec2(1.0)); uv += n * {d:.3}; chroma = {d:.3}; }}\n",
                .{ op.p0, op.p1 },
            ),
            .quantize_uv => try writer.print(
                "    {{ float cell = {d:.3}; uv = floor(uv / cell) * cell + vec2(sin(floor(uv.y / cell)) * {d:.3}, 0.0); }}\n",
                .{ @max(1.0, op.p0), op.p1 },
            ),
            .sample_backdrop => if (op.p0 != 0.0) {
                try writer.print("    col = sampleBackdropChroma(backdrop_tex, uv, vp, {d:.3});\n", .{op.p0});
            } else {
                try writer.writeAll("    col = sampleBackdropChroma(backdrop_tex, uv, vp, chroma);\n");
            },
            .box_blur => try writer.print(
                "    col = sampleBackdropBlur(backdrop_tex, uv, vp, {d:.3}, chroma);\n",
                .{op.p0},
            ),
            .mix => try writer.print(
                "    col = mix(col, vec4({d:.4}, {d:.4}, {d:.4}, 1.0), {d:.4});\n",
                .{ op.color[0], op.color[1], op.color[2], std.math.clamp(op.p0, 0.0, 1.0) },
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

fn slicesOverlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const a_start = @intFromPtr(a.ptr);
    const a_end = a_start + a.len;
    const b_start = @intFromPtr(b.ptr);
    const b_end = b_start + b.len;
    return a_start < b_end and b_start < a_end;
}

/// Deterministic CPU reference evaluator for `EffectRecipe` over a captured backdrop snapshot.
/// `backdrop` and `out_fb` must not share overlapping pixel storage.
pub fn evalCpu(
    recipe: *const EffectRecipe,
    backdrop: *const cpu_raster.Framebuffer,
    out_fb: *cpu_raster.Framebuffer,
) void {
    evalRegion(recipe, backdrop, out_fb);
}

/// Evaluates `recipe` over its bounded screen `region` against `backdrop`, compositing into `out_fb`.
/// `backdrop` and `out_fb` must not share overlapping pixel storage.
pub fn evalRegion(
    recipe: *const EffectRecipe,
    backdrop: *const cpu_raster.Framebuffer,
    out_fb: *cpu_raster.Framebuffer,
) void {
    assert(backdrop.width == out_fb.width and backdrop.height == out_fb.height);
    assert(!slicesOverlap(backdrop.pixels, out_fb.pixels));
    if (backdrop.width == 0 or backdrop.height == 0) return;
    if (!recipe.isValid()) return;
    if (recipe.len == 0 or recipe.region[2] <= 0.0 or recipe.region[3] <= 0.0) return;

    const rx0: u32 = @intFromFloat(std.math.clamp(@floor(recipe.region[0]), 0.0, @as(f32, @floatFromInt(backdrop.width))));
    const ry0: u32 = @intFromFloat(std.math.clamp(@floor(recipe.region[1]), 0.0, @as(f32, @floatFromInt(backdrop.height))));
    const rx1: u32 = @intFromFloat(std.math.clamp(@ceil(recipe.region[0] + recipe.region[2]), 0.0, @as(f32, @floatFromInt(backdrop.width))));
    const ry1: u32 = @intFromFloat(std.math.clamp(@ceil(recipe.region[1] + recipe.region[3]), 0.0, @as(f32, @floatFromInt(backdrop.height))));
    if (rx0 >= rx1 or ry0 >= ry1) return;

    const half_w = recipe.region[2] * 0.5;
    const half_h = recipe.region[3] * 0.5;
    const safe_half_w = @max(half_w, 1.0);
    const safe_half_h = @max(half_h, 1.0);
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
            var col: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 };

            for (recipe.slice()) |op| {
                switch (op.kind) {
                    .nop => {},
                    .sdf_superellipse => {
                        const rad = op.p0;
                        const qx = @abs(lx) - (half_w - rad);
                        const qy = @abs(ly) - (half_h - rad);
                        const ox = @max(qx, 0.0);
                        const oy = @max(qy, 0.0);
                        const d = @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0.0) - rad;
                        mask = std.math.clamp(0.5 - d, 0.0, 1.0);
                    },
                    .offset_uv => {
                        uv_x += (lx / safe_half_w) * op.p0;
                        uv_y += (ly / safe_half_h) * op.p0;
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
                        const use_chroma = @abs(chroma) > 0.01;
                        const taps = [_][2]f32{
                            .{ -r, -r },  .{ 0.0, -r },  .{ r, -r },
                            .{ -r, 0.0 }, .{ 0.0, 0.0 }, .{ r, 0.0 },
                            .{ -r, r },   .{ 0.0, r },   .{ r, r },
                        };
                        var acc: [3]f32 = .{ 0.0, 0.0, 0.0 };
                        for (taps) |t| {
                            if (use_chroma) {
                                const sr = sampleNearest(backdrop, uv_x + t[0] - chroma, uv_y + t[1]);
                                const sg = sampleNearest(backdrop, uv_x + t[0], uv_y + t[1]);
                                const sb = sampleNearest(backdrop, uv_x + t[0] + chroma, uv_y + t[1]);
                                acc[0] += sr[0];
                                acc[1] += sg[1];
                                acc[2] += sb[2];
                            } else {
                                const s = sampleNearest(backdrop, uv_x + t[0], uv_y + t[1]);
                                acc[0] += s[0];
                                acc[1] += s[1];
                                acc[2] += s[2];
                            }
                        }
                        col = .{ acc[0] / 9.0, acc[1] / 9.0, acc[2] / 9.0, 1.0 };
                    },
                    .mix => {
                        const a = std.math.clamp(op.p0, 0.0, 1.0);
                        col[0] = col[0] * (1.0 - a) + op.color[0] * a;
                        col[1] = col[1] * (1.0 - a) + op.color[1] * a;
                        col[2] = col[2] * (1.0 - a) + op.color[2] * a;
                        col[3] = col[3] * (1.0 - a) + a;
                    },
                    .rim_specular => {
                        const nx = lx / safe_half_w;
                        const ny = ly / safe_half_h;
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
                        col[3] = col[3] * (1.0 - gt) + gt;
                    },
                }
            }

            const eff_a = std.math.clamp(col[3] * mask, 0.0, 1.0);
            if (eff_a <= 0.001) continue;
            const off = row_off + @as(usize, px) * 4;
            const dst_r = @as(f32, @floatFromInt(out_fb.pixels[off])) / 255.0;
            const dst_g = @as(f32, @floatFromInt(out_fb.pixels[off + 1])) / 255.0;
            const dst_b = @as(f32, @floatFromInt(out_fb.pixels[off + 2])) / 255.0;
            const dst_a = @as(f32, @floatFromInt(out_fb.pixels[off + 3])) / 255.0;
            const inv_eff_a = 1.0 - eff_a;
            const dst_w = dst_a * inv_eff_a;
            const out_a = eff_a + dst_w;
            if (out_a <= 1e-6) {
                out_fb.pixels[off] = 0;
                out_fb.pixels[off + 1] = 0;
                out_fb.pixels[off + 2] = 0;
                out_fb.pixels[off + 3] = 0;
                continue;
            }
            const inv_out_a = 1.0 / out_a;
            const out_r = (col[0] * eff_a + dst_r * dst_w) * inv_out_a;
            const out_g = (col[1] * eff_a + dst_g * dst_w) * inv_out_a;
            const out_b = (col[2] * eff_a + dst_b * dst_w) * inv_out_a;
            out_fb.pixels[off] = @intFromFloat(std.math.clamp(@round(out_r * 255.0), 0.0, 255.0));
            out_fb.pixels[off + 1] = @intFromFloat(std.math.clamp(@round(out_g * 255.0), 0.0, 255.0));
            out_fb.pixels[off + 2] = @intFromFloat(std.math.clamp(@round(out_b * 255.0), 0.0, 255.0));
            out_fb.pixels[off + 3] = @intFromFloat(std.math.clamp(@round(out_a * 255.0), 0.0, 255.0));
        }
    }
}

test "EffectRecipe emits WGSL/Metal/WebGL2 with helpers and chroma dispersion and evaluates deterministically" {
    const gpa = std.testing.allocator;
    const glass = try EffectRecipe.backdropBlurRefract(.{ 16, 16, 128, 64 }, 14.0, 2.5, 4.0, 1.5, .{ 0.85, 0.92, 1.0, 0.18 }, 0.28);
    const glass_no_chroma = try EffectRecipe.backdropBlurRefract(.{ 16, 16, 128, 64 }, 14.0, 2.5, 4.0, 0.0, .{ 0.85, 0.92, 1.0, 0.18 }, 0.28);
    const fx = try EffectRecipe.pixelateChromaFx(.{ 0, 0, 160, 96 }, 4.0, 2.0, 2.0, .{ 0.2, 0.8, 1.0, 0.08 });

    var buf_a: [4096]u8 = undefined;
    var buf_b: [4096]u8 = undefined;

    var w_a = std.Io.Writer.fixed(&buf_a);
    try emitWgsl(&glass, &w_a);
    var w_b = std.Io.Writer.fixed(&buf_b);
    try emitWgsl(&glass_no_chroma, &w_b);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "fn sample_backdrop_chroma(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "fn sample_backdrop_blur(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "chroma = 1.500;") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "sample_backdrop_blur(uv, vp, 2.500, chroma)") != null);
    try std.testing.expect(!std.mem.eql(u8, w_a.buffered(), w_b.buffered()));

    w_a = std.Io.Writer.fixed(&buf_a);
    try emitMetal(&glass, &w_a);
    w_b = std.Io.Writer.fixed(&buf_b);
    try emitMetal(&glass_no_chroma, &w_b);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "static inline float4 sample_backdrop_chroma(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "static inline float4 sample_backdrop_blur(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "chroma = 1.500f;") != null);
    try std.testing.expect(!std.mem.eql(u8, w_a.buffered(), w_b.buffered()));

    w_a = std.Io.Writer.fixed(&buf_a);
    try emitMetal(&fx, &w_a);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "sample_backdrop_chroma(") != null);

    w_a = std.Io.Writer.fixed(&buf_a);
    try emitWebGl2(&glass, &w_a);
    w_b = std.Io.Writer.fixed(&buf_b);
    try emitWebGl2(&glass_no_chroma, &w_b);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "vec4 sampleBackdropChroma(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "vec4 sampleBackdropBlur(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "evalEffectRecipe(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "chroma = 1.500;") != null);
    try std.testing.expect(!std.mem.eql(u8, w_a.buffered(), w_b.buffered()));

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

test "EffectRecipe rejects non-finite inputs, enforces MAX_EFFECT_OPS, and refuses invalid shader emission" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);

    var recipe: EffectRecipe = .{ .region = .{ 0, 0, 16, 16 } };
    try std.testing.expectError(error.InvalidEffectOp, recipe.push(.{ .kind = .offset_uv, .p0 = nan }));
    try std.testing.expectError(error.InvalidEffectOp, recipe.push(.{ .kind = .box_blur, .p0 = inf }));
    try std.testing.expectError(error.InvalidEffectOp, recipe.push(.{ .kind = .mix, .color = .{ 1, nan, 0, 1 } }));
    try std.testing.expectEqual(@as(u8, 0), recipe.len);

    var i: usize = 0;
    while (i < MAX_EFFECT_OPS) : (i += 1) {
        try recipe.push(.{ .kind = .nop });
    }
    try std.testing.expectError(error.RecipeFull, recipe.push(.{ .kind = .nop }));
    try std.testing.expectEqual(@as(u8, MAX_EFFECT_OPS), recipe.len);

    try std.testing.expectError(
        error.InvalidEffectRecipe,
        EffectRecipe.backdropBlurRefract(.{ 0, 0, 16, 16 }, 4.0, inf, 2.0, 1.0, .{ 1, 1, 1, 0.2 }, 0.2),
    );
    try std.testing.expectError(
        error.InvalidEffectRecipe,
        EffectRecipe.backdropBlurRefract(.{ 0, 0, 16, 16 }, 4.0, 2.0, nan, 1.0, .{ 1, 1, 1, 0.2 }, 0.2),
    );
    try std.testing.expectError(
        error.InvalidEffectRecipe,
        EffectRecipe.pixelateChromaFx(.{ nan, 0, 8, 8 }, 2.0, 0.0, 1.0, .{ 1, 0, 0, 0.5 }),
    );
    try std.testing.expectError(
        error.InvalidEffectRecipe,
        EffectRecipe.pixelateChromaFx(.{ 0, 0, 8, 8 }, 2.0, inf, 1.0, .{ 1, 0, 0, 0.5 }),
    );

    // Manually constructed invalid recipes must be rejected by all emitters and ignored by evalCpu.
    var bad_recipe: EffectRecipe = .{ .region = .{ nan, 0, 8, 8 }, .len = 1 };
    bad_recipe.ops[0] = .{ .kind = .box_blur, .p0 = nan };
    try std.testing.expect(!bad_recipe.isValid());

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try std.testing.expectError(error.InvalidEffectRecipe, emitWgsl(&bad_recipe, &w));
    w = std.Io.Writer.fixed(&buf);
    try std.testing.expectError(error.InvalidEffectRecipe, emitMetal(&bad_recipe, &w));
    w = std.Io.Writer.fixed(&buf);
    try std.testing.expectError(error.InvalidEffectRecipe, emitWebGl2(&bad_recipe, &w));

    var bg_pix: [8 * 8 * 4]u8 = @splat(128);
    var out_pix: [8 * 8 * 4]u8 = @splat(128);
    const bg_fb = cpu_raster.Framebuffer.init(8, 8, &bg_pix);
    var out_fb = cpu_raster.Framebuffer.init(8, 8, &out_pix);
    const before_hash = out_fb.hash64();

    evalCpu(&bad_recipe, &bg_fb, &out_fb);
    try std.testing.expectEqual(before_hash, out_fb.hash64());

    const empty_recipe = try EffectRecipe.pixelateChromaFx(.{ 0, 0, 0, 8 }, 2.0, 0.0, 1.0, .{ 1, 0, 0, 0.5 });
    evalCpu(&empty_recipe, &bg_fb, &out_fb);
    try std.testing.expectEqual(before_hash, out_fb.hash64());
}

test "Shader emitters clamp hand-authored quantize_uv cell and mix weights to match evalCpu" {
    var recipe: EffectRecipe = .{ .region = .{ 0, 0, 16, 16 } };
    try recipe.push(.{ .kind = .quantize_uv, .p0 = 0.0, .p1 = 2.0 });
    try recipe.push(.{ .kind = .quantize_uv, .p0 = -4.0, .p1 = 1.0 });
    try recipe.push(.{ .kind = .mix, .p0 = 1.5, .color = .{ 0.25, 0.5, 0.75, 1.0 } });
    try recipe.push(.{ .kind = .mix, .p0 = -0.25, .color = .{ 0.1, 0.2, 0.3, 1.0 } });

    var buf: [4096]u8 = undefined;

    var w = std.Io.Writer.fixed(&buf);
    try emitWgsl(&recipe, &w);
    const wgsl = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "let cell = 1.000;") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "let cell = 0.000;") == null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "let cell = -4.000;") == null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "vec4<f32>(0.2500, 0.5000, 0.7500, 1.0), 1.0000);") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "vec4<f32>(0.1000, 0.2000, 0.3000, 1.0), 0.0000);") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "1.5000") == null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "-0.2500") == null);

    w = std.Io.Writer.fixed(&buf);
    try emitMetal(&recipe, &w);
    const metal = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, metal, "float cell = 1.000f;") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "float cell = 0.000f;") == null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "float cell = -4.000f;") == null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "float4(0.2500f, 0.5000f, 0.7500f, 1.0f), 1.0000f);") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "float4(0.1000f, 0.2000f, 0.3000f, 1.0f), 0.0000f);") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "1.5000f") == null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "-0.2500f") == null);

    w = std.Io.Writer.fixed(&buf);
    try emitWebGl2(&recipe, &w);
    const webgl2 = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, webgl2, "float cell = 1.000;") != null);
    try std.testing.expect(std.mem.indexOf(u8, webgl2, "float cell = 0.000;") == null);
    try std.testing.expect(std.mem.indexOf(u8, webgl2, "float cell = -4.000;") == null);
    try std.testing.expect(std.mem.indexOf(u8, webgl2, "vec4(0.2500, 0.5000, 0.7500, 1.0), 1.0000);") != null);
    try std.testing.expect(std.mem.indexOf(u8, webgl2, "vec4(0.1000, 0.2000, 0.3000, 1.0), 0.0000);") != null);
    try std.testing.expect(std.mem.indexOf(u8, webgl2, "1.5000") == null);
    try std.testing.expect(std.mem.indexOf(u8, webgl2, "-0.2500") == null);
}

test "evalCpu matches shader center on sub-2px regions, honors sampled alpha and nop, and gives full radius-0 SDF coverage" {
    // 1. Sub-2px region (1x1 at (10, 10)) with offset_uv must sample (10, 10) with zero center shift.
    var bg_pix: [16 * 16 * 4]u8 = @splat(0);
    var out_pix: [16 * 16 * 4]u8 = @splat(0);
    // Paint (8, 8) red and (10, 10) blue in backdrop.
    const off_8_8: usize = (8 * 16 + 8) * 4;
    bg_pix[off_8_8 + 0] = 255;
    bg_pix[off_8_8 + 3] = 255;
    const off_10_10: usize = (10 * 16 + 10) * 4;
    bg_pix[off_10_10 + 2] = 255;
    bg_pix[off_10_10 + 3] = 255;

    const bg_fb = cpu_raster.Framebuffer.init(16, 16, &bg_pix);
    var out_fb = cpu_raster.Framebuffer.init(16, 16, &out_pix);

    var sub2_recipe: EffectRecipe = .{ .region = .{ 10, 10, 1, 1 } };
    try sub2_recipe.push(.{ .kind = .offset_uv, .p0 = 4.0, .p1 = 0.0 });
    try sub2_recipe.push(.{ .kind = .sample_backdrop });
    evalCpu(&sub2_recipe, &bg_fb, &out_fb);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_10_10 + 0]);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_10_10 + 1]);
    try std.testing.expectEqual(@as(u8, 255), out_pix[off_10_10 + 2]);
    try std.testing.expectEqual(@as(u8, 255), out_pix[off_10_10 + 3]);

    // 2. Transparent backdrop texel sampled without chroma must not overwrite opaque green destination.
    // Paint destination green at (4, 4); backdrop at (4, 4) is (0, 0, 0, 0).
    const off_4_4: usize = (4 * 16 + 4) * 4;
    out_pix[off_4_4 + 0] = 0;
    out_pix[off_4_4 + 1] = 255;
    out_pix[off_4_4 + 2] = 0;
    out_pix[off_4_4 + 3] = 255;

    var sample_only: EffectRecipe = .{ .region = .{ 4, 4, 2, 2 } };
    try sample_only.push(.{ .kind = .sample_backdrop });
    evalCpu(&sample_only, &bg_fb, &out_fb);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_4_4 + 0]);
    try std.testing.expectEqual(@as(u8, 255), out_pix[off_4_4 + 1]);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_4_4 + 2]);
    try std.testing.expectEqual(@as(u8, 255), out_pix[off_4_4 + 3]);

    // 3. `.nop`-only recipe leaves destination untouched.
    var nop_recipe: EffectRecipe = .{ .region = .{ 4, 4, 2, 2 } };
    try nop_recipe.push(.{ .kind = .nop });
    evalCpu(&nop_recipe, &bg_fb, &out_fb);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_4_4 + 0]);
    try std.testing.expectEqual(@as(u8, 255), out_pix[off_4_4 + 1]);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_4_4 + 2]);
    try std.testing.expectEqual(@as(u8, 255), out_pix[off_4_4 + 3]);

    // 4. `sdf_superellipse` with radius 0 gives full 1.0 interior coverage (not 0.5),
    // and `.mix` without a backdrop sample still produces opaque tinted color.
    var sharp_mix: EffectRecipe = .{ .region = .{ 0, 0, 12, 12 } };
    try sharp_mix.push(.{ .kind = .sdf_superellipse, .p0 = 0.0, .p1 = 4.0 });
    try sharp_mix.push(.{ .kind = .mix, .p0 = 1.0, .color = .{ 1.0, 0.0, 0.0, 1.0 } });
    evalCpu(&sharp_mix, &bg_fb, &out_fb);
    const off_6_6: usize = (6 * 16 + 6) * 4;
    try std.testing.expectEqual(@as(u8, 255), out_pix[off_6_6 + 0]);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_6_6 + 1]);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_6_6 + 2]);
    try std.testing.expectEqual(@as(u8, 255), out_pix[off_6_6 + 3]);

    // Verify all three shader emitters include the signed interior distance term.
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try emitWgsl(&sharp_mix, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "+ min(max(q.x, q.y), 0.0)") != null);
    w = std.Io.Writer.fixed(&buf);
    try emitMetal(&sharp_mix, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "+ min(max(q.x, q.y), 0.0f)") != null);
    w = std.Io.Writer.fixed(&buf);
    try emitWebGl2(&sharp_mix, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "+ min(max(q.x, q.y), 0.0)") != null);
}

test "evalCpu composites straight-alpha RGB accurately onto transparent and translucent destinations" {
    var bg_pix: [8 * 8 * 4]u8 = @splat(0);
    var out_pix: [8 * 8 * 4]u8 = @splat(0);

    // Case 1: Translucent red backdrop (255, 0, 0, 128) over transparent destination (0, 0, 0, 0)
    // must preserve straight RGB as (255, 0, 0, 128), not premultiplied (128, 0, 0, 128).
    const off_trans: usize = (2 * 8 + 2) * 4;
    bg_pix[off_trans + 0] = 255;
    bg_pix[off_trans + 1] = 0;
    bg_pix[off_trans + 2] = 0;
    bg_pix[off_trans + 3] = 128;

    // Case 2: Translucent blue backdrop (0, 0, 255, 128) over translucent red destination (255, 0, 0, 128)
    // must produce Porter-Duff straight-alpha source-over (85, 0, 170, 192).
    const off_semi: usize = (5 * 8 + 5) * 4;
    bg_pix[off_semi + 0] = 0;
    bg_pix[off_semi + 1] = 0;
    bg_pix[off_semi + 2] = 255;
    bg_pix[off_semi + 3] = 128;
    out_pix[off_semi + 0] = 255;
    out_pix[off_semi + 1] = 0;
    out_pix[off_semi + 2] = 0;
    out_pix[off_semi + 3] = 128;

    const bg_fb = cpu_raster.Framebuffer.init(8, 8, &bg_pix);
    var out_fb = cpu_raster.Framebuffer.init(8, 8, &out_pix);

    var recipe: EffectRecipe = .{ .region = .{ 0, 0, 8, 8 } };
    try recipe.push(.{ .kind = .sample_backdrop });
    evalCpu(&recipe, &bg_fb, &out_fb);

    try std.testing.expectEqual(@as(u8, 255), out_pix[off_trans + 0]);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_trans + 1]);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_trans + 2]);
    try std.testing.expectEqual(@as(u8, 128), out_pix[off_trans + 3]);

    try std.testing.expectEqual(@as(u8, 85), out_pix[off_semi + 0]);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_semi + 1]);
    try std.testing.expectEqual(@as(u8, 170), out_pix[off_semi + 2]);
    try std.testing.expectEqual(@as(u8, 192), out_pix[off_semi + 3]);
}

test "evalCpu box_blur ignores chroma offsets <= 0.01 to match emitted shaders" {
    var bg_pix: [8 * 8 * 4]u8 = @splat(0);
    var y: u32 = 0;
    while (y < 8) : (y += 1) {
        var x: u32 = 0;
        while (x < 8) : (x += 1) {
            const off: usize = (y * 8 + x) * 4;
            const v: u8 = if (x < 5) 255 else 0;
            bg_pix[off + 0] = v;
            bg_pix[off + 1] = v;
            bg_pix[off + 2] = v;
            bg_pix[off + 3] = 255;
        }
    }
    const bg_fb = cpu_raster.Framebuffer.init(8, 8, &bg_pix);
    const off_4_4: usize = (4 * 8 + 4) * 4;

    // Tiny chroma (0.005 <= 0.01) must match zero chroma and shaders: (85, 85, 85, 255).
    var tiny_out: [8 * 8 * 4]u8 = @splat(0);
    var tiny_fb = cpu_raster.Framebuffer.init(8, 8, &tiny_out);
    var tiny_recipe: EffectRecipe = .{ .region = .{ 0, 0, 8, 8 } };
    try tiny_recipe.push(.{ .kind = .offset_uv, .p0 = 4.0, .p1 = 0.005 });
    try tiny_recipe.push(.{ .kind = .box_blur, .p0 = 1.0 });
    evalCpu(&tiny_recipe, &bg_fb, &tiny_fb);
    try std.testing.expectEqual(@as(u8, 85), tiny_out[off_4_4 + 0]);
    try std.testing.expectEqual(@as(u8, 85), tiny_out[off_4_4 + 1]);
    try std.testing.expectEqual(@as(u8, 85), tiny_out[off_4_4 + 2]);
    try std.testing.expectEqual(@as(u8, 255), tiny_out[off_4_4 + 3]);

    // Chroma above threshold (0.02 > 0.01) splits red onto the white side: (170, 85, 85, 255).
    var split_out: [8 * 8 * 4]u8 = @splat(0);
    var split_fb = cpu_raster.Framebuffer.init(8, 8, &split_out);
    var split_recipe: EffectRecipe = .{ .region = .{ 0, 0, 8, 8 } };
    try split_recipe.push(.{ .kind = .offset_uv, .p0 = 4.0, .p1 = 0.02 });
    try split_recipe.push(.{ .kind = .box_blur, .p0 = 1.0 });
    evalCpu(&split_recipe, &bg_fb, &split_fb);
    try std.testing.expectEqual(@as(u8, 170), split_out[off_4_4 + 0]);
    try std.testing.expectEqual(@as(u8, 85), split_out[off_4_4 + 1]);
    try std.testing.expectEqual(@as(u8, 85), split_out[off_4_4 + 2]);
    try std.testing.expectEqual(@as(u8, 255), split_out[off_4_4 + 3]);
}
