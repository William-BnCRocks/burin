const std = @import("std");
const cpu_raster = @import("cpu_raster.zig");

pub const MAX_EFFECT_OPS: usize = 16;
pub const MAX_EFFECTS: usize = 16;
pub const MAX_EFFECT_PARAM: f32 = 16_384.0;
pub const MAX_EFFECT_COORD: f32 = 1_048_576.0;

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
    /// Radial corner darkening controlled by `p0` (strength 0..1) and `color` RGB.
    vignette = 11,
};

fn isBoundedParam(v: f32) bool {
    return std.math.isFinite(v) and @abs(v) <= MAX_EFFECT_PARAM;
}

fn isValidColor(c: [4]f32) bool {
    for (c) |v| {
        if (!std.math.isFinite(v) or v < 0.0 or v > 1.0) return false;
    }
    return true;
}

fn isValidRect(rect: [4]f32) bool {
    for (rect) |v| {
        if (!std.math.isFinite(v)) return false;
    }
    if (@abs(rect[0]) > MAX_EFFECT_COORD or @abs(rect[1]) > MAX_EFFECT_COORD) return false;
    if (rect[2] < 0.0 or rect[2] > MAX_EFFECT_COORD) return false;
    if (rect[3] < 0.0 or rect[3] > MAX_EFFECT_COORD) return false;
    if (!std.math.isFinite(rect[0] + rect[2]) or !std.math.isFinite(rect[1] + rect[3])) return false;
    return true;
}

fn clampFinite(val: f32, lo: f32, hi: f32) f32 {
    if (std.math.isNan(val)) return lo;
    return std.math.clamp(val, lo, hi);
}

fn formatF32Literal(buf: *[128]u8, value: f32, comptime suffix: []const u8) []const u8 {
    const clean: f32 = if (value == 0.0) 0.0 else value;
    const base = std.fmt.bufPrint(buf[0 .. buf.len - 4], "{d}", .{clean}) catch unreachable;
    var len = base.len;
    if (std.mem.indexOfAny(u8, base, ".eE") == null) {
        buf[len] = '.';
        buf[len + 1] = '0';
        len += 2;
    }
    if (suffix.len > 0) {
        @memcpy(buf[len .. len + suffix.len], suffix);
        len += suffix.len;
    }
    return buf[0..len];
}

