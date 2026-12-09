const std = @import("std");
const effect_ir = @import("effect_ir.zig");
const cpu_raster = @import("cpu_raster.zig");

pub const MAX_PACK_MATERIALS: usize = 16;
pub const MAX_MATERIAL_NAME_LEN: usize = 32;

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

fn clampFinite(val: f32, lo: f32, hi: f32) f32 {
    if (std.math.isNan(val)) return lo;
    return std.math.clamp(val, lo, hi);
}

fn slicesOverlap(a: []const u8, b: []const u8) bool {
    if (a.len == 0 or b.len == 0) return false;
    const a_start = @intFromPtr(a.ptr);
    const a_end = a_start + a.len;
    const b_start = @intFromPtr(b.ptr);
    const b_end = b_start + b.len;
    return a_start < b_end and b_start < a_end;
}

fn checkedFramebufferBytes(width: u32, height: u32) error{InvalidFramebuffer}!usize {
    const px = std.math.mul(usize, @as(usize, width), @as(usize, height)) catch return error.InvalidFramebuffer;
    return std.math.mul(usize, px, 4) catch return error.InvalidFramebuffer;
}

fn emitWgslHelpers(writer: anytype, need_chroma: bool, need_blur: bool) !void {
    if (!need_chroma and !need_blur) return;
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
    );
    if (need_blur) {
        try writer.writeAll(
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
        );
    }
    try writer.writeAll("\n");
}

fn emitWgslFunction(recipe: *const effect_ir.EffectRecipe, fn_name: []const u8, writer: anytype) !void {
    if (!recipe.isValid()) return error.InvalidEffectRecipe;
    try writer.print("fn {s}(px: vec2<f32>, rect: vec4<f32>, vp: vec2<f32>, corner_radius: f32) -> vec4<f32> {{\n", .{fn_name});
    try writer.writeAll(
        \\    var uv = px;
        \\    var mask = 1.0;
        \\    var chroma = 0.0;
        \\    var col = vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\    let half_sz = rect.zw * 0.5;
        \\    let center = rect.xy + half_sz;
        \\    let local = px - center;
        \\    if (corner_radius > 0.0) {
        \\        let q = abs(local) - (half_sz - vec2<f32>(corner_radius));
        \\        let d = length(max(q, vec2<f32>(0.0))) + min(max(q.x, q.y), 0.0) - corner_radius;
        \\        mask = min(mask, clamp(0.5 - d, 0.0, 1.0));
        \\    }
        \\
    );
    var b0: [128]u8 = undefined;
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    var b3: [128]u8 = undefined;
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

fn emitMetalHelpers(writer: anytype, need_chroma: bool, need_blur: bool) !void {
    if (!need_chroma and !need_blur) return;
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
    );
    if (need_blur) {
        try writer.writeAll(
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
        );
    }
    try writer.writeAll("\n");
}

fn emitMetalFunction(recipe: *const effect_ir.EffectRecipe, fn_name: []const u8, has_backdrop_param: bool, writer: anytype) !void {
    if (!recipe.isValid()) return error.InvalidEffectRecipe;
    if (has_backdrop_param) {
        try writer.print("static inline float4 {s}(texture2d<float> backdrop_tex, float2 px, float4 rect, float2 vp, float corner_radius) {{\n", .{fn_name});
    } else {
        try writer.print("static inline float4 {s}(float2 px, float4 rect, float2 vp, float corner_radius) {{\n", .{fn_name});
    }
    try writer.writeAll(
        \\    float2 uv = px;
        \\    float mask = 1.0f;
        \\    float chroma = 0.0f;
        \\    float4 col = float4(0.0f);
        \\    float2 half_sz = rect.zw * 0.5f;
        \\    float2 local = px - (rect.xy + half_sz);
        \\    if (corner_radius > 0.0f) {
        \\        float2 q = abs(local) - (half_sz - float2(corner_radius));
        \\        float d = length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - corner_radius;
        \\        mask = min(mask, clamp(0.5f - d, 0.0f, 1.0f));
        \\    }
        \\
    );
    var b0: [128]u8 = undefined;
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    var b3: [128]u8 = undefined;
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

fn emitWebGl2Helpers(writer: anytype, need_chroma: bool, need_blur: bool) !void {
    if (!need_chroma and !need_blur) return;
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
    );
    if (need_blur) {
        try writer.writeAll(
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
        );
    }
    try writer.writeAll("\n");
}

fn emitWebGl2Function(recipe: *const effect_ir.EffectRecipe, fn_name: []const u8, has_backdrop_param: bool, writer: anytype) !void {
    if (!recipe.isValid()) return error.InvalidEffectRecipe;
    if (has_backdrop_param) {
        try writer.print("vec4 {s}(sampler2D backdrop_tex, vec2 px, vec4 rect, vec2 vp, float corner_radius) {{\n", .{fn_name});
    } else {
        try writer.print("vec4 {s}(vec2 px, vec4 rect, vec2 vp, float corner_radius) {{\n", .{fn_name});
    }
    try writer.writeAll(
        \\    vec2 uv = px;
        \\    float mask = 1.0;
        \\    float chroma = 0.0;
        \\    vec4 col = vec4(0.0);
        \\    vec2 half_sz = rect.zw * 0.5;
        \\    vec2 local = px - (rect.xy + half_sz);
        \\    if (corner_radius > 0.0) {
        \\        vec2 q = abs(local) - (half_sz - vec2(corner_radius));
        \\        float d = length(max(q, vec2(0.0))) + min(max(q.x, q.y), 0.0) - corner_radius;
        \\        mask = min(mask, clamp(0.5 - d, 0.0, 1.0));
        \\    }
        \\
    );
    var b0: [128]u8 = undefined;
    var b1: [128]u8 = undefined;
    var b2: [128]u8 = undefined;
    var b3: [128]u8 = undefined;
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

/// Pure-data comptime material specification over `effect_ir.EffectOp`'s bounded,
/// loop-free expression vocabulary.
pub const MaterialSpec = struct {
    name: []const u8,
    default_corner_radius: f32 = 0.0,
    ops: []const effect_ir.EffectOp,

    /// Validates that `name` produces legal, non-reserved identifiers across WGSL,
    /// Metal, and WebGL2 GLSL (no leading underscore or consecutive underscores).
    pub fn isValidName(name: []const u8) bool {
        if (name.len == 0 or name.len > MAX_MATERIAL_NAME_LEN) return false;
        const first = name[0];
        if (!((first >= 'a' and first <= 'z') or (first >= 'A' and first <= 'Z'))) {
            return false;
        }
        var prev_underscore = false;
        for (name[1..]) |ch| {
            const ok = (ch >= 'a' and ch <= 'z') or
                (ch >= 'A' and ch <= 'Z') or
                (ch >= '0' and ch <= '9') or
                ch == '_';
            if (!ok) return false;
            if (ch == '_') {
                if (prev_underscore) return false;
                prev_underscore = true;
            } else {
                prev_underscore = false;
            }
        }
        return true;
    }

    pub fn usesBackdrop(self: MaterialSpec) bool {
        for (self.ops) |op| {
            if (op.kind == .sample_backdrop or op.kind == .box_blur) return true;
        }
        return false;
    }

    pub fn usesBlur(self: MaterialSpec) bool {
        for (self.ops) |op| {
            if (op.kind == .box_blur) return true;
        }
        return false;
    }

    pub fn toRecipe(
        self: MaterialSpec,
        region: [4]f32,
        corner_radius_override: ?f32,
        z_order: u32,
    ) error{InvalidEffectRecipe}!effect_ir.EffectRecipe {
        const radius = corner_radius_override orelse self.default_corner_radius;
        if (!std.math.isFinite(radius) or radius < 0.0 or radius > effect_ir.MAX_EFFECT_PARAM) {
            return error.InvalidEffectRecipe;
        }
        var recipe: effect_ir.EffectRecipe = .{
            .z_order = z_order,
            .region = region,
            .corner_radius = radius,
        };
        for (self.ops) |op| {
            recipe.push(op) catch return error.InvalidEffectRecipe;
        }
        if (!recipe.isValid()) return error.InvalidEffectRecipe;
        return recipe;
    }
};

/// Built-in reusable Material Specs for composing zero-bloat Material Packs.
pub const presets = struct {
    pub const rect: MaterialSpec = .{
        .name = "rect",
        .default_corner_radius = 8.0,
        .ops = &.{
            .{ .kind = .mix, .p0 = 1.0, .color = .{ 0.14, 0.22, 0.36, 1.0 } },
        },
    };

    pub const squircle: MaterialSpec = .{
        .name = "squircle",
        .default_corner_radius = 14.0,
        .ops = &.{
            .{ .kind = .mix, .p0 = 1.0, .color = .{ 0.18, 0.44, 0.86, 1.0 } },
            .{ .kind = .rim_specular, .p0 = 0.22, .color = .{ 1.0, 1.0, 1.0, 1.0 } },
        },
    };

    pub const glass: MaterialSpec = .{
        .name = "glass",
        .default_corner_radius = 14.0,
        .ops = &.{
            .{ .kind = .offset_uv, .p0 = 4.0, .p1 = 1.5 },
            .{ .kind = .box_blur, .p0 = 2.5 },
            .{ .kind = .mix, .p0 = 0.18, .color = .{ 0.84, 0.92, 1.0, 0.18 } },
            .{ .kind = .rim_specular, .p0 = 0.28, .color = .{ 1.0, 1.0, 1.0, 1.0 } },
        },
    };

    pub const poster_gradient: MaterialSpec = .{
        .name = "poster_gradient",
        .default_corner_radius = 0.0,
        .ops = &.{
            .{ .kind = .mix, .p0 = 1.0, .color = .{ 0.06, 0.09, 0.18, 1.0 } },
            .{ .kind = .gradient_stop, .color = .{ 0.16, 0.30, 0.56, 1.0 } },
            .{ .kind = .grain, .p0 = 0.025 },
        },
    };

    /// Continuous-curvature superellipse (L5 squircle) icon tile with subtle specular rim.
    pub const dock_squircle: MaterialSpec = .{
        .name = "dock_squircle",
        .default_corner_radius = 0.0,
        .ops = &.{
            .{ .kind = .sdf_superellipse, .p0 = 14.0, .p1 = 5.0 },
            .{ .kind = .mix, .p0 = 1.0, .color = .{ 0.16, 0.48, 0.92, 1.0 } },
            .{ .kind = .rim_specular, .p0 = 0.24, .color = .{ 1.0, 1.0, 1.0, 1.0 } },
        },
    };

    /// Specular refractive glass capsule using a continuous-curvature L4 superellipse mask.
    pub const dock_glass: MaterialSpec = .{
        .name = "dock_glass",
        .default_corner_radius = 0.0,
        .ops = &.{
            .{ .kind = .sdf_superellipse, .p0 = 20.0, .p1 = 4.0 },
            .{ .kind = .offset_uv, .p0 = 3.0, .p1 = 1.2 },
            .{ .kind = .box_blur, .p0 = 2.0 },
            .{ .kind = .mix, .p0 = 0.20, .color = .{ 0.86, 0.93, 1.0, 0.20 } },
            .{ .kind = .rim_specular, .p0 = 0.32, .color = .{ 1.0, 1.0, 1.0, 1.0 } },
        },
    };

    /// Radial corner-darkening vignette preset for `ViewportCamera` framing.
    pub const camera_vignette: MaterialSpec = .{
        .name = "camera_vignette",
        .default_corner_radius = 0.0,
        .ops = &.{
            .{ .kind = .vignette, .p0 = 0.55, .color = .{ 0.02, 0.03, 0.05, 1.0 } },
        },
    };
};

pub const ParityReport = struct {
    checked_pixels: usize = 0,
    mismatched_pixels: usize = 0,
    max_channel_diff: u8 = 0,

    pub fn ok(self: ParityReport) bool {
        return self.mismatched_pixels == 0 and self.checked_pixels > 0;
    }
};

/// Generates a dead-code-free, bounded comptime Material Pack from `specs`.
/// Only the declared materials and their required backdrop helpers are emitted
/// across WGSL, Metal, WebGL2, and the matching CPU reference evaluator.
pub fn MaterialPack(comptime specs: []const MaterialSpec) type {
    comptime {
        @setEvalBranchQuota(20_000);
        if (specs.len == 0) @compileError("MaterialPack requires at least one MaterialSpec");
        if (specs.len > MAX_PACK_MATERIALS) @compileError("MaterialPack exceeds MAX_PACK_MATERIALS (16)");
        for (specs, 0..) |spec, idx| {
            if (!MaterialSpec.isValidName(spec.name)) {
                @compileError("MaterialPack spec has invalid shader identifier name");
            }
            if (spec.ops.len == 0 or spec.ops.len > effect_ir.MAX_EFFECT_OPS) {
                @compileError("MaterialPack spec ops must have length in 1..MAX_EFFECT_OPS");
            }
            if (!std.math.isFinite(spec.default_corner_radius) or
                spec.default_corner_radius < 0.0 or
                spec.default_corner_radius > effect_ir.MAX_EFFECT_PARAM)
            {
                @compileError("MaterialPack spec default_corner_radius is out of bounds");
            }
            for (spec.ops) |op| {
                if (!op.isValid()) {
                    @compileError("MaterialPack spec contains invalid EffectOp");
                }
            }
            for (specs[0..idx]) |prev| {
                if (std.mem.eql(u8, prev.name, spec.name)) {
                    @compileError("MaterialPack contains duplicate material name");
                }
            }
        }
    }

    const pack_uses_backdrop = comptime blk: {
        for (specs) |spec| {
            if (spec.usesBackdrop()) break :blk true;
        }
        break :blk false;
    };
    const pack_uses_blur = comptime blk: {
        for (specs) |spec| {
            if (spec.usesBlur()) break :blk true;
        }
        break :blk false;
    };

    return struct {
        pub const material_count: usize = specs.len;
        pub const uses_backdrop: bool = pack_uses_backdrop;
        pub const uses_blur: bool = pack_uses_blur;
        pub const entries: []const MaterialSpec = specs;

        pub fn idOf(comptime name: []const u8) u8 {
            inline for (specs, 0..) |spec, idx| {
                if (comptime std.mem.eql(u8, spec.name, name)) {
                    return @intCast(idx);
                }
            }
            @compileError("Unknown material name in MaterialPack: " ++ name);
        }

        pub fn specOf(mat_id: u8) error{InvalidMaterialId}!MaterialSpec {
            if (mat_id >= specs.len) return error.InvalidMaterialId;
            return specs[mat_id];
        }

        pub fn recipeFor(
            mat_id: u8,
            region: [4]f32,
            corner_radius_override: ?f32,
            z_order: u32,
        ) error{ InvalidMaterialId, InvalidEffectRecipe }!effect_ir.EffectRecipe {
            const spec = try specOf(mat_id);
            return spec.toRecipe(region, corner_radius_override, z_order);
        }

        pub fn evalCpu(
            mat_id: u8,
            region: [4]f32,
            corner_radius_override: ?f32,
            backdrop: *const cpu_raster.Framebuffer,
            out_fb: *cpu_raster.Framebuffer,
        ) error{ InvalidMaterialId, InvalidEffectRecipe }!void {
            const recipe = try recipeFor(mat_id, region, corner_radius_override, 0);
            effect_ir.evalCpu(&recipe, backdrop, out_fb);
        }

        /// Emits dead-code-free WGSL for only the materials declared in this pack.
        /// Callers pass `corner_radius` at runtime (matching `evalCpu` overrides).
        pub fn emitWgsl(writer: anytype) !void {
            try emitWgslHelpers(writer, uses_backdrop, uses_blur);
            inline for (specs) |spec| {
                const recipe = try spec.toRecipe(.{ 0.0, 0.0, 1.0, 1.0 }, 0.0, 0);
                try emitWgslFunction(&recipe, "eval_mat_" ++ spec.name, writer);
                try writer.writeAll("\n");
            }
            try writer.writeAll("fn eval_material_pack(mat_id: u32, px: vec2<f32>, rect: vec4<f32>, vp: vec2<f32>, corner_radius: f32) -> vec4<f32> {\n");
            try writer.writeAll("    switch (mat_id) {\n");
            inline for (specs, 0..) |spec, idx| {
                try writer.print("        case {d}u: {{ return eval_mat_{s}(px, rect, vp, corner_radius); }}\n", .{ idx, spec.name });
            }
            try writer.writeAll("        default: { return vec4<f32>(0.0, 0.0, 0.0, 0.0); }\n");
            try writer.writeAll("    }\n}\n");
        }

        /// Emits dead-code-free Metal MSL for only the materials declared in this pack.
        /// Callers pass `corner_radius` at runtime (matching `evalCpu` overrides).
        pub fn emitMetal(writer: anytype) !void {
            try emitMetalHelpers(writer, uses_backdrop, uses_blur);
            inline for (specs) |spec| {
                const recipe = try spec.toRecipe(.{ 0.0, 0.0, 1.0, 1.0 }, 0.0, 0);
                try emitMetalFunction(&recipe, "eval_mat_" ++ spec.name, uses_backdrop, writer);
                try writer.writeAll("\n");
            }
            if (uses_backdrop) {
                try writer.writeAll("static inline float4 eval_material_pack(uint mat_id, texture2d<float> backdrop_tex, float2 px, float4 rect, float2 vp, float corner_radius) {\n");
            } else {
                try writer.writeAll("static inline float4 eval_material_pack(uint mat_id, float2 px, float4 rect, float2 vp, float corner_radius) {\n");
            }
            try writer.writeAll("    switch (mat_id) {\n");
            inline for (specs, 0..) |spec, idx| {
                if (uses_backdrop) {
                    try writer.print("        case {d}u: return eval_mat_{s}(backdrop_tex, px, rect, vp, corner_radius);\n", .{ idx, spec.name });
                } else {
                    try writer.print("        case {d}u: return eval_mat_{s}(px, rect, vp, corner_radius);\n", .{ idx, spec.name });
                }
            }
            try writer.writeAll("        default: return float4(0.0f);\n");
            try writer.writeAll("    }\n}\n");
        }

        /// Emits dead-code-free WebGL2 GLSL ES 3.00 for only the materials declared in this pack.
        /// Callers pass `corner_radius` at runtime (matching `evalCpu` overrides).
        pub fn emitWebGl2(writer: anytype) !void {
            try emitWebGl2Helpers(writer, uses_backdrop, uses_blur);
            inline for (specs) |spec| {
                const recipe = try spec.toRecipe(.{ 0.0, 0.0, 1.0, 1.0 }, 0.0, 0);
                try emitWebGl2Function(&recipe, "evalMat_" ++ spec.name, uses_backdrop, writer);
                try writer.writeAll("\n");
            }
            if (uses_backdrop) {
                try writer.writeAll("vec4 evalMaterialPack(int mat_id, sampler2D backdrop_tex, vec2 px, vec4 rect, vec2 vp, float corner_radius) {\n");
            } else {
                try writer.writeAll("vec4 evalMaterialPack(int mat_id, vec2 px, vec4 rect, vec2 vp, float corner_radius) {\n");
            }
            inline for (specs, 0..) |spec, idx| {
                const kw = if (idx == 0) "if" else "else if";
                if (uses_backdrop) {
                    try writer.print("    {s} (mat_id == {d}) return evalMat_{s}(backdrop_tex, px, rect, vp, corner_radius);\n", .{ kw, idx, spec.name });
                } else {
                    try writer.print("    {s} (mat_id == {d}) return evalMat_{s}(px, rect, vp, corner_radius);\n", .{ kw, idx, spec.name });
                }
            }
            try writer.writeAll("    return vec4(0.0);\n}\n");
        }

        /// Verifies 0-pixel-diff CPU parity between `MaterialPack.evalCpu` and the
        /// direct `effect_ir.evalCpu` reference over the clipped `region`.
        /// Validates dimensions, capacities, and non-overlapping storage across all
        /// three framebuffers before mutating either output.
        pub fn verifyParity(
            mat_id: u8,
            region: [4]f32,
            corner_radius_override: ?f32,
            backdrop: *const cpu_raster.Framebuffer,
            out_pack: *cpu_raster.Framebuffer,
            out_ref: *cpu_raster.Framebuffer,
        ) error{ InvalidMaterialId, InvalidEffectRecipe, InvalidFramebuffer }!ParityReport {
            const recipe = try recipeFor(mat_id, region, corner_radius_override, 0);
            if (backdrop.width != out_pack.width or backdrop.height != out_pack.height or
                backdrop.width != out_ref.width or backdrop.height != out_ref.height)
            {
                return error.InvalidFramebuffer;
            }
            const required_bytes = try checkedFramebufferBytes(backdrop.width, backdrop.height);
            if (backdrop.pixels.len < required_bytes or
                out_pack.pixels.len < required_bytes or
                out_ref.pixels.len < required_bytes)
            {
                return error.InvalidFramebuffer;
            }
            if (slicesOverlap(backdrop.pixels[0..required_bytes], out_pack.pixels[0..required_bytes]) or
                slicesOverlap(backdrop.pixels[0..required_bytes], out_ref.pixels[0..required_bytes]) or
                slicesOverlap(out_pack.pixels[0..required_bytes], out_ref.pixels[0..required_bytes]))
            {
                return error.InvalidFramebuffer;
            }

            if (required_bytes > 0) {
                @memcpy(out_pack.pixels[0..required_bytes], backdrop.pixels[0..required_bytes]);
                @memcpy(out_ref.pixels[0..required_bytes], backdrop.pixels[0..required_bytes]);
            }

            try evalCpu(mat_id, region, corner_radius_override, backdrop, out_pack);
            effect_ir.evalCpu(&recipe, backdrop, out_ref);

            var report: ParityReport = .{};
            if (backdrop.width == 0 or backdrop.height == 0 or region[2] <= 0.0 or region[3] <= 0.0) {
                return report;
            }

            const rx0: u32 = @intFromFloat(clampFinite(@floor(region[0]), 0.0, @as(f32, @floatFromInt(backdrop.width))));
            const ry0: u32 = @intFromFloat(clampFinite(@floor(region[1]), 0.0, @as(f32, @floatFromInt(backdrop.height))));
            const rx1: u32 = @intFromFloat(clampFinite(@ceil(region[0] + region[2]), 0.0, @as(f32, @floatFromInt(backdrop.width))));
            const ry1: u32 = @intFromFloat(clampFinite(@ceil(region[1] + region[3]), 0.0, @as(f32, @floatFromInt(backdrop.height))));
            if (rx0 >= rx1 or ry0 >= ry1) return report;

            var py: u32 = ry0;
            while (py < ry1) : (py += 1) {
                const row_off: usize = @as(usize, py) * @as(usize, backdrop.width) * 4;
                var px: u32 = rx0;
                while (px < rx1) : (px += 1) {
                    const p: usize = row_off + @as(usize, px) * 4;
                    report.checked_pixels += 1;
                    var px_diff = false;
                    var ch: usize = 0;
                    while (ch < 4) : (ch += 1) {
                        const a = out_pack.pixels[p + ch];
                        const b = out_ref.pixels[p + ch];
                        const d: u8 = if (a >= b) a - b else b - a;
                        if (d > report.max_channel_diff) report.max_channel_diff = d;
                        if (d != 0) px_diff = true;
                    }
                    if (px_diff) report.mismatched_pixels += 1;
                }
            }
            return report;
        }
    };
}

test "MaterialSpec.isValidName rejects reserved WebGL2 underscore patterns" {
    try std.testing.expect(MaterialSpec.isValidName("rect"));
    try std.testing.expect(MaterialSpec.isValidName("poster_gradient"));
    try std.testing.expect(MaterialSpec.isValidName("Glass2_v1"));
    try std.testing.expect(!MaterialSpec.isValidName(""));
    try std.testing.expect(!MaterialSpec.isValidName("_rect"));
    try std.testing.expect(!MaterialSpec.isValidName("my__rect"));
    try std.testing.expect(!MaterialSpec.isValidName("2fast"));
}

test "Minimal MaterialPack (rect + squircle) emits dead-code-free WGSL/Metal/WebGL2 with corner_radius and 0-diff CPU parity" {
    const gpa = std.testing.allocator;
    const MinimalPack = MaterialPack(&.{
        presets.rect,
        presets.squircle,
    });

    try std.testing.expectEqual(@as(usize, 2), MinimalPack.material_count);
    try std.testing.expect(!MinimalPack.uses_backdrop);
    try std.testing.expect(!MinimalPack.uses_blur);
    try std.testing.expectEqual(@as(u8, 0), MinimalPack.idOf("rect"));
    try std.testing.expectEqual(@as(u8, 1), MinimalPack.idOf("squircle"));

    var buf: [8192]u8 = undefined;

    var w = std.Io.Writer.fixed(&buf);
    try MinimalPack.emitWgsl(&w);
    const wgsl = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "fn eval_mat_rect(px: vec2<f32>, rect: vec4<f32>, vp: vec2<f32>, corner_radius: f32)") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "fn eval_mat_squircle(px: vec2<f32>, rect: vec4<f32>, vp: vec2<f32>, corner_radius: f32)") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "fn eval_material_pack(mat_id: u32, px: vec2<f32>, rect: vec4<f32>, vp: vec2<f32>, corner_radius: f32)") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "sample_backdrop_texel") == null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "sample_backdrop_blur") == null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "eval_mat_glass") == null);

    w = std.Io.Writer.fixed(&buf);
    try MinimalPack.emitMetal(&w);
    const msl = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, msl, "eval_mat_rect(float2 px, float4 rect, float2 vp, float corner_radius)") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl, "eval_mat_squircle(float2 px, float4 rect, float2 vp, float corner_radius)") != null);
    try std.testing.expect(std.mem.indexOf(u8, msl, "sample_backdrop_blur") == null);

    w = std.Io.Writer.fixed(&buf);
    try MinimalPack.emitWebGl2(&w);
    const glsl = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, glsl, "vec4 evalMat_rect(vec2 px, vec4 rect, vec2 vp, float corner_radius)") != null);
    try std.testing.expect(std.mem.indexOf(u8, glsl, "vec4 evalMat_squircle(vec2 px, vec4 rect, vec2 vp, float corner_radius)") != null);
    try std.testing.expect(std.mem.indexOf(u8, glsl, "sampleBackdropBlur") == null);

    const w_px: u32 = 96;
    const h_px: u32 = 64;
    const bg_pix = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(bg_pix);
    const out_a = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(out_a);
    const out_b = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(out_b);

    @memset(bg_pix, 0);
    const bg_fb: cpu_raster.Framebuffer = .{ .width = w_px, .height = h_px, .pixels = bg_pix };
    var fb_a: cpu_raster.Framebuffer = .{ .width = w_px, .height = h_px, .pixels = out_a };
    var fb_b: cpu_raster.Framebuffer = .{ .width = w_px, .height = h_px, .pixels = out_b };

    const rep_rect = try MinimalPack.verifyParity(MinimalPack.idOf("rect"), .{ 8, 8, 36, 44 }, null, &bg_fb, &fb_a, &fb_b);
    try std.testing.expect(rep_rect.ok());
    try std.testing.expectEqual(@as(usize, 36 * 44), rep_rect.checked_pixels);
    try std.testing.expectEqual(@as(u8, 0), rep_rect.max_channel_diff);

    // Non-default corner_radius_override = 0.0 must paint corner pixel (0, 0), whereas default 14.0 clips it.
    const rep_sharp = try MinimalPack.verifyParity(MinimalPack.idOf("squircle"), .{ 0, 0, 32, 32 }, 0.0, &bg_fb, &fb_a, &fb_b);
    try std.testing.expect(rep_sharp.ok());
    try std.testing.expectEqual(@as(u8, 255), out_a[3]);

    const rep_round = try MinimalPack.verifyParity(MinimalPack.idOf("squircle"), .{ 0, 0, 32, 32 }, null, &bg_fb, &fb_a, &fb_b);
    try std.testing.expect(rep_round.ok());
    try std.testing.expectEqual(@as(u8, 0), out_a[3]);

    try std.testing.expectError(error.InvalidMaterialId, MinimalPack.evalCpu(99, .{ 0, 0, 16, 16 }, null, &bg_fb, &fb_a));
    try std.testing.expectError(error.InvalidEffectRecipe, MinimalPack.evalCpu(0, .{ 0, 0, -5, 16 }, null, &bg_fb, &fb_a));
}