pub const EffectOp = struct {
    kind: OpKind = .nop,
    p0: f32 = 0.0,
    p1: f32 = 0.0,
    p2: f32 = 0.0,
    p3: f32 = 0.0,
    color: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 },

    pub fn isValid(self: *const EffectOp) bool {
        if (!isBoundedParam(self.p0) or !isBoundedParam(self.p1) or
            !isBoundedParam(self.p2) or !isBoundedParam(self.p3))
        {
            return false;
        }
        if (!isValidColor(self.color)) return false;
        if (self.kind == .sdf_superellipse and (self.p0 < 0.0 or self.p1 < 0.0 or self.p1 > 16.0)) return false;
        if (self.kind == .vignette and (self.p0 < 0.0 or self.p0 > 1.0)) return false;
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
    /// Corner radius (px) applied as the region mask across CPU and all shader emitters.
    corner_radius: f32 = 0.0,

    pub fn push(self: *EffectRecipe, op: EffectOp) error{ RecipeFull, InvalidEffectOp }!void {
        if (!op.isValid()) return error.InvalidEffectOp;
        if (self.len >= MAX_EFFECT_OPS) return error.RecipeFull;
        self.ops[self.len] = op;
        self.len += 1;
    }

    pub fn slice(self: *const EffectRecipe) []const EffectOp {
        if (self.len > MAX_EFFECT_OPS) @panic("EffectRecipe.len exceeds MAX_EFFECT_OPS");
        return self.ops[0..self.len];
    }

    pub fn isValid(self: *const EffectRecipe) bool {
        if (self.len > MAX_EFFECT_OPS) return false;
        if (!std.math.isFinite(self.corner_radius) or self.corner_radius < 0.0 or self.corner_radius > MAX_EFFECT_PARAM) {
            return false;
        }
        if (!isValidRect(self.region)) return false;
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
        if (!isValidRect(region) or !isValidColor(tint_rgba)) return error.InvalidEffectRecipe;
        if (!isBoundedParam(corner_radius) or !isBoundedParam(blur_px) or
            !isBoundedParam(refract_px) or !isBoundedParam(chroma_px) or
            !isBoundedParam(rim_strength))
        {
            return error.InvalidEffectRecipe;
        }
        const clamped_radius = @max(0.0, corner_radius);
        var r: EffectRecipe = .{
            .region = region,
            .corner_radius = clamped_radius,
        };
        r.push(.{ .kind = .sdf_superellipse, .p0 = clamped_radius, .p1 = 4.0 }) catch return error.InvalidEffectRecipe;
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
        if (!isValidRect(region) or !isValidColor(tint_rgba)) return error.InvalidEffectRecipe;
        if (!isBoundedParam(cell_px) or !isBoundedParam(shear_px) or !isBoundedParam(chroma_px)) {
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

    /// Recipe 3: Opaque multi-stop vertical marketing poster backdrop with optional multiply tint and film grain.
    /// Both `top_rgba` and `bottom_rgba` must be opaque (`alpha == 1.0`); non-opaque endpoints return
    /// `error.InvalidEffectRecipe` instead of silently discarding alpha.
    /// Compiles identically to WGSL, Metal, WebGL2, and deterministic CPU evaluation.
    pub fn posterBackdrop(
        region: [4]f32,
        top_rgba: [4]f32,
        bottom_rgba: [4]f32,
        multiply_rgb: ?[3]f32,
        grain_strength: f32,
    ) error{InvalidEffectRecipe}!EffectRecipe {
        if (!isValidRect(region) or !isValidColor(top_rgba) or !isValidColor(bottom_rgba)) {
            return error.InvalidEffectRecipe;
        }
        if (top_rgba[3] != 1.0 or bottom_rgba[3] != 1.0) {
            return error.InvalidEffectRecipe;
        }
        if (!isBoundedParam(grain_strength) or grain_strength < 0.0) {
            return error.InvalidEffectRecipe;
        }
        var r: EffectRecipe = .{
            .region = region,
            .corner_radius = 0.0,
        };
        r.push(.{ .kind = .mix, .p0 = 1.0, .color = .{ top_rgba[0], top_rgba[1], top_rgba[2], 1.0 } }) catch return error.InvalidEffectRecipe;
        r.push(.{ .kind = .gradient_stop, .color = .{ bottom_rgba[0], bottom_rgba[1], bottom_rgba[2], 1.0 } }) catch return error.InvalidEffectRecipe;
        if (multiply_rgb) |mul| {
            const mul_rgba: [4]f32 = .{ mul[0], mul[1], mul[2], 1.0 };
            if (!isValidColor(mul_rgba)) return error.InvalidEffectRecipe;
            r.push(.{ .kind = .blend_multiply, .color = mul_rgba }) catch return error.InvalidEffectRecipe;
        }
        if (grain_strength > 0.0) {
            r.push(.{ .kind = .grain, .p0 = grain_strength }) catch return error.InvalidEffectRecipe;
        }
        if (!r.isValid()) return error.InvalidEffectRecipe;
        return r;
    }

    /// Builds a radial corner-darkening vignette recipe for `ViewportCamera` framing.
    /// `strength` must be finite in `[0.0, 1.0]`, and `tint_rgb` sets the edge darkening color.
    pub fn cameraVignette(
        region: [4]f32,
        strength: f32,
        tint_rgb: [3]f32,
    ) error{InvalidEffectRecipe}!EffectRecipe {
        if (!isBoundedParam(strength) or strength < 0.0 or strength > 1.0) {
            return error.InvalidEffectRecipe;
        }
        const tint_rgba: [4]f32 = .{ tint_rgb[0], tint_rgb[1], tint_rgb[2], 1.0 };
        if (!isValidColor(tint_rgba)) return error.InvalidEffectRecipe;
        var r: EffectRecipe = .{
            .region = region,
            .corner_radius = 0.0,
        };
        r.push(.{ .kind = .vignette, .p0 = strength, .color = tint_rgba }) catch return error.InvalidEffectRecipe;
        if (!r.isValid()) return error.InvalidEffectRecipe;
        return r;
    }
};

/// Emits a WGSL fragment shader snippet (including backdrop texel-fetch helpers and
/// `eval_effect_recipe`) for `recipe`. Expects host binding `backdrop_tex: texture_2d<f32>`
/// in the enclosing shader module.
pub fn emitWgsl(recipe: *const EffectRecipe, writer: anytype) !void {
    if (!recipe.isValid()) return error.InvalidEffectRecipe;
    try writer.writeAll(
        \\fn sample_backdrop_texel(uv: vec2<f32>, vp: vec2<f32>) -> vec4<f32> {
        \\    let max_xy = max(vp - vec2<f32>(1.0), vec2<f32>(0.0));
        \\    let coord = vec2<i32>(clamp(floor(uv), vec2<f32>(0.0), max_xy));
        \\    return textureLoad(backdrop_tex, coord, 0);
        \\}
        \\
        \\fn sample_backdrop_chroma(uv: vec2<f32>, vp: vec2<f32>, chroma: f32) -> vec4<f32> {
        \\    if (abs(chroma) > 0.01) {
        \\        let sr = sample_backdrop_texel(uv - vec2<f32>(chroma, 0.0), vp);
        \\        let sg = sample_backdrop_texel(uv, vp);
        \\        let sb = sample_backdrop_texel(uv + vec2<f32>(chroma, 0.0), vp);
        \\        let a = (sr.a + sg.a + sb.a) / 3.0;
        \\        if (a <= 1e-6) {
        \\            return vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\        }
        \\        let rgb = clamp(vec3<f32>(sr.r * sr.a, sg.g * sg.a, sb.b * sb.a) / a, vec3<f32>(0.0), vec3<f32>(1.0));
        \\        return vec4<f32>(rgb, a);
        \\    }
        \\    return sample_backdrop_texel(uv, vp);
        \\}
        \\
        \\fn sample_backdrop_blur(uv: vec2<f32>, vp: vec2<f32>, radius: f32, chroma: f32) -> vec4<f32> {
        \\    let r = max(1.0, radius);
        \\    var acc_rgb = vec3<f32>(0.0);
        \\    var acc_a = 0.0;
        \\    for (var dy: i32 = -1; dy <= 1; dy = dy + 1) {
        \\        for (var dx: i32 = -1; dx <= 1; dx = dx + 1) {
        \\            let tap = uv + vec2<f32>(f32(dx) * r, f32(dy) * r);
        \\            let s = sample_backdrop_chroma(tap, vp, chroma);
        \\            acc_rgb = acc_rgb + s.rgb * s.a;
        \\            acc_a = acc_a + s.a;
        \\        }
        \\    }
        \\    if (acc_a <= 1e-6) {
        \\        return vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\    }
        \\    return vec4<f32>(acc_rgb / acc_a, acc_a / 9.0);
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
    var b0: [128]u8 = undefined;
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    var b3: [128]u8 = undefined;
    if (recipe.corner_radius > 0.0) {
        const cr = formatF32Literal(&b0, recipe.corner_radius, "");
        try writer.print(
            "    {{ let q = abs(local) - (half_sz - vec2<f32>({s})); let d = length(max(q, vec2<f32>(0.0))) + min(max(q.x, q.y), 0.0) - {s}; mask = min(mask, clamp(0.5 - d, 0.0, 1.0)); }}\n",
            .{ cr, cr },
        );
    }
    for (recipe.slice()) |op| {
        switch (op.kind) {
            .nop => {},
            .sdf_superellipse => {
                const rad = formatF32Literal(&b0, op.p0, "");
                if (op.p1 > 2.0) {
                    const n_clamped = std.math.clamp(op.p1, 2.0, 8.0);
                    const n_lit = formatF32Literal(&b1, n_clamped, "");
                    const inv_n_lit = formatF32Literal(&b2, 1.0 / n_clamped, "");
                    try writer.print(
                        "    {{ let q = abs(local) - (half_sz - vec2<f32>({s})); let o = max(q, vec2<f32>(0.0)); let m = max(o.x, o.y); var cd = 0.0; if (m > 0.0) {{ let ux = o.x / m; let uy = o.y / m; var ax = 0.0; var ay = 0.0; if (ux > 0.0) {{ ax = pow(ux, {s}); }} if (uy > 0.0) {{ ay = pow(uy, {s}); }} cd = m * pow(ax + ay, {s}); }} let d = cd + min(max(q.x, q.y), 0.0) - {s}; mask = min(mask, clamp(0.5 - d, 0.0, 1.0)); }}\n",
                        .{ rad, n_lit, n_lit, inv_n_lit, rad },
                    );
                } else {
                    try writer.print(
                        "    {{ let q = abs(local) - (half_sz - vec2<f32>({s})); let d = length(max(q, vec2<f32>(0.0))) + min(max(q.x, q.y), 0.0) - {s}; mask = min(mask, clamp(0.5 - d, 0.0, 1.0)); }}\n",
                        .{ rad, rad },
                    );
                }
            },
            .offset_uv => try writer.print(
                "    {{ let n = local / max(half_sz, vec2<f32>(1.0)); uv = uv + n * {s}; chroma = {s}; }}\n",
                .{ formatF32Literal(&b0, op.p0, ""), formatF32Literal(&b1, op.p1, "") },
            ),
            .quantize_uv => try writer.print(
                "    {{ let cell = {s}; uv = floor(uv / cell) * cell + vec2<f32>(sin(floor(uv.y / cell)) * {s}, 0.0); }}\n",
                .{ formatF32Literal(&b0, @max(1.0, op.p0), ""), formatF32Literal(&b1, op.p1, "") },
            ),
            .sample_backdrop => if (op.p0 != 0.0) {
                try writer.print("    col = sample_backdrop_chroma(uv, vp, {s});\n", .{formatF32Literal(&b0, op.p0, "")});
            } else {
                try writer.writeAll("    col = sample_backdrop_chroma(uv, vp, chroma);\n");
            },
            .box_blur => try writer.print(
                "    col = sample_backdrop_blur(uv, vp, {s}, chroma);\n",
                .{formatF32Literal(&b0, op.p0, "")},
            ),
            .mix => try writer.print(
                "    col = mix(col, vec4<f32>({s}, {s}, {s}, 1.0), {s});\n",
                .{
                    formatF32Literal(&b0, op.color[0], ""),
                    formatF32Literal(&b1, op.color[1], ""),
                    formatF32Literal(&b2, op.color[2], ""),
                    formatF32Literal(&b3, std.math.clamp(op.p0, 0.0, 1.0), ""),
                },
            ),
            .rim_specular => try writer.print(
                "    {{ let rim = smoothstep(0.7, 1.0, length(local / max(half_sz, vec2<f32>(1.0)))); col = vec4<f32>(clamp(col.rgb + vec3<f32>(rim * {s}), vec3<f32>(0.0), vec3<f32>(1.0)), col.a); }}\n",
                .{formatF32Literal(&b0, op.p0, "")},
            ),
            .blend_multiply => try writer.print(
                "    col = vec4<f32>(col.rgb * vec3<f32>({s}, {s}, {s}), col.a);\n",
                .{
                    formatF32Literal(&b0, op.color[0], ""),
                    formatF32Literal(&b1, op.color[1], ""),
                    formatF32Literal(&b2, op.color[2], ""),
                },
            ),
            .grain => try writer.print(
                "    {{ let g = (fract(sin(dot(px, vec2<f32>(12.9898, 78.233))) * 43758.5453) - 0.5) * {s}; col = vec4<f32>(clamp(col.rgb + vec3<f32>(g), vec3<f32>(0.0), vec3<f32>(1.0)), col.a); }}\n",
                .{formatF32Literal(&b0, op.p0, "")},
            ),
            .gradient_stop => try writer.print(
                "    col = mix(col, vec4<f32>({s}, {s}, {s}, 1.0), clamp((px.y - rect.y) / max(rect.w, 1.0), 0.0, 1.0));\n",
                .{
                    formatF32Literal(&b0, op.color[0], ""),
                    formatF32Literal(&b1, op.color[1], ""),
                    formatF32Literal(&b2, op.color[2], ""),
                },
            ),
            .vignette => try writer.print(
                "    {{ let v_n = local / max(half_sz, vec2<f32>(1.0)); let v_f = clamp(dot(v_n, v_n) * 0.5 * {s}, 0.0, 1.0); if (v_f > 0.0) {{ let v_w = select(v_f, 1.0, col.a <= 1e-6); col = vec4<f32>(mix(col.rgb, vec3<f32>({s}, {s}, {s}), v_w), col.a * (1.0 - v_f) + v_f); }} }}\n",
                .{
                    formatF32Literal(&b0, op.p0, ""),
                    formatF32Literal(&b1, op.color[0], ""),
                    formatF32Literal(&b2, op.color[1], ""),
                    formatF32Literal(&b3, op.color[2], ""),
                },
            ),
        }
    }
    try writer.writeAll("    return vec4<f32>(col.rgb, col.a * mask);\n}\n");
}

/// Emits a Metal MSL fragment shader snippet (including backdrop texel-read helpers and
/// `eval_effect_recipe`) for `recipe`. The caller supplies `backdrop_tex`.
pub fn emitMetal(recipe: *const EffectRecipe, writer: anytype) !void {
    if (!recipe.isValid()) return error.InvalidEffectRecipe;
    try writer.writeAll(
        \\static inline float4 sample_backdrop_texel(texture2d<float> backdrop_tex, float2 uv, float2 vp) {
        \\    float2 max_xy = max(vp - float2(1.0f), float2(0.0f));
        \\    uint2 coord = uint2(clamp(floor(uv), float2(0.0f), max_xy));
        \\    return backdrop_tex.read(coord, 0);
        \\}
        \\
        \\static inline float4 sample_backdrop_chroma(texture2d<float> backdrop_tex, float2 uv, float2 vp, float chroma) {
        \\    if (abs(chroma) > 0.01f) {
        \\        float4 sr = sample_backdrop_texel(backdrop_tex, uv - float2(chroma, 0.0f), vp);
        \\        float4 sg = sample_backdrop_texel(backdrop_tex, uv, vp);
        \\        float4 sb = sample_backdrop_texel(backdrop_tex, uv + float2(chroma, 0.0f), vp);
        \\        float a = (sr.a + sg.a + sb.a) / 3.0f;
        \\        if (a <= 1e-6f) {
        \\            return float4(0.0f);
        \\        }
        \\        float3 rgb = clamp(float3(sr.r * sr.a, sg.g * sg.a, sb.b * sb.a) / a, 0.0f, 1.0f);
        \\        return float4(rgb, a);
        \\    }
        \\    return sample_backdrop_texel(backdrop_tex, uv, vp);
        \\}
        \\
        \\static inline float4 sample_backdrop_blur(texture2d<float> backdrop_tex, float2 uv, float2 vp, float radius, float chroma) {
        \\    float r = max(1.0f, radius);
        \\    float3 acc_rgb = float3(0.0f);
        \\    float acc_a = 0.0f;
        \\    for (int dy = -1; dy <= 1; ++dy) {
        \\        for (int dx = -1; dx <= 1; ++dx) {
        \\            float2 tap = uv + float2(float(dx) * r, float(dy) * r);
        \\            float4 s = sample_backdrop_chroma(backdrop_tex, tap, vp, chroma);
        \\            acc_rgb += s.rgb * s.a;
        \\            acc_a += s.a;
        \\        }
        \\    }
        \\    if (acc_a <= 1e-6f) {
        \\        return float4(0.0f);
        \\    }
        \\    return float4(acc_rgb / acc_a, acc_a / 9.0f);
        \\}
        \\
        \\static inline float4 eval_effect_recipe(texture2d<float> backdrop_tex, float2 px, float4 rect, float2 vp) {
        \\    float2 uv = px;
        \\    float mask = 1.0f;
        \\    float chroma = 0.0f;
        \\    float4 col = float4(0.0f);
        \\    float2 half_sz = rect.zw * 0.5f;
        \\    float2 local = px - (rect.xy + half_sz);
        \\
    );
    var b0: [128]u8 = undefined;
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    var b3: [128]u8 = undefined;
    if (recipe.corner_radius > 0.0) {
        const cr = formatF32Literal(&b0, recipe.corner_radius, "f");
        try writer.print(
            "    {{ float2 q = abs(local) - (half_sz - float2({s})); float d = length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - {s}; mask = min(mask, clamp(0.5f - d, 0.0f, 1.0f)); }}\n",
            .{ cr, cr },
        );
    }
    for (recipe.slice()) |op| {
        switch (op.kind) {
            .nop => {},
            .sdf_superellipse => {
                const rad = formatF32Literal(&b0, op.p0, "f");
                if (op.p1 > 2.0) {
                    const n_clamped = std.math.clamp(op.p1, 2.0, 8.0);
                    const n_lit = formatF32Literal(&b1, n_clamped, "f");
                    const inv_n_lit = formatF32Literal(&b2, 1.0 / n_clamped, "f");
                    try writer.print(
                        "    {{ float2 q = abs(local) - (half_sz - float2({s})); float2 o = max(q, float2(0.0f)); float m = max(o.x, o.y); float cd = 0.0f; if (m > 0.0f) {{ float ux = o.x / m; float uy = o.y / m; float ax = (ux > 0.0f) ? pow(ux, {s}) : 0.0f; float ay = (uy > 0.0f) ? pow(uy, {s}) : 0.0f; cd = m * pow(ax + ay, {s}); }} float d = cd + min(max(q.x, q.y), 0.0f) - {s}; mask = min(mask, clamp(0.5f - d, 0.0f, 1.0f)); }}\n",
                        .{ rad, n_lit, n_lit, inv_n_lit, rad },
                    );
                } else {
                    try writer.print(
                        "    {{ float2 q = abs(local) - (half_sz - float2({s})); float d = length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - {s}; mask = min(mask, clamp(0.5f - d, 0.0f, 1.0f)); }}\n",
                        .{ rad, rad },
                    );
                }
            },
            .offset_uv => try writer.print(
                "    {{ float2 n = local / max(half_sz, float2(1.0f)); uv += n * {s}; chroma = {s}; }}\n",
                .{ formatF32Literal(&b0, op.p0, "f"), formatF32Literal(&b1, op.p1, "f") },
            ),
            .quantize_uv => try writer.print(
                "    {{ float cell = {s}; uv = floor(uv / cell) * cell + float2(sin(floor(uv.y / cell)) * {s}, 0.0f); }}\n",
                .{ formatF32Literal(&b0, @max(1.0, op.p0), "f"), formatF32Literal(&b1, op.p1, "f") },
            ),
            .sample_backdrop => if (op.p0 != 0.0) {
                try writer.print("    col = sample_backdrop_chroma(backdrop_tex, uv, vp, {s});\n", .{formatF32Literal(&b0, op.p0, "f")});
            } else {
                try writer.writeAll("    col = sample_backdrop_chroma(backdrop_tex, uv, vp, chroma);\n");
            },
            .box_blur => try writer.print(
                "    col = sample_backdrop_blur(backdrop_tex, uv, vp, {s}, chroma);\n",
                .{formatF32Literal(&b0, op.p0, "f")},
            ),
            .mix => try writer.print(
                "    col = mix(col, float4({s}, {s}, {s}, 1.0f), {s});\n",
                .{
                    formatF32Literal(&b0, op.color[0], "f"),
                    formatF32Literal(&b1, op.color[1], "f"),
                    formatF32Literal(&b2, op.color[2], "f"),
                    formatF32Literal(&b3, std.math.clamp(op.p0, 0.0, 1.0), "f"),
                },
            ),
            .rim_specular => try writer.print(
                "    {{ float rim = smoothstep(0.7f, 1.0f, length(local / max(half_sz, float2(1.0f)))); col.rgb = clamp(col.rgb + float3(rim * {s}), 0.0f, 1.0f); }}\n",
                .{formatF32Literal(&b0, op.p0, "f")},
            ),
            .blend_multiply => try writer.print(
                "    col.rgb *= float3({s}, {s}, {s});\n",
                .{
                    formatF32Literal(&b0, op.color[0], "f"),
                    formatF32Literal(&b1, op.color[1], "f"),
                    formatF32Literal(&b2, op.color[2], "f"),
                },
            ),
            .grain => try writer.print(
                "    {{ float g = (fract(sin(dot(px, float2(12.9898f, 78.233f))) * 43758.5453f) - 0.5f) * {s}; col.rgb = clamp(col.rgb + float3(g), 0.0f, 1.0f); }}\n",
                .{formatF32Literal(&b0, op.p0, "f")},
            ),
            .gradient_stop => try writer.print(
                "    col = mix(col, float4({s}, {s}, {s}, 1.0f), clamp((px.y - rect.y) / max(rect.w, 1.0f), 0.0f, 1.0f));\n",
                .{
                    formatF32Literal(&b0, op.color[0], "f"),
                    formatF32Literal(&b1, op.color[1], "f"),
                    formatF32Literal(&b2, op.color[2], "f"),
                },
            ),
            .vignette => try writer.print(
                "    {{ float2 v_n = local / max(half_sz, float2(1.0f)); float v_f = clamp(dot(v_n, v_n) * 0.5f * {s}, 0.0f, 1.0f); if (v_f > 0.0f) {{ float v_w = (col.a <= 1e-6f) ? 1.0f : v_f; col = float4(mix(col.rgb, float3({s}, {s}, {s}), v_w), col.a * (1.0f - v_f) + v_f); }} }}\n",
                .{
                    formatF32Literal(&b0, op.p0, "f"),
                    formatF32Literal(&b1, op.color[0], "f"),
                    formatF32Literal(&b2, op.color[1], "f"),
                    formatF32Literal(&b3, op.color[2], "f"),
                },
            ),
        }
    }
    try writer.writeAll("    return float4(col.rgb, col.a * mask);\n}\n");
}

/// Emits a WebGL2 GLSL ES 3.00 fragment shader snippet (including backdrop texel-fetch helpers and
/// `evalEffectRecipe`) for `recipe`. The caller supplies `sampler2D backdrop_tex`.
pub fn emitWebGl2(recipe: *const EffectRecipe, writer: anytype) !void {
    if (!recipe.isValid()) return error.InvalidEffectRecipe;
    try writer.writeAll(
        \\vec4 sampleBackdropTexel(sampler2D backdrop_tex, vec2 uv, vec2 vp) {
        \\    vec2 max_xy = max(vp - vec2(1.0), vec2(0.0));
        \\    ivec2 coord = ivec2(clamp(floor(uv), vec2(0.0), max_xy));
        \\    return texelFetch(backdrop_tex, coord, 0);
        \\}
        \\
        \\vec4 sampleBackdropChroma(sampler2D backdrop_tex, vec2 uv, vec2 vp, float chroma) {
        \\    if (abs(chroma) > 0.01) {
        \\        vec4 sr = sampleBackdropTexel(backdrop_tex, uv - vec2(chroma, 0.0), vp);
        \\        vec4 sg = sampleBackdropTexel(backdrop_tex, uv, vp);
        \\        vec4 sb = sampleBackdropTexel(backdrop_tex, uv + vec2(chroma, 0.0), vp);
        \\        float a = (sr.a + sg.a + sb.a) / 3.0;
        \\        if (a <= 1e-6) {
        \\            return vec4(0.0);
        \\        }
        \\        vec3 rgb = clamp(vec3(sr.r * sr.a, sg.g * sg.a, sb.b * sb.a) / a, 0.0, 1.0);
        \\        return vec4(rgb, a);
        \\    }
        \\    return sampleBackdropTexel(backdrop_tex, uv, vp);
        \\}
        \\
        \\vec4 sampleBackdropBlur(sampler2D backdrop_tex, vec2 uv, vec2 vp, float radius, float chroma) {
        \\    float r = max(1.0, radius);
        \\    vec3 acc_rgb = vec3(0.0);
        \\    float acc_a = 0.0;
        \\    for (int dy = -1; dy <= 1; ++dy) {
        \\        for (int dx = -1; dx <= 1; ++dx) {
        \\            vec2 tap = uv + vec2(float(dx) * r, float(dy) * r);
        \\            vec4 s = sampleBackdropChroma(backdrop_tex, tap, vp, chroma);
        \\            acc_rgb += s.rgb * s.a;
        \\            acc_a += s.a;
        \\        }
        \\    }
        \\    if (acc_a <= 1e-6) {
        \\        return vec4(0.0);
        \\    }
        \\    return vec4(acc_rgb / acc_a, acc_a / 9.0);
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
    var b0: [128]u8 = undefined;
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    var b3: [128]u8 = undefined;
    if (recipe.corner_radius > 0.0) {
        const cr = formatF32Literal(&b0, recipe.corner_radius, "");
        try writer.print(
            "    {{ vec2 q = abs(local) - (half_sz - vec2({s})); float d = length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - {s}; mask = min(mask, clamp(0.5 - d, 0.0, 1.0)); }}\n",
            .{ cr, cr },
        );
    }
    for (recipe.slice()) |op| {
        switch (op.kind) {
            .nop => {},
            .sdf_superellipse => {
                const rad = formatF32Literal(&b0, op.p0, "");
                if (op.p1 > 2.0) {
                    const n_clamped = std.math.clamp(op.p1, 2.0, 8.0);
                    const n_lit = formatF32Literal(&b1, n_clamped, "");
                    const inv_n_lit = formatF32Literal(&b2, 1.0 / n_clamped, "");
                    try writer.print(
                        "    {{ vec2 q = abs(local) - (half_sz - vec2({s})); vec2 o = max(q, vec2(0.0)); float m = max(o.x, o.y); float cd = 0.0; if (m > 0.0) {{ float ux = o.x / m; float uy = o.y / m; float ax = (ux > 0.0) ? pow(ux, {s}) : 0.0; float ay = (uy > 0.0) ? pow(uy, {s}) : 0.0; cd = m * pow(ax + ay, {s}); }} float d = cd + min(max(q.x, q.y), 0.0) - {s}; mask = min(mask, clamp(0.5 - d, 0.0, 1.0)); }}\n",
                        .{ rad, n_lit, n_lit, inv_n_lit, rad },
                    );
                } else {
                    try writer.print(
                        "    {{ vec2 q = abs(local) - (half_sz - vec2({s})); float d = length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - {s}; mask = min(mask, clamp(0.5 - d, 0.0, 1.0)); }}\n",
                        .{ rad, rad },
                    );
                }
            },
            .offset_uv => try writer.print(
                "    {{ vec2 n = local / max(half_sz, vec2(1.0)); uv += n * {s}; chroma = {s}; }}\n",
                .{ formatF32Literal(&b0, op.p0, ""), formatF32Literal(&b1, op.p1, "") },
            ),
            .quantize_uv => try writer.print(
                "    {{ float cell = {s}; uv = floor(uv / cell) * cell + vec2(sin(floor(uv.y / cell)) * {s}, 0.0); }}\n",
                .{ formatF32Literal(&b0, @max(1.0, op.p0), ""), formatF32Literal(&b1, op.p1, "") },
            ),
            .sample_backdrop => if (op.p0 != 0.0) {
                try writer.print("    col = sampleBackdropChroma(backdrop_tex, uv, vp, {s});\n", .{formatF32Literal(&b0, op.p0, "")});
            } else {
                try writer.writeAll("    col = sampleBackdropChroma(backdrop_tex, uv, vp, chroma);\n");
            },
            .box_blur => try writer.print(
                "    col = sampleBackdropBlur(backdrop_tex, uv, vp, {s}, chroma);\n",
                .{formatF32Literal(&b0, op.p0, "")},
            ),
            .mix => try writer.print(
                "    col = mix(col, vec4({s}, {s}, {s}, 1.0), {s});\n",
                .{
                    formatF32Literal(&b0, op.color[0], ""),
                    formatF32Literal(&b1, op.color[1], ""),
                    formatF32Literal(&b2, op.color[2], ""),
                    formatF32Literal(&b3, std.math.clamp(op.p0, 0.0, 1.0), ""),
                },
            ),
            .rim_specular => try writer.print(
                "    {{ float rim = smoothstep(0.7, 1.0, length(local / max(half_sz, vec2(1.0)))); col.rgb = clamp(col.rgb + vec3(rim * {s}), 0.0, 1.0); }}\n",
                .{formatF32Literal(&b0, op.p0, "")},
            ),
            .blend_multiply => try writer.print(
                "    col.rgb *= vec3({s}, {s}, {s});\n",
                .{
                    formatF32Literal(&b0, op.color[0], ""),
                    formatF32Literal(&b1, op.color[1], ""),
                    formatF32Literal(&b2, op.color[2], ""),
                },
            ),
            .grain => try writer.print(
                "    {{ float g = (fract(sin(dot(px, vec2(12.9898, 78.233))) * 43758.5453) - 0.5) * {s}; col.rgb = clamp(col.rgb + vec3(g), 0.0, 1.0); }}\n",
                .{formatF32Literal(&b0, op.p0, "")},
            ),
            .gradient_stop => try writer.print(
                "    col = mix(col, vec4({s}, {s}, {s}, 1.0), clamp((px.y - rect.y) / max(rect.w, 1.0), 0.0, 1.0));\n",
                .{
                    formatF32Literal(&b0, op.color[0], ""),
                    formatF32Literal(&b1, op.color[1], ""),
                    formatF32Literal(&b2, op.color[2], ""),
                },
            ),
            .vignette => try writer.print(
                "    {{ vec2 v_n = local / max(half_sz, vec2(1.0)); float v_f = clamp(dot(v_n, v_n) * 0.5 * {s}, 0.0, 1.0); if (v_f > 0.0) {{ float v_w = (col.a <= 1e-6) ? 1.0 : v_f; col = vec4(mix(col.rgb, vec3({s}, {s}, {s}), v_w), col.a * (1.0 - v_f) + v_f); }} }}\n",
                .{
                    formatF32Literal(&b0, op.p0, ""),
                    formatF32Literal(&b1, op.color[0], ""),
                    formatF32Literal(&b2, op.color[1], ""),
                    formatF32Literal(&b3, op.color[2], ""),
                },
            ),
        }
    }
    try writer.writeAll("    return vec4(col.rgb, col.a * mask);\n}\n");
}

fn sampleNearest(fb: *const cpu_raster.Framebuffer, fx: f32, fy: f32) [4]f32 {
    const max_x: f32 = @floatFromInt(fb.width - 1);
    const max_y: f32 = @floatFromInt(fb.height - 1);
    const ix: u32 = @intFromFloat(clampFinite(@floor(fx), 0.0, max_x));
    const iy: u32 = @intFromFloat(clampFinite(@floor(fy), 0.0, max_y));
    const off: usize = (@as(usize, iy) * @as(usize, fb.width) + @as(usize, ix)) * 4;
    return .{
        @as(f32, @floatFromInt(fb.pixels[off])) / 255.0,
        @as(f32, @floatFromInt(fb.pixels[off + 1])) / 255.0,
        @as(f32, @floatFromInt(fb.pixels[off + 2])) / 255.0,
        @as(f32, @floatFromInt(fb.pixels[off + 3])) / 255.0,
    };
}

fn sampleBackdropChroma(fb: *const cpu_raster.Framebuffer, uv_x: f32, uv_y: f32, chroma: f32) [4]f32 {
    if (@abs(chroma) > 0.01) {
        const sr = sampleNearest(fb, uv_x - chroma, uv_y);
        const sg = sampleNearest(fb, uv_x, uv_y);
        const sb = sampleNearest(fb, uv_x + chroma, uv_y);
        const a = (sr[3] + sg[3] + sb[3]) / 3.0;
        if (a <= 1e-6) return .{ 0.0, 0.0, 0.0, 0.0 };
        return .{
            clampFinite((sr[0] * sr[3]) / a, 0.0, 1.0),
            clampFinite((sg[1] * sg[3]) / a, 0.0, 1.0),
            clampFinite((sb[2] * sb[3]) / a, 0.0, 1.0),
            clampFinite(a, 0.0, 1.0),
        };
    }
    return sampleNearest(fb, uv_x, uv_y);
}

fn evalRoundedRectMask(lx: f32, ly: f32, half_w: f32, half_h: f32, rad: f32) f32 {
    const qx = @abs(lx) - (half_w - rad);
    const qy = @abs(ly) - (half_h - rad);
    const ox = @max(qx, 0.0);
    const oy = @max(qy, 0.0);
    const d = @sqrt(ox * ox + oy * oy) + @min(@max(qx, qy), 0.0) - rad;
    return clampFinite(0.5 - d, 0.0, 1.0);
}

fn evalSuperellipseMask(lx: f32, ly: f32, half_w: f32, half_h: f32, rad: f32, exp_n: f32) f32 {
    if (exp_n <= 2.0) return evalRoundedRectMask(lx, ly, half_w, half_h, rad);
    const n = std.math.clamp(exp_n, 2.0, 8.0);
    const qx = @abs(lx) - (half_w - rad);
    const qy = @abs(ly) - (half_h - rad);
    const ox = @max(qx, 0.0);
    const oy = @max(qy, 0.0);
    const m = @max(ox, oy);
    const cd: f32 = if (m > 0.0) blk: {
        const ux = ox / m;
        const uy = oy / m;
        const ax: f32 = if (ux > 0.0) std.math.pow(f32, ux, n) else 0.0;
        const ay: f32 = if (uy > 0.0) std.math.pow(f32, uy, n) else 0.0;
        break :blk m * std.math.pow(f32, ax + ay, 1.0 / n);
    } else 0.0;
    const d = cd + @min(@max(qx, qy), 0.0) - rad;
    return clampFinite(0.5 - d, 0.0, 1.0);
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
/// `backdrop` and `out_fb` must have identical dimensions, sufficient pixel capacity, and
/// non-overlapping pixel storage in all build modes.
pub fn evalRegion(
    recipe: *const EffectRecipe,
    backdrop: *const cpu_raster.Framebuffer,
    out_fb: *cpu_raster.Framebuffer,
) void {
    if (backdrop.width != out_fb.width or backdrop.height != out_fb.height) {
        @panic("effect_ir.evalRegion requires identical backdrop and out_fb dimensions");
    }
    if (slicesOverlap(backdrop.pixels, out_fb.pixels)) {
        @panic("effect_ir.evalRegion requires non-overlapping backdrop and out_fb buffers");
    }
    const required_bytes: usize = @as(usize, backdrop.width) * @as(usize, backdrop.height) * 4;
    if (backdrop.pixels.len < required_bytes or out_fb.pixels.len < required_bytes) {
        @panic("effect_ir.evalRegion requires pixel buffers covering width * height * 4 bytes");
    }
    if (backdrop.width == 0 or backdrop.height == 0) return;
    if (!recipe.isValid()) return;
    if (recipe.len == 0 or recipe.region[2] <= 0.0 or recipe.region[3] <= 0.0) return;

    const rx0: u32 = @intFromFloat(clampFinite(@floor(recipe.region[0]), 0.0, @as(f32, @floatFromInt(backdrop.width))));
    const ry0: u32 = @intFromFloat(clampFinite(@floor(recipe.region[1]), 0.0, @as(f32, @floatFromInt(backdrop.height))));
    const rx1: u32 = @intFromFloat(clampFinite(@ceil(recipe.region[0] + recipe.region[2]), 0.0, @as(f32, @floatFromInt(backdrop.width))));
    const ry1: u32 = @intFromFloat(clampFinite(@ceil(recipe.region[1] + recipe.region[3]), 0.0, @as(f32, @floatFromInt(backdrop.height))));
    if (rx0 >= rx1 or ry0 >= ry1) return;

    const half_w = recipe.region[2] * 0.5;
    const half_h = recipe.region[3] * 0.5;
    const safe_half_w = @max(half_w, 1.0);
    const safe_half_h = @max(half_h, 1.0);
    const cx = recipe.region[0] + half_w;
    const cy = recipe.region[1] + half_h;
    const ops = recipe.slice();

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
            var mask: f32 = if (recipe.corner_radius > 0.0)
                evalRoundedRectMask(lx, ly, half_w, half_h, recipe.corner_radius)
            else
                1.0;
            var chroma: f32 = 0.0;
            var col: [4]f32 = .{ 0.0, 0.0, 0.0, 0.0 };

            for (ops) |op| {
                switch (op.kind) {
                    .nop => {},
                    .sdf_superellipse => {
                        mask = @min(mask, evalSuperellipseMask(lx, ly, half_w, half_h, op.p0, op.p1));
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
                        col = sampleBackdropChroma(backdrop, uv_x, uv_y, c);
                    },
                    .box_blur => {
                        const r = @max(1.0, op.p0);
                        const taps = [_][2]f32{
                            .{ -r, -r },  .{ 0.0, -r },  .{ r, -r },
                            .{ -r, 0.0 }, .{ 0.0, 0.0 }, .{ r, 0.0 },
                            .{ -r, r },   .{ 0.0, r },   .{ r, r },
                        };
                        var acc_rgb: [3]f32 = .{ 0.0, 0.0, 0.0 };
                        var acc_a: f32 = 0.0;
                        for (taps) |t| {
                            const s = sampleBackdropChroma(backdrop, uv_x + t[0], uv_y + t[1], chroma);
                            acc_rgb[0] += s[0] * s[3];
                            acc_rgb[1] += s[1] * s[3];
                            acc_rgb[2] += s[2] * s[3];
                            acc_a += s[3];
                        }
                        if (acc_a <= 1e-6) {
                            col = .{ 0.0, 0.0, 0.0, 0.0 };
                        } else {
                            col = .{
                                clampFinite(acc_rgb[0] / acc_a, 0.0, 1.0),
                                clampFinite(acc_rgb[1] / acc_a, 0.0, 1.0),
                                clampFinite(acc_rgb[2] / acc_a, 0.0, 1.0),
                                clampFinite(acc_a / 9.0, 0.0, 1.0),
                            };
                        }
                    },
                    .mix => {
                        const a = clampFinite(op.p0, 0.0, 1.0);
                        col[0] = col[0] * (1.0 - a) + op.color[0] * a;
                        col[1] = col[1] * (1.0 - a) + op.color[1] * a;
                        col[2] = col[2] * (1.0 - a) + op.color[2] * a;
                        col[3] = col[3] * (1.0 - a) + a;
                    },
                    .rim_specular => {
                        const nx = lx / safe_half_w;
                        const ny = ly / safe_half_h;
                        const dist = @sqrt(nx * nx + ny * ny);
                        const t = clampFinite((dist - 0.7) / 0.3, 0.0, 1.0);
                        const rim = t * t * (3.0 - 2.0 * t) * op.p0;
                        col[0] = clampFinite(col[0] + rim, 0.0, 1.0);
                        col[1] = clampFinite(col[1] + rim, 0.0, 1.0);
                        col[2] = clampFinite(col[2] + rim, 0.0, 1.0);
                    },
                    .blend_multiply => {
                        col[0] = clampFinite(col[0] * op.color[0], 0.0, 1.0);
                        col[1] = clampFinite(col[1] * op.color[1], 0.0, 1.0);
                        col[2] = clampFinite(col[2] * op.color[2], 0.0, 1.0);
                    },
                    .grain => {
                        const h = @sin(sx * 12.9898 + sy * 78.233) * 43758.5453;
                        const g = ((h - @floor(h)) - 0.5) * op.p0;
                        col[0] = clampFinite(col[0] + g, 0.0, 1.0);
                        col[1] = clampFinite(col[1] + g, 0.0, 1.0);
                        col[2] = clampFinite(col[2] + g, 0.0, 1.0);
                    },
                    .gradient_stop => {
                        const gt = clampFinite((sy - recipe.region[1]) / @max(recipe.region[3], 1.0), 0.0, 1.0);
                        col[0] = col[0] * (1.0 - gt) + op.color[0] * gt;
                        col[1] = col[1] * (1.0 - gt) + op.color[1] * gt;
                        col[2] = col[2] * (1.0 - gt) + op.color[2] * gt;
                        col[3] = col[3] * (1.0 - gt) + gt;
                    },
                    .vignette => {
                        const nx = lx / safe_half_w;
                        const ny = ly / safe_half_h;
                        const r2 = nx * nx + ny * ny;
                        const vf = clampFinite(r2 * 0.5 * op.p0, 0.0, 1.0);
                        if (vf > 0.0) {
                            const rgb_w = if (col[3] <= 1e-6) @as(f32, 1.0) else vf;
                            col[0] = col[0] * (1.0 - rgb_w) + op.color[0] * rgb_w;
                            col[1] = col[1] * (1.0 - rgb_w) + op.color[1] * rgb_w;
                            col[2] = col[2] * (1.0 - rgb_w) + op.color[2] * rgb_w;
                            col[3] = col[3] * (1.0 - vf) + vf;
                        }
                    },
                }
            }

            const eff_a = clampFinite(col[3] * mask, 0.0, 1.0);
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
            out_fb.pixels[off] = @intFromFloat(clampFinite(@round(out_r * 255.0), 0.0, 255.0));
            out_fb.pixels[off + 1] = @intFromFloat(clampFinite(@round(out_g * 255.0), 0.0, 255.0));
            out_fb.pixels[off + 2] = @intFromFloat(clampFinite(@round(out_b * 255.0), 0.0, 255.0));
            out_fb.pixels[off + 3] = @intFromFloat(clampFinite(@round(out_a * 255.0), 0.0, 255.0));
        }
    }
}

test "EffectRecipe emits WGSL/Metal/WebGL2 with integer texel fetches and chroma dispersion and evaluates deterministically" {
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
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "textureLoad(backdrop_tex, coord, 0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "fn sample_backdrop_chroma(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "fn sample_backdrop_blur(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "chroma = 1.5;") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "sample_backdrop_blur(uv, vp, 2.5, chroma)") != null);
    try std.testing.expect(!std.mem.eql(u8, w_a.buffered(), w_b.buffered()));

    w_a = std.Io.Writer.fixed(&buf_a);
    try emitMetal(&glass, &w_a);
    w_b = std.Io.Writer.fixed(&buf_b);
    try emitMetal(&glass_no_chroma, &w_b);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "backdrop_tex.read(coord, 0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "static inline float4 sample_backdrop_chroma(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "static inline float4 sample_backdrop_blur(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "chroma = 1.5f;") != null);
    try std.testing.expect(!std.mem.eql(u8, w_a.buffered(), w_b.buffered()));

    w_a = std.Io.Writer.fixed(&buf_a);
    try emitMetal(&fx, &w_a);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "sample_backdrop_chroma(") != null);

    w_a = std.Io.Writer.fixed(&buf_a);
    try emitWebGl2(&glass, &w_a);
    w_b = std.Io.Writer.fixed(&buf_b);
    try emitWebGl2(&glass_no_chroma, &w_b);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "texelFetch(backdrop_tex, coord, 0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "vec4 sampleBackdropChroma(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "vec4 sampleBackdropBlur(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "evalEffectRecipe(") != null);
    try std.testing.expect(std.mem.indexOf(u8, w_a.buffered(), "chroma = 1.5;") != null);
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

test "EffectRecipe rejects non-finite and out-of-range inputs, enforces MAX_EFFECT_OPS, and refuses invalid shader emission" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);

    var recipe: EffectRecipe = .{ .region = .{ 0, 0, 16, 16 } };
    try std.testing.expectError(error.InvalidEffectOp, recipe.push(.{ .kind = .offset_uv, .p0 = nan }));
    try std.testing.expectError(error.InvalidEffectOp, recipe.push(.{ .kind = .box_blur, .p0 = inf }));
    try std.testing.expectError(error.InvalidEffectOp, recipe.push(.{ .kind = .mix, .color = .{ 1, nan, 0, 1 } }));
    // Finite overflow-prone values and out-of-[0, 1] colors must be rejected.
    try std.testing.expectError(error.InvalidEffectOp, recipe.push(.{ .kind = .offset_uv, .p0 = 1e30 }));
    try std.testing.expectError(error.InvalidEffectOp, recipe.push(.{ .kind = .blend_multiply, .color = .{ 1e30, 1.0, 1.0, 1.0 } }));
    try std.testing.expectError(error.InvalidEffectOp, recipe.push(.{ .kind = .mix, .color = .{ -0.1, 0.5, 0.5, 1.0 } }));
    try std.testing.expectError(error.InvalidEffectOp, recipe.push(.{ .kind = .sdf_superellipse, .p0 = -1.0 }));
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

    var buf: [4096]u8 = undefined;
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

test "Shader emitters preserve full f32 precision at texel and chroma boundaries and clamp hand-authored ops" {
    var recipe: EffectRecipe = .{ .region = .{ 0, 0, 16, 16 } };
    try recipe.push(.{ .kind = .quantize_uv, .p0 = 0.0, .p1 = 2.0 });
    try recipe.push(.{ .kind = .quantize_uv, .p0 = 1.9999, .p1 = 0.0 });
    try recipe.push(.{ .kind = .offset_uv, .p0 = 1.0, .p1 = 0.0104 });
    try recipe.push(.{ .kind = .mix, .p0 = 1.5, .color = .{ 0.25, 0.5, 0.75, 1.0 } });
    try recipe.push(.{ .kind = .mix, .p0 = -0.25, .color = .{ 0.1, 0.2, 0.3, 1.0 } });

    var buf: [8192]u8 = undefined;

    var w = std.Io.Writer.fixed(&buf);
    try emitWgsl(&recipe, &w);
    const wgsl = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "let cell = 1.0;") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "let cell = 1.9999;") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "chroma = 0.0104;") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "vec4<f32>(0.25, 0.5, 0.75, 1.0), 1.0);") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "vec4<f32>(0.1, 0.2, 0.3, 1.0), 0.0);") != null);

    w = std.Io.Writer.fixed(&buf);
    try emitMetal(&recipe, &w);
    const metal = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, metal, "float cell = 1.0f;") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "float cell = 1.9999f;") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "chroma = 0.0104f;") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "float4(0.25f, 0.5f, 0.75f, 1.0f), 1.0f);") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "float4(0.1f, 0.2f, 0.3f, 1.0f), 0.0f);") != null);

    w = std.Io.Writer.fixed(&buf);
    try emitWebGl2(&recipe, &w);
    const webgl2 = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, webgl2, "float cell = 1.0;") != null);
    try std.testing.expect(std.mem.indexOf(u8, webgl2, "float cell = 1.9999;") != null);
    try std.testing.expect(std.mem.indexOf(u8, webgl2, "chroma = 0.0104;") != null);
    try std.testing.expect(std.mem.indexOf(u8, webgl2, "vec4(0.25, 0.5, 0.75, 1.0), 1.0);") != null);
    try std.testing.expect(std.mem.indexOf(u8, webgl2, "vec4(0.1, 0.2, 0.3, 1.0), 0.0);") != null);

    // CPU parity at chroma boundary (0.0104 > 0.01 triggers RGB split; 0.01 does not).
    var bg_pix: [41 * 1 * 4]u8 = @splat(0);
    var x: u32 = 0;
    while (x < 41) : (x += 1) {
        const off: usize = x * 4;
        bg_pix[off + 0] = @intCast(x * 6);
        bg_pix[off + 1] = @intCast(255 - x * 6);
        bg_pix[off + 2] = 128;
        bg_pix[off + 3] = 255;
    }
    const bg_fb = cpu_raster.Framebuffer.init(41, 1, &bg_pix);

    // On a 41x1 backdrop with quantize_uv cell=1.9999, pixel x=4 (sx=4.5) floors to
    // floor(4.5 / 1.9999) * 1.9999 = 2.0 * 1.9999 = 3.9998 -> texel 3 (not texel 4).
    var q_out: [41 * 1 * 4]u8 = @splat(0);
    var q_fb = cpu_raster.Framebuffer.init(41, 1, &q_out);
    var q_recipe: EffectRecipe = .{ .region = .{ 0, 0, 41, 1 } };
    try q_recipe.push(.{ .kind = .quantize_uv, .p0 = 1.9999, .p1 = 0.0 });
    try q_recipe.push(.{ .kind = .sample_backdrop });
    evalCpu(&q_recipe, &bg_fb, &q_fb);
    try std.testing.expectEqual(@as(u8, 3 * 6), q_out[4 * 4 + 0]);

    // Chroma 0.0104 (> 0.01) shifts red left from x=12.0 to 11.9896 -> texel 11.
    var c_out: [41 * 1 * 4]u8 = @splat(0);
    var c_fb = cpu_raster.Framebuffer.init(41, 1, &c_out);
    var c_recipe: EffectRecipe = .{ .region = .{ 0, 0, 41, 1 } };
    try c_recipe.push(.{ .kind = .quantize_uv, .p0 = 4.0, .p1 = 0.0 });
    try c_recipe.push(.{ .kind = .sample_backdrop, .p0 = 0.0104 });
    evalCpu(&c_recipe, &bg_fb, &c_fb);
    try std.testing.expectEqual(@as(u8, 11 * 6), c_out[12 * 4 + 0]);
    try std.testing.expectEqual(@as(u8, 255 - 12 * 6), c_out[12 * 4 + 1]);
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