test "verifyParity validates framebuffer bounds, overlap, extra backdrop capacity, and off-screen regions" {
    const MinimalPack = MaterialPack(&.{presets.rect});

    // Oversized 1x1 backdrop (8 bytes) with exact-fit 4-byte outputs must succeed without out-of-bounds copy.
    var bg_over: [8]u8 = .{ 10, 20, 30, 255, 99, 99, 99, 99 };
    var out_a_exact: [4]u8 = .{ 0, 0, 0, 0 };
    var out_b_exact: [4]u8 = .{ 0, 0, 0, 0 };
    const fb_bg_over: cpu_raster.Framebuffer = .{ .width = 1, .height = 1, .pixels = &bg_over };
    var fb_a_exact: cpu_raster.Framebuffer = .{ .width = 1, .height = 1, .pixels = &out_a_exact };
    var fb_b_exact: cpu_raster.Framebuffer = .{ .width = 1, .height = 1, .pixels = &out_b_exact };

    const ok_rep = try MinimalPack.verifyParity(0, .{ 0, 0, 1, 1 }, 0.0, &fb_bg_over, &fb_a_exact, &fb_b_exact);
    try std.testing.expect(ok_rep.ok());
    try std.testing.expectEqual(@as(usize, 1), ok_rep.checked_pixels);

    // Empty / off-screen region must report checked_pixels = 0 and ok() == false.
    const empty_rep = try MinimalPack.verifyParity(0, .{ 10, 10, 4, 4 }, 0.0, &fb_bg_over, &fb_a_exact, &fb_b_exact);
    try std.testing.expectEqual(@as(usize, 0), empty_rep.checked_pixels);
    try std.testing.expect(!empty_rep.ok());

    const zero_w_rep = try MinimalPack.verifyParity(0, .{ 0, 0, 0, 1 }, 0.0, &fb_bg_over, &fb_a_exact, &fb_b_exact);
    try std.testing.expectEqual(@as(usize, 0), zero_w_rep.checked_pixels);
    try std.testing.expect(!zero_w_rep.ok());

    // Overlapping out_pack and out_ref must be rejected before rendering.
    try std.testing.expectError(
        error.InvalidFramebuffer,
        MinimalPack.verifyParity(0, .{ 0, 0, 1, 1 }, 0.0, &fb_bg_over, &fb_a_exact, &fb_a_exact),
    );

    // Undersized second output must fail without mutating the first output.
    var short_buf: [2]u8 = .{ 0, 0 };
    out_a_exact = .{ 7, 8, 9, 10 };
    var fb_short: cpu_raster.Framebuffer = .{ .width = 1, .height = 1, .pixels = &short_buf };
    try std.testing.expectError(
        error.InvalidFramebuffer,
        MinimalPack.verifyParity(0, .{ 0, 0, 1, 1 }, 0.0, &fb_bg_over, &fb_a_exact, &fb_short),
    );
    try std.testing.expectEqualSlices(u8, &.{ 7, 8, 9, 10 }, &out_a_exact);
}

test "Backdrop MaterialPack (rect + squircle + glass) emits backdrop helpers and achieves 0-diff CPU parity" {
    const gpa = std.testing.allocator;
    const ChromePack = MaterialPack(&.{
        presets.rect,
        presets.squircle,
        presets.glass,
    });

    try std.testing.expect(ChromePack.uses_backdrop);
    try std.testing.expect(ChromePack.uses_blur);

    var buf: [16384]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try ChromePack.emitWgsl(&w);
    const wgsl = w.buffered();
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "fn sample_backdrop_blur(") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "fn eval_mat_glass(") != null);

    w = std.Io.Writer.fixed(&buf);
    try ChromePack.emitMetal(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "eval_material_pack(uint mat_id, texture2d<float> backdrop_tex, float2 px, float4 rect, float2 vp, float corner_radius)") != null);

    w = std.Io.Writer.fixed(&buf);
    try ChromePack.emitWebGl2(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "evalMaterialPack(int mat_id, sampler2D backdrop_tex, vec2 px, vec4 rect, vec2 vp, float corner_radius)") != null);

    const w_px: u32 = 96;
    const h_px: u32 = 64;
    const bg_pix = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(bg_pix);
    const out_a = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(out_a);
    const out_b = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(out_b);

    var y: u32 = 0;
    while (y < h_px) : (y += 1) {
        var x: u32 = 0;
        while (x < w_px) : (x += 1) {
            const off: usize = (y * w_px + x) * 4;
            bg_pix[off] = @intCast((x * 255) / w_px);
            bg_pix[off + 1] = @intCast((y * 255) / h_px);
            bg_pix[off + 2] = if (((x / 8) + (y / 8)) & 1 == 0) 210 else 50;
            bg_pix[off + 3] = 255;
        }
    }

    const bg_fb: cpu_raster.Framebuffer = .{ .width = w_px, .height = h_px, .pixels = bg_pix };
    var fb_a: cpu_raster.Framebuffer = .{ .width = w_px, .height = h_px, .pixels = out_a };
    var fb_b: cpu_raster.Framebuffer = .{ .width = w_px, .height = h_px, .pixels = out_b };

    const rep_glass = try ChromePack.verifyParity(ChromePack.idOf("glass"), .{ 12, 10, 72, 44 }, null, &bg_fb, &fb_a, &fb_b);
    try std.testing.expect(rep_glass.ok());
    try std.testing.expectEqual(@as(usize, 72 * 44), rep_glass.checked_pixels);
    try std.testing.expectEqual(@as(u8, 0), rep_glass.max_channel_diff);
    try std.testing.expect(!std.mem.eql(u8, bg_pix, out_a));
}