test "EffectRecipe.corner_radius is honored uniformly across CPU and all three shader emitters" {
    var bg_pix: [16 * 16 * 4]u8 = @splat(0);
    var out_pix: [16 * 16 * 4]u8 = @splat(0);
    const bg_fb = cpu_raster.Framebuffer.init(16, 16, &bg_pix);
    var out_fb = cpu_raster.Framebuffer.init(16, 16, &out_pix);

    // Recipe sets corner_radius=6.0 directly without pushing an explicit sdf_superellipse op.
    var recipe: EffectRecipe = .{ .region = .{ 0, 0, 16, 16 }, .corner_radius = 6.0 };
    try recipe.push(.{ .kind = .mix, .p0 = 1.0, .color = .{ 1.0, 0.0, 0.0, 1.0 } });
    evalCpu(&recipe, &bg_fb, &out_fb);

    // Corner pixel (0, 0) must be masked out by corner_radius=6.0; center (8, 8) must be solid red.
    try std.testing.expectEqual(@as(u8, 0), out_pix[3]);
    const center_off: usize = (8 * 16 + 8) * 4;
    try std.testing.expectEqual(@as(u8, 255), out_pix[center_off + 0]);
    try std.testing.expectEqual(@as(u8, 255), out_pix[center_off + 3]);

    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try emitWgsl(&recipe, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "vec2<f32>(6.0)") != null);
    w = std.Io.Writer.fixed(&buf);
    try emitMetal(&recipe, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "float2(6.0f)") != null);
    w = std.Io.Writer.fixed(&buf);
    try emitWebGl2(&recipe, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "vec2(6.0)") != null);
}

test "sample_backdrop chroma split and box_blur preserve backdrop transparency" {
    var bg_pix: [8 * 8 * 4]u8 = @splat(0);
    var out_pix: [8 * 8 * 4]u8 = @splat(0);
    // Paint opaque green destination at (4, 4); backdrop is completely transparent (0, 0, 0, 0).
    const off_4_4: usize = (4 * 8 + 4) * 4;
    out_pix[off_4_4 + 0] = 0;
    out_pix[off_4_4 + 1] = 255;
    out_pix[off_4_4 + 2] = 0;
    out_pix[off_4_4 + 3] = 255;

    const bg_fb = cpu_raster.Framebuffer.init(8, 8, &bg_pix);
    var out_fb = cpu_raster.Framebuffer.init(8, 8, &out_pix);

    var chroma_recipe: EffectRecipe = .{ .region = .{ 0, 0, 8, 8 } };
    try chroma_recipe.push(.{ .kind = .sample_backdrop, .p0 = 2.0 });
    evalCpu(&chroma_recipe, &bg_fb, &out_fb);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_4_4 + 0]);
    try std.testing.expectEqual(@as(u8, 255), out_pix[off_4_4 + 1]);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_4_4 + 2]);
    try std.testing.expectEqual(@as(u8, 255), out_pix[off_4_4 + 3]);

    var blur_recipe: EffectRecipe = .{ .region = .{ 0, 0, 8, 8 } };
    try blur_recipe.push(.{ .kind = .offset_uv, .p0 = 0.0, .p1 = 1.5 });
    try blur_recipe.push(.{ .kind = .box_blur, .p0 = 1.0 });
    evalCpu(&blur_recipe, &bg_fb, &out_fb);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_4_4 + 0]);
    try std.testing.expectEqual(@as(u8, 255), out_pix[off_4_4 + 1]);
    try std.testing.expectEqual(@as(u8, 0), out_pix[off_4_4 + 2]);
    try std.testing.expectEqual(@as(u8, 255), out_pix[off_4_4 + 3]);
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