test "Dock MaterialPack (dock_squircle + dock_glass) emits L^n superellipse shaders with 0-diff CPU parity" {
    const gpa = std.testing.allocator;
    const DockPack = MaterialPack(&.{
        presets.dock_squircle,
        presets.dock_glass,
    });

    try std.testing.expect(DockPack.uses_backdrop);
    try std.testing.expect(DockPack.uses_blur);

    var buf: [16384]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try DockPack.emitWgsl(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "pow(ax + ay,") != null);

    w = std.Io.Writer.fixed(&buf);
    try DockPack.emitMetal(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "pow(ax + ay,") != null);

    w = std.Io.Writer.fixed(&buf);
    try DockPack.emitWebGl2(&w);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "pow(ax + ay,") != null);

    const w_px: u32 = 80;
    const h_px: u32 = 64;
    const bg_pix = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(bg_pix);
    const out_a = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(out_a);
    const out_b = try gpa.alloc(u8, w_px * h_px * 4);
    defer gpa.free(out_b);
    @memset(bg_pix, 40);

    const bg_fb: cpu_raster.Framebuffer = .{ .width = w_px, .height = h_px, .pixels = bg_pix };
    var fb_a: cpu_raster.Framebuffer = .{ .width = w_px, .height = h_px, .pixels = out_a };
    var fb_b: cpu_raster.Framebuffer = .{ .width = w_px, .height = h_px, .pixels = out_b };

    const rep_sq = try DockPack.verifyParity(DockPack.idOf("dock_squircle"), .{ 16, 8, 48, 48 }, null, &bg_fb, &fb_a, &fb_b);
    try std.testing.expect(rep_sq.ok());
    try std.testing.expectEqual(@as(u8, 0), rep_sq.max_channel_diff);

    const rep_gl = try DockPack.verifyParity(DockPack.idOf("dock_glass"), .{ 4, 8, 72, 48 }, null, &bg_fb, &fb_a, &fb_b);
    try std.testing.expect(rep_gl.ok());
    try std.testing.expectEqual(@as(u8, 0), rep_gl.max_channel_diff);
}