test "EffectRecipe.posterBackdrop emits valid WGSL/Metal/WebGL2 and evaluates deterministically on CPU" {
    const recipe = try EffectRecipe.posterBackdrop(
        .{ 0, 0, 16, 16 },
        .{ 0.06, 0.09, 0.18, 1.0 },
        .{ 0.16, 0.12, 0.30, 1.0 },
        .{ 0.95, 0.98, 1.0 },
        0.02,
    );
    var shader_buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&shader_buf);
    try emitWgsl(&recipe, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "eval_effect_recipe") != null);

    var m = std.Io.Writer.fixed(&shader_buf);
    try emitMetal(&recipe, &m);
    try std.testing.expect(std.mem.indexOf(u8, m.buffered(), "eval_effect_recipe") != null);

    var g = std.Io.Writer.fixed(&shader_buf);
    try emitWebGl2(&recipe, &g);
    try std.testing.expect(std.mem.indexOf(u8, g.buffered(), "evalEffectRecipe") != null or std.mem.indexOf(u8, g.buffered(), "eval_effect_recipe") != null);

    var bg_px: [16 * 16 * 4]u8 = @splat(0);
    var out_px: [16 * 16 * 4]u8 = @splat(0);
    const bg_fb = cpu_raster.Framebuffer.init(16, 16, &bg_px);
    var out_fb = cpu_raster.Framebuffer.init(16, 16, &out_px);
    evalRegion(&recipe, &bg_fb, &out_fb);
    // Bottom row must be warmer (higher R) than top row.
    const top_r = out_px[0];
    const bot_r = out_px[(15 * 16) * 4];
    try std.testing.expect(bot_r > top_r);
    try std.testing.expectError(error.InvalidEffectRecipe, EffectRecipe.posterBackdrop(.{ 0, 0, 16, 16 }, .{ 0.1, 0.2, 0.3, 0.5 }, .{ 0, 0, 0, 1 }, null, 0.0));
    try std.testing.expectError(error.InvalidEffectRecipe, EffectRecipe.posterBackdrop(.{ 0, 0, 16, 16 }, .{ 0, 0, 0, 1 }, .{ 0.1, 0.2, 0.3, 0.0 }, null, 0.0));
}