test "camera_vignette MaterialPack emits WGSL/Metal/WebGL2 with 0-diff CPU parity" {
    const CamPack = MaterialPack(&.{presets.camera_vignette});
    var buf: [8192]u8 = undefined;
    var w_w = std.Io.Writer.fixed(&buf);
    try CamPack.emitWgsl(&w_w);
    try std.testing.expect(std.mem.indexOf(u8, w_w.buffered(), "v_f") != null);

    var w_m = std.Io.Writer.fixed(&buf);
    try CamPack.emitMetal(&w_m);
    try std.testing.expect(std.mem.indexOf(u8, w_m.buffered(), "v_f") != null);

    var w_g = std.Io.Writer.fixed(&buf);
    try CamPack.emitWebGl2(&w_g);
    try std.testing.expect(std.mem.indexOf(u8, w_g.buffered(), "v_f") != null);

    var bg_pixels: [32 * 32 * 4]u8 = @splat(180);
    var fb_a_pixels: [32 * 32 * 4]u8 = @splat(180);
    var fb_b_pixels: [32 * 32 * 4]u8 = @splat(180);
    const bg_fb: cpu_raster.Framebuffer = .{ .width = 32, .height = 32, .pixels = &bg_pixels };
    var fb_a: cpu_raster.Framebuffer = .{ .width = 32, .height = 32, .pixels = &fb_a_pixels };
    var fb_b: cpu_raster.Framebuffer = .{ .width = 32, .height = 32, .pixels = &fb_b_pixels };
    const rep = try CamPack.verifyParity(CamPack.idOf("camera_vignette"), .{ 0, 0, 32, 32 }, null, &bg_fb, &fb_a, &fb_b);
    try std.testing.expect(rep.ok());
    try std.testing.expectEqual(@as(u8, 0), rep.max_channel_diff);
}

test "zero-strength vignette MaterialPack leaves transparent RGB clean with 0-diff WGSL parity" {
    const ZeroVigPack = MaterialPack(&.{.{
        .name = "zero_vig_mix",
        .ops = &.{
            .{ .kind = .vignette, .p0 = 0.0, .color = .{ 1.0, 0.0, 0.0, 1.0 } },
            .{ .kind = .mix, .p0 = 0.5, .color = .{ 0.0, 0.0, 1.0, 1.0 } },
        },
    }});
    var bg_pix: [16 * 16 * 4]u8 = @splat(0);
    var out_a: [16 * 16 * 4]u8 = @splat(0);
    var out_b: [16 * 16 * 4]u8 = @splat(0);
    const bg_fb = cpu_raster.Framebuffer.init(16, 16, &bg_pix);
    var fb_a = cpu_raster.Framebuffer.init(16, 16, &out_a);
    var fb_b = cpu_raster.Framebuffer.init(16, 16, &out_b);
    const rep = try ZeroVigPack.verifyParity(ZeroVigPack.idOf("zero_vig_mix"), .{ 0, 0, 16, 16 }, null, &bg_fb, &fb_a, &fb_b);
    try std.testing.expect(rep.ok());
    try std.testing.expectEqual(@as(u8, 0), rep.max_channel_diff);
    try std.testing.expectEqual(@as(u8, 0), out_a[0]);
    try std.testing.expectEqual(@as(u8, 0), out_b[0]);
}