test "sdf_superellipse with exponent > 2 produces fuller continuous-curvature corners than L2 rounded rect" {
    var bg_pix: [48 * 48 * 4]u8 = @splat(0);
    var out_circle: [48 * 48 * 4]u8 = @splat(0);
    var out_squircle: [48 * 48 * 4]u8 = @splat(0);
    const bg_fb = cpu_raster.Framebuffer.init(48, 48, &bg_pix);
    var fb_circle = cpu_raster.Framebuffer.init(48, 48, &out_circle);
    var fb_squircle = cpu_raster.Framebuffer.init(48, 48, &out_squircle);

    var r_circle: EffectRecipe = .{ .region = .{ 0, 0, 48, 48 }, .corner_radius = 0.0 };
    try r_circle.push(.{ .kind = .sdf_superellipse, .p0 = 16.0, .p1 = 2.0 });
    try r_circle.push(.{ .kind = .mix, .p0 = 1.0, .color = .{ 0.2, 0.6, 1.0, 1.0 } });

    var r_squircle: EffectRecipe = .{ .region = .{ 0, 0, 48, 48 }, .corner_radius = 0.0 };
    try r_squircle.push(.{ .kind = .sdf_superellipse, .p0 = 16.0, .p1 = 5.0 });
    try r_squircle.push(.{ .kind = .mix, .p0 = 1.0, .color = .{ 0.2, 0.6, 1.0, 1.0 } });

    evalCpu(&r_circle, &bg_fb, &fb_circle);
    evalCpu(&r_squircle, &bg_fb, &fb_squircle);

    // At 45-degree corner pixel (4, 4), L2 circle (r=16) is outside (d ~ 0.97) while L5 squircle is inside.
    const diag_off: usize = (4 * 48 + 4) * 4;
    try std.testing.expect(out_squircle[diag_off + 3] > out_circle[diag_off + 3]);
    // Extreme corner (0, 0) remains clipped to transparent for both.
    try std.testing.expectEqual(@as(u8, 0), out_squircle[3]);

    // All three shader emitters must emit the Lp superellipse pow() math for p1 > 2.0.
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try emitWgsl(&r_squircle, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "pow(ax + ay,") != null);

    w = std.Io.Writer.fixed(&buf);
    try emitMetal(&r_squircle, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "pow(ax + ay,") != null);

    w = std.Io.Writer.fixed(&buf);
    try emitWebGl2(&r_squircle, &w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "pow(ax + ay,") != null);
}

test "cameraVignette emits valid WGSL/Metal/WebGL2 and darkens corners monotonically" {
    const r = try EffectRecipe.cameraVignette(.{ 0.0, 0.0, 32.0, 32.0 }, 0.65, .{ 0.02, 0.03, 0.05 });
    try std.testing.expect(r.isValid());
    try std.testing.expectEqual(@as(usize, 1), r.len);
    try std.testing.expectEqual(OpKind.vignette, r.ops[0].kind);

    var bg_pixels: [32 * 32 * 4]u8 = undefined;
    var out_pixels: [32 * 32 * 4]u8 = undefined;
    var i: usize = 0;
    while (i < bg_pixels.len) : (i += 4) {
        bg_pixels[i] = 200;
        bg_pixels[i + 1] = 200;
        bg_pixels[i + 2] = 200;
        bg_pixels[i + 3] = 255;
        out_pixels[i] = 200;
        out_pixels[i + 1] = 200;
        out_pixels[i + 2] = 200;
        out_pixels[i + 3] = 255;
    }
    const bg_fb: cpu_raster.Framebuffer = .{ .width = 32, .height = 32, .pixels = &bg_pixels };
    var out_fb: cpu_raster.Framebuffer = .{ .width = 32, .height = 32, .pixels = &out_pixels };
    evalCpu(&r, &bg_fb, &out_fb);

    const center_off = (16 * 32 + 16) * 4;
    const corner_off = 0;
    try std.testing.expect(out_pixels[center_off] >= 198);
    try std.testing.expect(out_pixels[corner_off] < 100);

    var buf: [4096]u8 = undefined;
    var w_w = std.Io.Writer.fixed(&buf);
    try emitWgsl(&r, &w_w);
    try std.testing.expect(std.mem.indexOf(u8, w_w.buffered(), "v_f") != null);

    var w_m = std.Io.Writer.fixed(&buf);
    try emitMetal(&r, &w_m);
    try std.testing.expect(std.mem.indexOf(u8, w_m.buffered(), "v_f") != null);

    var w_g = std.Io.Writer.fixed(&buf);
    try emitWebGl2(&r, &w_g);
    try std.testing.expect(std.mem.indexOf(u8, w_g.buffered(), "v_f") != null);
}

test "EffectOp.isValid rejects out-of-range vignette strength and zero-strength vignette leaves transparent RGB clean" {
    var bad: EffectRecipe = .{ .region = .{ 0, 0, 16, 16 } };
    try std.testing.expectError(error.InvalidEffectOp, bad.push(.{ .kind = .vignette, .p0 = 2.0, .color = .{ 1, 0, 0, 1 } }));
    try std.testing.expectError(error.InvalidEffectOp, bad.push(.{ .kind = .vignette, .p0 = -0.1, .color = .{ 1, 0, 0, 1 } }));

    // Zero-strength red vignette followed by 0.5 blue mix must not pollute red channel on transparent pixels.
    var r: EffectRecipe = .{ .region = .{ 0, 0, 16, 16 } };
    try r.push(.{ .kind = .vignette, .p0 = 0.0, .color = .{ 1.0, 0.0, 0.0, 1.0 } });
    try r.push(.{ .kind = .mix, .p0 = 0.5, .color = .{ 0.0, 0.0, 1.0, 1.0 } });

    var bg_pix: [16 * 16 * 4]u8 = @splat(0);
    var out_pix: [16 * 16 * 4]u8 = @splat(0);
    const bg_fb = cpu_raster.Framebuffer.init(16, 16, &bg_pix);
    var out_fb = cpu_raster.Framebuffer.init(16, 16, &out_pix);

    evalCpu(&r, &bg_fb, &out_fb);
    try std.testing.expectEqual(@as(u8, 0), out_pix[0]);
    try std.testing.expectEqual(@as(u8, 0), out_pix[1]);
    try std.testing.expect(out_pix[2] > 0);

    var buf: [4096]u8 = undefined;
    var w_w = std.Io.Writer.fixed(&buf);
    try emitWgsl(&r, &w_w);
    try std.testing.expect(std.mem.indexOf(u8, w_w.buffered(), "if (v_f > 0.0)") != null);

    var w_m = std.Io.Writer.fixed(&buf);
    try emitMetal(&r, &w_m);
    try std.testing.expect(std.mem.indexOf(u8, w_m.buffered(), "if (v_f > 0.0f)") != null);

    var w_g = std.Io.Writer.fixed(&buf);
    try emitWebGl2(&r, &w_g);
    try std.testing.expect(std.mem.indexOf(u8, w_g.buffered(), "if (v_f > 0.0)") != null);
}
