//! Single-source Zig emitter for Burin's instanced uber-quad GPU shaders.
//! Generates native WebGPU (`shaders/uber.wgsl`), Apple Metal (`shaders/uber.metal`),
//! browser WebGL2 GLSL ES 3.00, and browser WebGPU WGSL from shared `instance.Kind`
//! and `instance.Instance` constants so every GPU target stays mathematically locked
//! to `src/cpu_raster.zig` without hand-copied drift.

const std = @import("std");
const instance = @import("instance.zig");

pub const KIND_RECT: u32 = @backingInt(instance.Kind.rect);
pub const KIND_GLYPH: u32 = @backingInt(instance.Kind.glyph);
pub const KIND_BACKDROP: u32 = @backingInt(instance.Kind.backdrop_blur);
pub const KIND_GLOW: u32 = @backingInt(instance.Kind.glow);
pub const KIND_SEGMENT: u32 = @backingInt(instance.Kind.segment);
pub const KIND_ARC: u32 = @backingInt(instance.Kind.arc);
pub const KIND_IMAGE: u32 = @backingInt(instance.Kind.image);
pub const KIND_BEZIER_GLYPH: u32 = @backingInt(instance.Kind.bezier_glyph);
pub const KIND_SHARD: u32 = @backingInt(instance.Kind.shard);

pub const FLAG_CLIP_ENABLED: u32 = instance.Instance.FLAG_CLIP_ENABLED;
pub const FLAG_GRADIENT: u32 = instance.Instance.FLAG_GRADIENT;
pub const FLAG_SPECULAR_RIM: u32 = instance.Instance.FLAG_SPECULAR_RIM;
/// Reserved legacy bitflag re-exported from `Instance` (ignored by single-pass source-over shaders).
pub const FLAG_ADDITIVE: u32 = instance.Instance.FLAG_ADDITIVE;
pub const FLAG_BLEND_MULTIPLY: u32 = instance.Instance.FLAG_BLEND_MULTIPLY;
pub const NUM_BANDS: u32 = 8;

pub const Target = enum {
    native_wgsl,
    native_metal,
    webgl2_vertex,
    webgl2_fragment,
    webgpu_wgsl,
};

pub const FixedWriter = struct {
    buf: []u8,
    pos: usize = 0,

    pub fn writeAll(self: *FixedWriter, bytes: []const u8) error{NoSpaceLeft}!void {
        if (self.pos + bytes.len > self.buf.len) return error.NoSpaceLeft;
        @memcpy(self.buf[self.pos .. self.pos + bytes.len], bytes);
        self.pos += bytes.len;
    }

    pub fn print(self: *FixedWriter, comptime fmt: []const u8, args: anytype) error{NoSpaceLeft}!void {
        const written = std.fmt.bufPrint(self.buf[self.pos..], fmt, args) catch return error.NoSpaceLeft;
        self.pos += written.len;
    }

    pub fn slice(self: *const FixedWriter) []const u8 {
        return self.buf[0..self.pos];
    }
};

pub fn emit(target: Target, writer: anytype) !void {
    switch (target) {
        .native_wgsl => try emitNativeWgsl(writer),
        .native_metal => try emitNativeMetal(writer),
        .webgl2_vertex => try emitWebGl2Vertex(writer),
        .webgl2_fragment => try emitWebGl2Fragment(writer),
        .webgpu_wgsl => try emitWebGpuWgsl(writer),
    }
}

pub fn emitToBuf(target: Target, buf: []u8) error{NoSpaceLeft}![]const u8 {
    var w: FixedWriter = .{ .buf = buf };
    try emit(target, &w);
    return w.slice();
}

/// Emits a shader target into a comptime-known string slice so embedded browser
/// shader constants stay byte-for-byte identical to the single-source generator.
pub fn comptimeEmit(comptime target: Target) []const u8 {
    comptime {
        @setEvalBranchQuota(500_000);
        var buf: [24 * 1024]u8 = undefined;
        const out = emitToBuf(target, &buf) catch @compileError("shader_gen comptimeEmit buffer overflow");
        const final: [out.len]u8 = out[0..out.len].*;
        return &final;
    }
}

fn imageUvGuard(comptime target: Target) []const u8 {
    return std.fmt.comptimePrint(
        \\        // Test unscaled UV order and compare half-spans to half of f32 max to avoid overflow.
        \\        {[decl]s} half_uv_span = {[uv]s}.zw * 0.5{[f]s} - {[uv]s}.xy * 0.5{[f]s};
        \\        if (!({[uv]s}.z > {[uv]s}.x && {[uv]s}.w > {[uv]s}.y &&
        \\              half_uv_span.x <= {[limit]e}{[f]s} && half_uv_span.y <= {[limit]e}{[f]s})) {{ {[reject]s} }}
    , .{
        // GLSL ES 3.00 allows the f suffix, but the Android emulator's SwiftShader GLES
        // translator then fails this guard and discards every image fragment.
        .f = if (target == .webgl2_fragment) "" else "f",
        .decl = switch (target) {
            .native_wgsl, .webgpu_wgsl => "let",
            .native_metal => "float2",
            .webgl2_fragment => "vec2",
            .webgl2_vertex => unreachable,
        },
        .uv = if (target == .webgl2_fragment) "v_radii" else "inst.radii",
        .limit = std.math.floatMax(f32) * 0.5,
        .reject = if (target == .native_metal) "discard_fragment();" else "discard;",
    });
}

/// Mirrors cpu_raster drawImage: sprite cells keep bilinear taps on their own
/// texel centers. With FLAG_IMAGE_TAPS, image `shadow_rgba` holds `[lo, 1 - hi]`;
/// otherwise the span is zero, a no-op.
fn imageTapClamp(comptime target: Target) []const u8 {
    const src = if (target == .webgl2_fragment) "v_shadow_rgba" else "inst.shadow_rgba";
    const flags = switch (target) {
        .native_wgsl, .native_metal => "inst.flags",
        .webgpu_wgsl => "flags",
        .webgl2_fragment => "v_flags",
        .webgl2_vertex => unreachable,
    };
    const on = std.fmt.comptimePrint("({s} & {d}u) != 0u", .{ flags, instance.Instance.FLAG_IMAGE_TAPS });
    return std.fmt.comptimePrint(
        \\        {[decl4]s} taps = {[taps]s};
        \\        {[decl]s} tap = min(max(t, taps.xy), {[one]s} - taps.zw);
    , .{
        .decl4 = switch (target) {
            .native_wgsl, .webgpu_wgsl => "let",
            .native_metal => "float4",
            .webgl2_fragment => "vec4",
            .webgl2_vertex => unreachable,
        },
        .taps = switch (target) {
            .native_wgsl, .webgpu_wgsl => "select(vec4<f32>(0.0, 0.0, 0.0, 0.0), " ++ src ++ ", " ++ on ++ ")",
            .native_metal => on ++ " ? " ++ src ++ " : float4(0.0f)",
            .webgl2_fragment => on ++ " ? " ++ src ++ " : vec4(0.0)",
            .webgl2_vertex => unreachable,
        },
        .decl = switch (target) {
            .native_wgsl, .webgpu_wgsl => "let",
            .native_metal => "float2",
            .webgl2_fragment => "vec2",
            .webgl2_vertex => unreachable,
        },
        .one = switch (target) {
            .native_wgsl, .webgpu_wgsl => "vec2<f32>(1.0, 1.0)",
            .native_metal => "float2(1.0f)",
            .webgl2_fragment => "vec2(1.0)",
            .webgl2_vertex => unreachable,
        },
    });
}

/// Emits the standalone native WGSL uber-shader (`shaders/uber.wgsl`).
pub fn emitNativeWgsl(writer: anytype) !void {
    try writer.print(
        \\// Burin instanced uber-quad WGSL shader. Edit src/shader_gen.zig to regenerate.
        \\// Consumes the exact 128-byte `Instance` record defined in `src/instance.zig`,
        \\// plus band-indexed quadratic Bezier curve buffers defined in `src/ttf.zig`.
        \\
        \\struct ViewportUniform {{
        \\    size: vec2<f32>,
        \\    atlas_size: vec2<f32>,
        \\}};
        \\
        \\struct Instance {{
        \\    rect: vec4<f32>,
        \\    radii: vec4<f32>,
        \\    fill_rgba: vec4<f32>,
        \\    border_rgba: vec4<f32>,
        \\    shadow_rgba: vec4<f32>,
        \\    clip_rect: vec4<f32>,
        \\    border_width: f32,
        \\    shadow_blur: f32,
        \\    shadow_offset_x: f32,
        \\    shadow_offset_y: f32,
        \\    kind: u32,
        \\    flags: u32,
        \\    node_id: u32,
        \\    z_order: u32,
        \\}};
        \\
        \\struct GpuCurve {{
        \\    p0: vec2<f32>,
        \\    p1: vec2<f32>,
        \\    p2: vec2<f32>,
        \\    _pad: vec2<f32>,
        \\}};
        \\
        \\struct GpuBandHeader {{
        \\    curve_offset: u32,
        \\    curve_count: u32,
        \\    min_bound: f32,
        \\    max_bound: f32,
        \\}};
        \\
        \\@group(0) @binding(0) var<uniform> viewport: ViewportUniform;
        \\@group(0) @binding(1) var<storage, read> instances: array<Instance>;
        \\@group(0) @binding(2) var glyph_atlas: texture_2d<f32>;
        \\@group(0) @binding(3) var glyph_sampler: sampler;
        \\@group(0) @binding(4) var<storage, read> bezier_curves: array<GpuCurve>;
        \\@group(0) @binding(5) var<storage, read> bezier_bands: array<GpuBandHeader>;
        \\@group(0) @binding(6) var image_atlas: texture_2d<f32>;
        \\
        \\const KIND_GLYPH: u32 = {d}u;
        \\const KIND_GLOW: u32 = {d}u;
        \\const KIND_SEGMENT: u32 = {d}u;
        \\const KIND_ARC: u32 = {d}u;
        \\const KIND_IMAGE: u32 = {d}u;
        \\const KIND_BEZIER_GLYPH: u32 = {d}u;
        \\const KIND_SHARD: u32 = {d}u;
        \\
        \\const FLAG_CLIP_ENABLED: u32 = {d}u;
        \\const FLAG_GRADIENT: u32 = {d}u;
        \\const FLAG_SPECULAR_RIM: u32 = {d}u;
        \\const FLAG_BLEND_MULTIPLY: u32 = {d}u;
        \\const NUM_BANDS: u32 = {d}u;
        \\
        \\struct VsOut {{
        \\    @builtin(position) clip_pos: vec4<f32>,
        \\    @location(0) pixel_pos: vec2<f32>,
        \\    @location(1) @interpolate(flat) inst_idx: u32,
        \\}};
        \\
        \\@vertex
        \\fn vs_main(@builtin(vertex_index) vid: u32, @builtin(instance_index) iid: u32) -> VsOut {{
        \\    let inst = instances[iid];
        \\    let grad = (inst.flags & FLAG_GRADIENT) != 0u;
        \\    let spec = (inst.flags & FLAG_SPECULAR_RIM) != 0u;
        \\    let shadow_ox = select(inst.shadow_offset_x, 0.0, grad);
        \\    let shadow_oy = select(inst.shadow_offset_y, 0.0, spec);
        \\    let pad = inst.shadow_blur * 2.5 + max(abs(shadow_ox), abs(shadow_oy)) + 2.0;
        \\
        \\    var min_p = inst.rect.xy - vec2<f32>(pad, pad);
        \\    var max_p = inst.rect.xy + inst.rect.zw + vec2<f32>(pad, pad);
        \\    if (inst.kind == KIND_SEGMENT) {{
        \\        let sp = max(0.5, inst.border_width * 0.5) + inst.shadow_blur + 2.0;
        \\        min_p = min(inst.rect.xy, inst.rect.zw) - vec2<f32>(sp, sp);
        \\        max_p = max(inst.rect.xy, inst.rect.zw) + vec2<f32>(sp, sp);
        \\    }} else if (inst.kind == KIND_ARC) {{
        \\        let ap = inst.rect.z + max(0.5, inst.rect.w * 0.5) + inst.radii.z + 2.0;
        \\        min_p = inst.rect.xy - vec2<f32>(ap, ap);
        \\        max_p = inst.rect.xy + vec2<f32>(ap, ap);
        \\    }} else if (inst.kind == KIND_SHARD) {{
        \\        let shp = max(0.5, inst.border_width * 0.5) + 2.0;
        \\        min_p = min(min(inst.rect.xy, inst.rect.zw), inst.radii.xy) - vec2<f32>(shp, shp);
        \\        max_p = max(max(inst.rect.xy, inst.rect.zw), inst.radii.xy) + vec2<f32>(shp, shp);
        \\        if ((inst.flags & FLAG_CLIP_ENABLED) != 0u) {{
        \\            if (inst.clip_rect.z <= 0.0 || inst.clip_rect.w <= 0.0) {{
        \\                max_p = min_p;
        \\            }} else {{
        \\                let c0 = inst.clip_rect.xy;
        \\                let c1 = c0 + inst.clip_rect.zw;
        \\                min_p = max(min_p, c0);
        \\                max_p = max(min_p, min(max_p, c1));
        \\            }}
        \\        }}
        \\    }}
        \\
        \\    let corner = vec2<f32>(f32((vid == 1u) || (vid == 3u)), f32(vid >= 2u));
        \\    let px = mix(min_p, max_p, corner);
        \\    let ndc = vec2<f32>((px.x / viewport.size.x) * 2.0 - 1.0, 1.0 - (px.y / viewport.size.y) * 2.0);
        \\
        \\    var out: VsOut;
        \\    out.clip_pos = vec4<f32>(ndc, 0.0, 1.0);
        \\    out.pixel_pos = px;
        \\    out.inst_idx = iid;
        \\    return out;
        \\}}
        \\
        \\fn sd_rounded_box(p: vec2<f32>, b: vec2<f32>, r: f32) -> f32 {{
        \\    let q = abs(p) - b + vec2<f32>(r, r);
        \\    return length(max(q, vec2<f32>(0.0, 0.0))) + min(max(q.x, q.y), 0.0) - r;
        \\}}
        \\
        \\fn sd_rounded_box4(p: vec2<f32>, b: vec2<f32>, radii: vec4<f32>) -> f32 {{
        \\    let rx = select(radii.xw, radii.yz, p.x > 0.0);
        \\    let r = select(rx.x, rx.y, p.y > 0.0);
        \\    return sd_rounded_box(p, b, r);
        \\}}
        \\
        \\fn sd_triangle(p: vec2<f32>, p0: vec2<f32>, p1: vec2<f32>, p2: vec2<f32>) -> f32 {{
        \\    let e0 = p1 - p0;
        \\    let e1 = p2 - p1;
        \\    let e2 = p0 - p2;
        \\    let v0 = p - p0;
        \\    let v1 = p - p1;
        \\    let v2 = p - p2;
        \\    let pq0 = v0 - e0 * clamp(dot(v0, e0) / max(dot(e0, e0), 1e-6), 0.0, 1.0);
        \\    let pq1 = v1 - e1 * clamp(dot(v1, e1) / max(dot(e1, e1), 1e-6), 0.0, 1.0);
        \\    let pq2 = v2 - e2 * clamp(dot(v2, e2) / max(dot(e2, e2), 1e-6), 0.0, 1.0);
        \\    let s = select(-1.0, 1.0, (e0.x * e2.y - e0.y * e2.x) >= 0.0);
        \\    let d0 = vec2<f32>(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x));
        \\    let d1 = vec2<f32>(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x));
        \\    let d2 = vec2<f32>(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x));
        \\    let d = min(min(d0, d1), d2);
        \\    return -sqrt(d.x) * select(-1.0, 1.0, d.y >= 0.0);
        \\}}
        \\
        \\fn sd_segment(p: vec2<f32>, a: vec2<f32>, b: vec2<f32>) -> f32 {{
        \\    let pa = p - a;
        \\    let ba = b - a;
        \\    let h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
        \\    return length(pa - ba * h);
        \\}}
        \\
        \\fn porter_duff_over(dst: vec4<f32>, src: vec4<f32>, cov: f32) -> vec4<f32> {{
        \\    let sa = clamp(src.a * cov, 0.0, 1.0);
        \\    if (sa <= 0.0001) {{
        \\        return dst;
        \\    }}
        \\    let inv_sa = 1.0 - sa;
        \\    let out_a = sa + dst.a * inv_sa;
        \\    if (out_a <= 0.0001) {{
        \\        return vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\    }}
        \\    let out_rgb = (src.rgb * sa + dst.rgb * dst.a * inv_sa) / out_a;
        \\    return vec4<f32>(out_rgb, out_a);
        \\}}
        \\
        \\fn calc_root_code(y0: f32, y1: f32, y2: f32) -> u32 {{
        \\    let shift = (select(0u, 4u, y2 > 0.0)) | (select(0u, 2u, y1 > 0.0)) | (select(0u, 1u, y0 > 0.0));
        \\    return (0x2E74u >> (shift * 2u)) & 3u;
        \\}}
        \\
        \\fn solve_quad_roots(y0: f32, y1: f32, y2: f32) -> vec2<f32> {{
        \\    let a = y0 - 2.0 * y1 + y2;
        \\    let b = y0 - y1;
        \\    let c = y0;
        \\    if (abs(a) < 1e-5) {{
        \\        let t = select(0.0, c / (2.0 * b), abs(b) > 1e-6);
        \\        return vec2<f32>(t, t);
        \\    }}
        \\    let s = sqrt(max(0.0, b * b - a * c));
        \\    let inv_a = 1.0 / a;
        \\    return vec2<f32>((b - s) * inv_a, (b + s) * inv_a);
        \\}}
        \\
        \\fn eval_bezier_coverage(em_pos: vec2<f32>, em_bounds: vec4<f32>, band_base: u32, inv_em_px: f32) -> f32 {{
        \\    let span = max(vec2<f32>(1.0, 1.0), em_bounds.zw - em_bounds.xy);
        \\    let bi_y = min(NUM_BANDS - 1u, u32(max(0.0, floor(((em_pos.y - em_bounds.y) / span.y) * f32(NUM_BANDS)))));
        \\    let h_hdr = bezier_bands[band_base + bi_y];
        \\
        \\    var xcov: f32 = 0.0;
        \\    for (var i: u32 = 0u; i < h_hdr.curve_count; i = i + 1u) {{
        \\        let c = bezier_curves[h_hdr.curve_offset + i];
        \\        let p0 = c.p0 - em_pos;
        \\        let p1 = c.p1 - em_pos;
        \\        let p2 = c.p2 - em_pos;
        \\        if (max(p0.x, max(p1.x, p2.x)) * inv_em_px < -0.5) {{ break; }}
        \\        let code = calc_root_code(p0.y, p1.y, p2.y);
        \\        if (code == 0u) {{ continue; }}
        \\        let roots = solve_quad_roots(p0.y, p1.y, p2.y);
        \\        if ((code & 1u) != 0u) {{
        \\            let t = roots.x;
        \\            let ax = (1.0 - t) * (1.0 - t) * p0.x + 2.0 * (1.0 - t) * t * p1.x + t * t * p2.x;
        \\            xcov += clamp(ax * inv_em_px + 0.5, 0.0, 1.0);
        \\        }}
        \\        if ((code & 2u) != 0u) {{
        \\            let t = roots.y;
        \\            let ax = (1.0 - t) * (1.0 - t) * p0.x + 2.0 * (1.0 - t) * t * p1.x + t * t * p2.x;
        \\            xcov -= clamp(ax * inv_em_px + 0.5, 0.0, 1.0);
        \\        }}
        \\    }}
        \\
        \\    let bi_x = min(NUM_BANDS - 1u, u32(max(0.0, floor(((em_pos.x - em_bounds.x) / span.x) * f32(NUM_BANDS)))));
        \\    let v_hdr = bezier_bands[band_base + NUM_BANDS + bi_x];
        \\
        \\    var ycov: f32 = 0.0;
        \\    for (var j: u32 = 0u; j < v_hdr.curve_count; j = j + 1u) {{
        \\        let c = bezier_curves[v_hdr.curve_offset + j];
        \\        let p0 = c.p0 - em_pos;
        \\        let p1 = c.p1 - em_pos;
        \\        let p2 = c.p2 - em_pos;
        \\        if (max(p0.y, max(p1.y, p2.y)) * inv_em_px < -0.5) {{ break; }}
        \\        let code = calc_root_code(p0.x, p1.x, p2.x);
        \\        if (code == 0u) {{ continue; }}
        \\        let roots = solve_quad_roots(p0.x, p1.x, p2.x);
        \\        if ((code & 1u) != 0u) {{
        \\            let t = roots.x;
        \\            let ay = (1.0 - t) * (1.0 - t) * p0.y + 2.0 * (1.0 - t) * t * p1.y + t * t * p2.y;
        \\            ycov -= clamp(ay * inv_em_px + 0.5, 0.0, 1.0);
        \\        }}
        \\        if ((code & 2u) != 0u) {{
        \\            let t = roots.y;
        \\            let ay = (1.0 - t) * (1.0 - t) * p0.y + 2.0 * (1.0 - t) * t * p1.y + t * t * p2.y;
        \\            ycov += clamp(ay * inv_em_px + 0.5, 0.0, 1.0);
        \\        }}
        \\    }}
        \\
        \\    return clamp((clamp(abs(xcov), 0.0, 1.0) + clamp(abs(ycov), 0.0, 1.0)) * 0.5, 0.0, 1.0);
        \\}}
        \\
        \\@fragment
        \\fn fs_main(in: VsOut) -> @location(0) vec4<f32> {{
        \\    let inst = instances[in.inst_idx];
        \\
        \\    if ((inst.flags & FLAG_CLIP_ENABLED) != 0u) {{
        \\        let c0 = inst.clip_rect.xy;
        \\        let c1 = c0 + inst.clip_rect.zw;
        \\        if (inst.clip_rect.z <= 0.0 || inst.clip_rect.w <= 0.0 || in.pixel_pos.x < c0.x || in.pixel_pos.y < c0.y || in.pixel_pos.x > c1.x || in.pixel_pos.y > c1.y) {{
        \\            discard;
        \\        }}
        \\    }}
        \\
        \\    if (inst.kind == KIND_GLYPH) {{
        \\        if (inst.rect.z <= 0.0 || inst.rect.w <= 0.0) {{ discard; }}
        \\        let raw_t = (in.pixel_pos - inst.rect.xy) / inst.rect.zw;
        \\        if (raw_t.x < 0.0 || raw_t.y < 0.0 || raw_t.x > 1.0 || raw_t.y > 1.0) {{ discard; }}
        \\        let uv = mix(inst.radii.xy, inst.radii.zw, raw_t) / viewport.atlas_size;
        \\        let cov = textureSampleLevel(glyph_atlas, glyph_sampler, uv, 0.0).r;
        \\        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
        \\    }}
        \\
        \\    if (inst.kind == KIND_IMAGE) {{
        \\        if (inst.rect.z <= 0.0 || inst.rect.w <= 0.0) {{ discard; }}
        \\{s}
        \\        let half_ext = inst.rect.zw * 0.5;
        \\        let center = inst.rect.xy + half_ext;
        \\        let r = clamp(inst.shadow_offset_x, 0.0, min(half_ext.x, half_ext.y));
        \\        let sd = sd_rounded_box(in.pixel_pos - center, half_ext, r);
        \\        let cov = clamp(0.5 - sd, 0.0, 1.0);
        \\        if (cov <= 0.001) {{ discard; }}
        \\        let t = clamp((in.pixel_pos - inst.rect.xy) / inst.rect.zw, vec2<f32>(0.0, 0.0), vec2<f32>(1.0, 1.0));
        \\{s}
        \\        let tex_dims = vec2<f32>(textureDimensions(image_atlas));
        \\        let uv = mix(inst.radii.xy, inst.radii.zw, tap) / max(tex_dims, vec2<f32>(1.0, 1.0));
        \\        let col = textureSampleLevel(image_atlas, glyph_sampler, uv, 0.0) * inst.fill_rgba;
        \\        var out_col = porter_duff_over(vec4<f32>(0.0, 0.0, 0.0, 0.0), col, cov);
        \\        if (inst.border_width > 0.001 && inst.border_rgba.a > 0.001) {{
        \\            let inner = clamp(0.5 - (sd + inst.border_width), 0.0, 1.0);
        \\            let ring = max(0.0, cov - inner);
        \\            if (ring > 0.001) {{
        \\                out_col = porter_duff_over(out_col, inst.border_rgba, ring);
        \\            }}
        \\        }}
        \\        if ((inst.flags & FLAG_BLEND_MULTIPLY) != 0u) {{
        \\            return vec4<f32>(out_col.rgb * out_col.a, out_col.a);
        \\        }}
        \\        return out_col;
        \\    }}
        \\
        \\    if (inst.kind == KIND_BEZIER_GLYPH) {{
        \\        if (inst.rect.z <= 0.0 || inst.rect.w <= 0.0) {{ discard; }}
        \\        let t = clamp((in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, vec2<f32>(1.0, 1.0)), vec2<f32>(0.0, 0.0), vec2<f32>(1.0, 1.0));
        \\        let em_bounds = inst.radii;
        \\        let em_pos = vec2<f32>(mix(em_bounds.x, em_bounds.z, t.x), mix(em_bounds.w, em_bounds.y, t.y));
        \\        let inv_em_px = inst.rect.w / max(1.0, em_bounds.w - em_bounds.y);
        \\        let cov = eval_bezier_coverage(em_pos, em_bounds, inst.node_id, inv_em_px);
        \\        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
        \\    }}
        \\
        \\    if (inst.kind == KIND_GLOW) {{
        \\        if (inst.rect.z <= 0.0 || inst.rect.w <= 0.0) {{ discard; }}
        \\        let half_ext = inst.rect.zw * 0.5;
        \\        let center = inst.rect.xy + half_ext;
        \\        let d = length((in.pixel_pos - center) / max(half_ext, vec2<f32>(1e-4, 1e-4)));
        \\        let t = clamp(1.0 - d, 0.0, 1.0);
        \\        let falloff = t * t * (3.0 - 2.0 * t);
        \\        if (falloff <= 0.001) {{ discard; }}
        \\        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * falloff);
        \\    }}
        \\
        \\    if (inst.kind == KIND_SHARD) {{
        \\        let p0 = inst.rect.xy;
        \\        let p1 = inst.rect.zw;
        \\        let p2 = inst.radii.xy;
        \\        let e0 = p1 - p0;
        \\        let e2 = p0 - p2;
        \\        if (abs(e0.x * e2.y - e0.y * e2.x) <= 1e-4) {{ discard; }}
        \\        let d = sd_triangle(in.pixel_pos, p0, p1, p2);
        \\        var out_col = vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\        let cov = clamp(0.5 - d, 0.0, 1.0);
        \\        if (cov > 0.001) {{
        \\            out_col = porter_duff_over(out_col, inst.fill_rgba, cov);
        \\        }}
        \\        if (inst.border_width > 0.05 && inst.border_rgba.a > 0.001) {{
        \\            let bcov = clamp(0.5 - (abs(d) - inst.border_width * 0.5), 0.0, 1.0);
        \\            if (bcov > 0.001) {{
        \\                out_col = porter_duff_over(out_col, inst.border_rgba, bcov);
        \\            }}
        \\        }}
        \\        if (out_col.a <= 0.001) {{ discard; }}
        \\        return out_col;
        \\    }}
        \\
        \\    if (inst.kind == KIND_SEGMENT) {{
        \\        let r = max(0.5, inst.border_width * 0.5);
        \\        let d = sd_segment(in.pixel_pos, inst.rect.xy, inst.rect.zw);
        \\        var out_col = vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\        if (inst.shadow_blur > 0.1 && inst.shadow_rgba.a > 0.001 && d < r + inst.shadow_blur) {{
        \\            let gt = clamp(1.0 - (d - r) / inst.shadow_blur, 0.0, 1.0);
        \\            out_col = porter_duff_over(out_col, inst.shadow_rgba, gt * gt);
        \\        }}
        \\        let cov = clamp(0.5 + (r - d), 0.0, 1.0);
        \\        if (cov > 0.001) {{
        \\            out_col = porter_duff_over(out_col, inst.fill_rgba, cov);
        \\        }}
        \\        if (out_col.a <= 0.001) {{ discard; }}
        \\        return out_col;
        \\    }}
        \\
        \\    if (inst.kind == KIND_ARC) {{
        \\        let radius = inst.rect.z;
        \\        let sweep = clamp(inst.radii.y, 0.0, 6.2831853);
        \\        if (radius <= 0.5 || sweep <= 0.001) {{ discard; }}
        \\        let d = in.pixel_pos - inst.rect.xy;
        \\        let half_t = max(0.5, inst.rect.w * 0.5);
        \\        let raw_rel = atan2(d.y, d.x) - inst.radii.x;
        \\        let rel = raw_rel - floor(raw_rel / 6.2831853) * 6.2831853;
        \\        var arc_d = abs(length(d) - radius);
        \\        if (rel > sweep) {{
        \\            let c0 = vec2<f32>(cos(inst.radii.x), sin(inst.radii.x)) * radius;
        \\            let end_a = inst.radii.x + sweep;
        \\            let c1 = vec2<f32>(cos(end_a), sin(end_a)) * radius;
        \\            arc_d = min(length(d - c0), length(d - c1));
        \\        }}
        \\        var out_col = vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\        let glow = inst.radii.z;
        \\        if (glow > 0.1 && inst.shadow_rgba.a > 0.001 && arc_d < half_t + glow) {{
        \\            let gt = clamp(1.0 - (arc_d - half_t) / glow, 0.0, 1.0);
        \\            out_col = porter_duff_over(out_col, inst.shadow_rgba, gt * gt);
        \\        }}
        \\        let cov = clamp(0.5 + (half_t - arc_d), 0.0, 1.0);
        \\        if (cov > 0.001) {{
        \\            out_col = porter_duff_over(out_col, inst.fill_rgba, cov);
        \\        }}
        \\        if (out_col.a <= 0.001) {{ discard; }}
        \\        return out_col;
        \\    }}
        \\
        \\    if (inst.rect.z <= 0.0 || inst.rect.w <= 0.0) {{ discard; }}
        \\    let half_ext = inst.rect.zw * 0.5;
        \\    let center = inst.rect.xy + half_ext;
        \\    let max_r = min(half_ext.x, half_ext.y);
        \\    let r4 = clamp(inst.radii, vec4<f32>(0.0, 0.0, 0.0, 0.0), vec4<f32>(max_r, max_r, max_r, max_r));
        \\    let grad = (inst.flags & FLAG_GRADIENT) != 0u;
        \\    let spec = (inst.flags & FLAG_SPECULAR_RIM) != 0u;
        \\    let shadow_ox = select(inst.shadow_offset_x, 0.0, grad);
        \\    let shadow_oy = select(inst.shadow_offset_y, 0.0, spec);
        \\
        \\    var out_col = vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\    if (inst.shadow_rgba.a > 0.001 && inst.shadow_blur > 0.001) {{
        \\        let sd_shadow = sd_rounded_box4(in.pixel_pos - (center + vec2<f32>(shadow_ox, shadow_oy)), half_ext, r4);
        \\        let sigma = max(0.5, inst.shadow_blur * 0.5);
        \\        let s_cov = 1.0 - smoothstep(-sigma * 0.5, sigma * 2.0, sd_shadow);
        \\        if (s_cov > 0.001) {{
        \\            out_col = porter_duff_over(out_col, inst.shadow_rgba, s_cov);
        \\        }}
        \\    }}
        \\
        \\    let sd = sd_rounded_box4(in.pixel_pos - center, half_ext, r4);
        \\    let fill_cov = clamp(0.5 - sd, 0.0, 1.0);
        \\    let ny = (in.pixel_pos.y - inst.rect.y) / max(1.0, inst.rect.w);
        \\    if (fill_cov > 0.001) {{
        \\        var col = inst.fill_rgba;
        \\        if (grad) {{
        \\            let nx = (in.pixel_pos.x - inst.rect.x) / max(1.0, inst.rect.z);
        \\            let ang = inst.shadow_offset_x;
        \\            let t = clamp((nx - 0.5) * cos(ang) + (ny - 0.5) * sin(ang) + 0.5, 0.0, 1.0);
        \\            col = mix(inst.fill_rgba, inst.border_rgba, t);
        \\        }}
        \\        if (col.a > 0.001) {{
        \\            out_col = porter_duff_over(out_col, col, fill_cov);
        \\        }}
        \\    }}
        \\
        \\    if (!grad && inst.border_width > 0.001 && inst.border_rgba.a > 0.001 && fill_cov > 0.001) {{
        \\        let inner_cov = clamp(0.5 - (sd + inst.border_width), 0.0, 1.0);
        \\        let ring_cov = max(0.0, fill_cov - inner_cov);
        \\        if (ring_cov > 0.001) {{
        \\            out_col = porter_duff_over(out_col, inst.border_rgba, ring_cov);
        \\        }}
        \\    }}
        \\
        \\    if (spec && fill_cov > 0.001) {{
        \\        let inner_cov = clamp(0.5 - (sd + 1.4), 0.0, 1.0);
        \\        let rim_cov = max(0.0, fill_cov - inner_cov);
        \\        let top_bias = clamp(1.25 - ny * 1.6, 0.15, 1.0);
        \\        if (rim_cov > 0.001) {{
        \\            out_col = porter_duff_over(out_col, vec4<f32>(1.0, 1.0, 1.0, 0.45 * top_bias), rim_cov);
        \\        }}
        \\    }}
        \\
        \\    if (out_col.a <= 0.001) {{ discard; }}
        \\    return out_col;
        \\}}
        \\
    , .{
        KIND_GLYPH,
        KIND_GLOW,
        KIND_SEGMENT,
        KIND_ARC,
        KIND_IMAGE,
        KIND_BEZIER_GLYPH,
        KIND_SHARD,
        FLAG_CLIP_ENABLED,
        FLAG_GRADIENT,
        FLAG_SPECULAR_RIM,
        FLAG_BLEND_MULTIPLY,
        NUM_BANDS,
        imageUvGuard(.native_wgsl),
        imageTapClamp(.native_wgsl),
    });
}

/// Emits the standalone native Apple Metal shader (`shaders/uber.metal`).
pub fn emitNativeMetal(writer: anytype) !void {
    try writer.print(
        \\#include <metal_stdlib>
        \\using namespace metal;
        \\
        \\// Burin native Apple Metal instanced uber-quad shader. Edit src/shader_gen.zig to regenerate.
        \\// Consumes the exact 128-byte `Instance` record defined in `src/instance.zig`,
        \\// plus band-indexed quadratic Bezier curve buffers defined in `src/ttf.zig`.
        \\
        \\struct ViewportUniform {{
        \\    float2 size;
        \\    float2 atlas_size;
        \\}};
        \\
        \\struct Instance {{
        \\    float4 rect;
        \\    float4 radii;
        \\    float4 fill_rgba;
        \\    float4 border_rgba;
        \\    float4 shadow_rgba;
        \\    float4 clip_rect;
        \\    float border_width;
        \\    float shadow_blur;
        \\    float shadow_offset_x;
        \\    float shadow_offset_y;
        \\    uint kind;
        \\    uint flags;
        \\    uint node_id;
        \\    uint z_order;
        \\}};
        \\
        \\struct GpuCurve {{
        \\    float2 p0;
        \\    float2 p1;
        \\    float2 p2;
        \\    float2 _pad;
        \\}};
        \\
        \\struct GpuBandHeader {{
        \\    uint curve_offset;
        \\    uint curve_count;
        \\    float min_bound;
        \\    float max_bound;
        \\}};
        \\
        \\constant uint KIND_GLYPH        = {d}u;
        \\constant uint KIND_GLOW         = {d}u;
        \\constant uint KIND_SEGMENT      = {d}u;
        \\constant uint KIND_ARC          = {d}u;
        \\constant uint KIND_IMAGE        = {d}u;
        \\constant uint KIND_BEZIER_GLYPH = {d}u;
        \\constant uint KIND_SHARD        = {d}u;
        \\
        \\constant uint FLAG_CLIP_ENABLED = {d}u;
        \\constant uint FLAG_GRADIENT     = {d}u;
        \\constant uint FLAG_SPECULAR_RIM = {d}u;
        \\constant uint FLAG_BLEND_MULTIPLY = {d}u;
        \\constant uint NUM_BANDS         = {d}u;
        \\
        \\struct VsOut {{
        \\    float4 clip_pos [[position]];
        \\    float2 pixel_pos;
        \\    uint inst_idx [[flat]];
        \\}};
        \\
        \\vertex VsOut vs_main(
        \\    uint vid [[vertex_id]],
        \\    uint iid [[instance_id]],
        \\    constant ViewportUniform& viewport [[buffer(0)]],
        \\    device const Instance* instances [[buffer(1)]]
        \\) {{
        \\    Instance inst = instances[iid];
        \\    bool grad = (inst.flags & FLAG_GRADIENT) != 0u;
        \\    bool spec = (inst.flags & FLAG_SPECULAR_RIM) != 0u;
        \\    float shadow_ox = grad ? 0.0f : inst.shadow_offset_x;
        \\    float shadow_oy = spec ? 0.0f : inst.shadow_offset_y;
        \\    float pad = inst.shadow_blur * 2.5f + max(abs(shadow_ox), abs(shadow_oy)) + 2.0f;
        \\
        \\    float2 min_p = inst.rect.xy - float2(pad, pad);
        \\    float2 max_p = inst.rect.xy + inst.rect.zw + float2(pad, pad);
        \\
        \\    if (inst.kind == KIND_SEGMENT) {{
        \\        float sp = max(0.5f, inst.border_width * 0.5f) + inst.shadow_blur + 2.0f;
        \\        min_p = min(inst.rect.xy, inst.rect.zw) - float2(sp, sp);
        \\        max_p = max(inst.rect.xy, inst.rect.zw) + float2(sp, sp);
        \\    }} else if (inst.kind == KIND_ARC) {{
        \\        float ap = inst.rect.z + max(0.5f, inst.rect.w * 0.5f) + inst.radii.z + 2.0f;
        \\        min_p = inst.rect.xy - float2(ap, ap);
        \\        max_p = inst.rect.xy + float2(ap, ap);
        \\    }} else if (inst.kind == KIND_SHARD) {{
        \\        float shp = max(0.5f, inst.border_width * 0.5f) + 2.0f;
        \\        min_p = min(min(inst.rect.xy, inst.rect.zw), inst.radii.xy) - float2(shp, shp);
        \\        max_p = max(max(inst.rect.xy, inst.rect.zw), inst.radii.xy) + float2(shp, shp);
        \\        if ((inst.flags & FLAG_CLIP_ENABLED) != 0u) {{
        \\            if (inst.clip_rect.z <= 0.0f || inst.clip_rect.w <= 0.0f) {{
        \\                max_p = min_p;
        \\            }} else {{
        \\                float2 c0 = inst.clip_rect.xy;
        \\                float2 c1 = c0 + inst.clip_rect.zw;
        \\                min_p = max(min_p, c0);
        \\                max_p = max(min_p, min(max_p, c1));
        \\            }}
        \\        }}
        \\    }}
        \\
        \\    float2 corner = float2(float((vid == 1u) || (vid == 3u)), float(vid >= 2u));
        \\    float2 px = mix(min_p, max_p, corner);
        \\    float2 ndc = float2((px.x / viewport.size.x) * 2.0f - 1.0f, 1.0f - (px.y / viewport.size.y) * 2.0f);
        \\
        \\    VsOut out;
        \\    out.clip_pos = float4(ndc, 0.0f, 1.0f);
        \\    out.pixel_pos = px;
        \\    out.inst_idx = iid;
        \\    return out;
        \\}}
        \\
        \\static inline float sd_rounded_box(float2 p, float2 b, float r) {{
        \\    float2 q = abs(p) - b + float2(r, r);
        \\    return length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - r;
        \\}}
        \\
        \\static inline float sd_rounded_box4(float2 p, float2 b, float4 radii) {{
        \\    float2 rx = (p.x > 0.0f) ? radii.yz : radii.xw;
        \\    float r = (p.y > 0.0f) ? rx.y : rx.x;
        \\    return sd_rounded_box(p, b, r);
        \\}}
        \\
        \\static inline float sd_triangle(float2 p, float2 p0, float2 p1, float2 p2) {{
        \\    float2 e0 = p1 - p0;
        \\    float2 e1 = p2 - p1;
        \\    float2 e2 = p0 - p2;
        \\    float2 v0 = p - p0;
        \\    float2 v1 = p - p1;
        \\    float2 v2 = p - p2;
        \\    float2 pq0 = v0 - e0 * clamp(dot(v0, e0) / max(dot(e0, e0), 1e-6f), 0.0f, 1.0f);
        \\    float2 pq1 = v1 - e1 * clamp(dot(v1, e1) / max(dot(e1, e1), 1e-6f), 0.0f, 1.0f);
        \\    float2 pq2 = v2 - e2 * clamp(dot(v2, e2) / max(dot(e2, e2), 1e-6f), 0.0f, 1.0f);
        \\    float s = ((e0.x * e2.y - e0.y * e2.x) >= 0.0f) ? 1.0f : -1.0f;
        \\    float2 d0 = float2(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x));
        \\    float2 d1 = float2(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x));
        \\    float2 d2 = float2(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x));
        \\    float2 d = min(min(d0, d1), d2);
        \\    return -sqrt(d.x) * ((d.y >= 0.0f) ? 1.0f : -1.0f);
        \\}}
        \\
        \\static inline float sd_segment(float2 p, float2 a, float2 b) {{
        \\    float2 pa = p - a;
        \\    float2 ba = b - a;
        \\    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6f), 0.0f, 1.0f);
        \\    return length(pa - ba * h);
        \\}}
        \\
        \\static inline float4 porter_duff_over(float4 dst, float4 src, float cov) {{
        \\    float sa = clamp(src.a * cov, 0.0f, 1.0f);
        \\    if (sa <= 0.0001f) {{
        \\        return dst;
        \\    }}
        \\    float inv_sa = 1.0f - sa;
        \\    float out_a = sa + dst.a * inv_sa;
        \\    if (out_a <= 0.0001f) {{
        \\        return float4(0.0f);
        \\    }}
        \\    float3 out_rgb = (src.rgb * sa + dst.rgb * dst.a * inv_sa) / out_a;
        \\    return float4(out_rgb, out_a);
        \\}}
        \\
        \\static inline uint calc_root_code(float y0, float y1, float y2) {{
        \\    uint shift = (y2 > 0.0f ? 4u : 0u) | (y1 > 0.0f ? 2u : 0u) | (y0 > 0.0f ? 1u : 0u);
        \\    return (0x2E74u >> (shift * 2u)) & 3u;
        \\}}
        \\
        \\static inline float2 solve_quad_roots(float y0, float y1, float y2) {{
        \\    float a = y0 - 2.0f * y1 + y2;
        \\    float b = y0 - y1;
        \\    float c = y0;
        \\    if (abs(a) < 1e-5f) {{
        \\        float t = abs(b) > 1e-6f ? (c / (2.0f * b)) : 0.0f;
        \\        return float2(t, t);
        \\    }}
        \\    float s = sqrt(max(0.0f, b * b - a * c));
        \\    float inv_a = 1.0f / a;
        \\    return float2((b - s) * inv_a, (b + s) * inv_a);
        \\}}
        \\
        \\static inline float eval_bezier_coverage(
        \\    float2 em_pos,
        \\    float4 em_bounds,
        \\    uint band_base,
        \\    float inv_em_px,
        \\    device const GpuCurve* bezier_curves,
        \\    device const GpuBandHeader* bezier_bands
        \\) {{
        \\    float2 span = max(float2(1.0f), em_bounds.zw - em_bounds.xy);
        \\    uint bi_y = min(NUM_BANDS - 1u, uint(max(0.0f, floor(((em_pos.y - em_bounds.y) / span.y) * float(NUM_BANDS)))));
        \\    GpuBandHeader h_hdr = bezier_bands[band_base + bi_y];
        \\
        \\    float xcov = 0.0f;
        \\    for (uint i = 0u; i < h_hdr.curve_count; i = i + 1u) {{
        \\        GpuCurve c = bezier_curves[h_hdr.curve_offset + i];
        \\        float2 p0 = c.p0 - em_pos;
        \\        float2 p1 = c.p1 - em_pos;
        \\        float2 p2 = c.p2 - em_pos;
        \\        if (max(p0.x, max(p1.x, p2.x)) * inv_em_px < -0.5f) {{ break; }}
        \\        uint code = calc_root_code(p0.y, p1.y, p2.y);
        \\        if (code == 0u) {{ continue; }}
        \\        float2 roots = solve_quad_roots(p0.y, p1.y, p2.y);
        \\        if ((code & 1u) != 0u) {{
        \\            float t = roots.x;
        \\            float ax = (1.0f - t) * (1.0f - t) * p0.x + 2.0f * (1.0f - t) * t * p1.x + t * t * p2.x;
        \\            xcov += clamp(ax * inv_em_px + 0.5f, 0.0f, 1.0f);
        \\        }}
        \\        if ((code & 2u) != 0u) {{
        \\            float t = roots.y;
        \\            float ax = (1.0f - t) * (1.0f - t) * p0.x + 2.0f * (1.0f - t) * t * p1.x + t * t * p2.x;
        \\            xcov -= clamp(ax * inv_em_px + 0.5f, 0.0f, 1.0f);
        \\        }}
        \\    }}
        \\
        \\    uint bi_x = min(NUM_BANDS - 1u, uint(max(0.0f, floor(((em_pos.x - em_bounds.x) / span.x) * float(NUM_BANDS)))));
        \\    GpuBandHeader v_hdr = bezier_bands[band_base + NUM_BANDS + bi_x];
        \\
        \\    float ycov = 0.0f;
        \\    for (uint j = 0u; j < v_hdr.curve_count; j = j + 1u) {{
        \\        GpuCurve c = bezier_curves[v_hdr.curve_offset + j];
        \\        float2 p0 = c.p0 - em_pos;
        \\        float2 p1 = c.p1 - em_pos;
        \\        float2 p2 = c.p2 - em_pos;
        \\        if (max(p0.y, max(p1.y, p2.y)) * inv_em_px < -0.5f) {{ break; }}
        \\        uint code = calc_root_code(p0.x, p1.x, p2.x);
        \\        if (code == 0u) {{ continue; }}
        \\        float2 roots = solve_quad_roots(p0.x, p1.x, p2.x);
        \\        if ((code & 1u) != 0u) {{
        \\            float t = roots.x;
        \\            float ay = (1.0f - t) * (1.0f - t) * p0.y + 2.0f * (1.0f - t) * t * p1.y + t * t * p2.y;
        \\            ycov -= clamp(ay * inv_em_px + 0.5f, 0.0f, 1.0f);
        \\        }}
        \\        if ((code & 2u) != 0u) {{
        \\            float t = roots.y;
        \\            float ay = (1.0f - t) * (1.0f - t) * p0.y + 2.0f * (1.0f - t) * t * p1.y + t * t * p2.y;
        \\            ycov += clamp(ay * inv_em_px + 0.5f, 0.0f, 1.0f);
        \\        }}
        \\    }}
        \\
        \\    return clamp((clamp(abs(xcov), 0.0f, 1.0f) + clamp(abs(ycov), 0.0f, 1.0f)) * 0.5f, 0.0f, 1.0f);
        \\}}
        \\
        \\fragment float4 fs_main(
        \\    VsOut in [[stage_in]],
        \\    constant ViewportUniform& viewport [[buffer(0)]],
        \\    device const Instance* instances [[buffer(1)]],
        \\    device const GpuCurve* bezier_curves [[buffer(2)]],
        \\    device const GpuBandHeader* bezier_bands [[buffer(3)]],
        \\    texture2d<float> glyph_atlas [[texture(0)]],
        \\    texture2d<float> image_atlas [[texture(1)]],
        \\    sampler glyph_sampler [[sampler(0)]]
        \\) {{
        \\    Instance inst = instances[in.inst_idx];
        \\
        \\    if ((inst.flags & FLAG_CLIP_ENABLED) != 0u) {{
        \\        float2 c0 = inst.clip_rect.xy;
        \\        float2 c1 = c0 + inst.clip_rect.zw;
        \\        if (inst.clip_rect.z <= 0.0f || inst.clip_rect.w <= 0.0f || in.pixel_pos.x < c0.x || in.pixel_pos.y < c0.y || in.pixel_pos.x > c1.x || in.pixel_pos.y > c1.y) {{
        \\            discard_fragment();
        \\        }}
        \\    }}
        \\
        \\    if (inst.kind == KIND_GLYPH) {{
        \\        if (inst.rect.z <= 0.0f || inst.rect.w <= 0.0f) {{ discard_fragment(); }}
        \\        float2 raw_t = (in.pixel_pos - inst.rect.xy) / inst.rect.zw;
        \\        if (raw_t.x < 0.0f || raw_t.y < 0.0f || raw_t.x > 1.0f || raw_t.y > 1.0f) {{ discard_fragment(); }}
        \\        float2 uv = mix(inst.radii.xy, inst.radii.zw, raw_t) / viewport.atlas_size;
        \\        float cov = glyph_atlas.sample(glyph_sampler, uv).r;
        \\        return float4(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
        \\    }}
        \\
        \\    if (inst.kind == KIND_IMAGE) {{
        \\        if (inst.rect.z <= 0.0f || inst.rect.w <= 0.0f) {{ discard_fragment(); }}
        \\{s}
        \\        float2 half_ext = inst.rect.zw * 0.5f;
        \\        float2 center = inst.rect.xy + half_ext;
        \\        float r = clamp(inst.shadow_offset_x, 0.0f, min(half_ext.x, half_ext.y));
        \\        float sd = sd_rounded_box(in.pixel_pos - center, half_ext, r);
        \\        float cov = clamp(0.5f - sd, 0.0f, 1.0f);
        \\        if (cov <= 0.001f) {{ discard_fragment(); }}
        \\        float2 t = clamp((in.pixel_pos - inst.rect.xy) / inst.rect.zw, float2(0.0f), float2(1.0f));
        \\{s}
        \\        float2 tex_dims = float2(image_atlas.get_width(), image_atlas.get_height());
        \\        float2 uv = mix(inst.radii.xy, inst.radii.zw, tap) / max(tex_dims, float2(1.0f));
        \\        float4 col = image_atlas.sample(glyph_sampler, uv) * inst.fill_rgba;
        \\        float4 out_col = porter_duff_over(float4(0.0f), col, cov);
        \\        if (inst.border_width > 0.001f && inst.border_rgba.a > 0.001f) {{
        \\            float inner = clamp(0.5f - (sd + inst.border_width), 0.0f, 1.0f);
        \\            float ring = max(0.0f, cov - inner);
        \\            if (ring > 0.001f) {{
        \\                out_col = porter_duff_over(out_col, inst.border_rgba, ring);
        \\            }}
        \\        }}
        \\        if ((inst.flags & FLAG_BLEND_MULTIPLY) != 0u) {{
        \\            return float4(out_col.rgb * out_col.a, out_col.a);
        \\        }}
        \\        return out_col;
        \\    }}
        \\
        \\    if (inst.kind == KIND_BEZIER_GLYPH) {{
        \\        if (inst.rect.z <= 0.0f || inst.rect.w <= 0.0f) {{ discard_fragment(); }}
        \\        float2 t = clamp((in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, float2(1.0f)), float2(0.0f), float2(1.0f));
        \\        float4 em_bounds = inst.radii;
        \\        float2 em_pos = float2(mix(em_bounds.x, em_bounds.z, t.x), mix(em_bounds.w, em_bounds.y, t.y));
        \\        float inv_em_px = inst.rect.w / max(1.0f, em_bounds.w - em_bounds.y);
        \\        float cov = eval_bezier_coverage(em_pos, em_bounds, inst.node_id, inv_em_px, bezier_curves, bezier_bands);
        \\        return float4(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
        \\    }}
        \\
        \\    if (inst.kind == KIND_GLOW) {{
        \\        if (inst.rect.z <= 0.0f || inst.rect.w <= 0.0f) {{ discard_fragment(); }}
        \\        float2 half_ext = inst.rect.zw * 0.5f;
        \\        float2 center = inst.rect.xy + half_ext;
        \\        float d = length((in.pixel_pos - center) / max(half_ext, float2(1e-4f)));
        \\        float t = clamp(1.0f - d, 0.0f, 1.0f);
        \\        float falloff = t * t * (3.0f - 2.0f * t);
        \\        if (falloff <= 0.001f) {{ discard_fragment(); }}
        \\        return float4(inst.fill_rgba.rgb, inst.fill_rgba.a * falloff);
        \\    }}
        \\
        \\    if (inst.kind == KIND_SHARD) {{
        \\        float2 p0 = inst.rect.xy;
        \\        float2 p1 = inst.rect.zw;
        \\        float2 p2 = inst.radii.xy;
        \\        float2 e0 = p1 - p0;
        \\        float2 e2 = p0 - p2;
        \\        if (fabs(e0.x * e2.y - e0.y * e2.x) <= 1e-4f) {{ discard_fragment(); }}
        \\        float d = sd_triangle(in.pixel_pos, p0, p1, p2);
        \\        float4 out_col = float4(0.0f);
        \\        float cov = clamp(0.5f - d, 0.0f, 1.0f);
        \\        if (cov > 0.001f) {{
        \\            out_col = porter_duff_over(out_col, inst.fill_rgba, cov);
        \\        }}
        \\        if (inst.border_width > 0.05f && inst.border_rgba.a > 0.001f) {{
        \\            float bcov = clamp(0.5f - (fabs(d) - inst.border_width * 0.5f), 0.0f, 1.0f);
        \\            if (bcov > 0.001f) {{
        \\                out_col = porter_duff_over(out_col, inst.border_rgba, bcov);
        \\            }}
        \\        }}
        \\        if (out_col.a <= 0.001f) {{ discard_fragment(); }}
        \\        return out_col;
        \\    }}
        \\
        \\    if (inst.kind == KIND_SEGMENT) {{
        \\        float r = max(0.5f, inst.border_width * 0.5f);
        \\        float d = sd_segment(in.pixel_pos, inst.rect.xy, inst.rect.zw);
        \\        float4 out_col = float4(0.0f);
        \\        if (inst.shadow_blur > 0.1f && inst.shadow_rgba.a > 0.001f && d < r + inst.shadow_blur) {{
        \\            float gt = clamp(1.0f - (d - r) / inst.shadow_blur, 0.0f, 1.0f);
        \\            out_col = porter_duff_over(out_col, inst.shadow_rgba, gt * gt);
        \\        }}
        \\        float cov = clamp(0.5f + (r - d), 0.0f, 1.0f);
        \\        if (cov > 0.001f) {{
        \\            out_col = porter_duff_over(out_col, inst.fill_rgba, cov);
        \\        }}
        \\        if (out_col.a <= 0.001f) {{ discard_fragment(); }}
        \\        return out_col;
        \\    }}
        \\
        \\    if (inst.kind == KIND_ARC) {{
        \\        float radius = inst.rect.z;
        \\        float sweep = clamp(inst.radii.y, 0.0f, 6.2831853f);
        \\        if (radius <= 0.5f || sweep <= 0.001f) {{ discard_fragment(); }}
        \\        float2 d = in.pixel_pos - inst.rect.xy;
        \\        float half_t = max(0.5f, inst.rect.w * 0.5f);
        \\        float raw_rel = atan2(d.y, d.x) - inst.radii.x;
        \\        float rel = raw_rel - floor(raw_rel / 6.2831853f) * 6.2831853f;
        \\        float arc_d = abs(length(d) - radius);
        \\        if (rel > sweep) {{
        \\            float2 c0 = float2(cos(inst.radii.x), sin(inst.radii.x)) * radius;
        \\            float end_a = inst.radii.x + sweep;
        \\            float2 c1 = float2(cos(end_a), sin(end_a)) * radius;
        \\            arc_d = min(length(d - c0), length(d - c1));
        \\        }}
        \\        float4 out_col = float4(0.0f);
        \\        float glow = inst.radii.z;
        \\        if (glow > 0.1f && inst.shadow_rgba.a > 0.001f && arc_d < half_t + glow) {{
        \\            float gt = clamp(1.0f - (arc_d - half_t) / glow, 0.0f, 1.0f);
        \\            out_col = porter_duff_over(out_col, inst.shadow_rgba, gt * gt);
        \\        }}
        \\        float cov = clamp(0.5f + (half_t - arc_d), 0.0f, 1.0f);
        \\        if (cov > 0.001f) {{
        \\            out_col = porter_duff_over(out_col, inst.fill_rgba, cov);
        \\        }}
        \\        if (out_col.a <= 0.001f) {{ discard_fragment(); }}
        \\        return out_col;
        \\    }}
        \\
        \\    if (inst.rect.z <= 0.0f || inst.rect.w <= 0.0f) {{ discard_fragment(); }}
        \\    float2 half_ext = inst.rect.zw * 0.5f;
        \\    float2 center = inst.rect.xy + half_ext;
        \\    float max_r = min(half_ext.x, half_ext.y);
        \\    float4 r4 = clamp(inst.radii, float4(0.0f), float4(max_r));
        \\    bool grad = (inst.flags & FLAG_GRADIENT) != 0u;
        \\    bool spec = (inst.flags & FLAG_SPECULAR_RIM) != 0u;
        \\    float shadow_ox = grad ? 0.0f : inst.shadow_offset_x;
        \\    float shadow_oy = spec ? 0.0f : inst.shadow_offset_y;
        \\
        \\    float4 out_col = float4(0.0f);
        \\    if (inst.shadow_rgba.a > 0.001f && inst.shadow_blur > 0.001f) {{
        \\        float sd_shadow = sd_rounded_box4(in.pixel_pos - (center + float2(shadow_ox, shadow_oy)), half_ext, r4);
        \\        float sigma = max(0.5f, inst.shadow_blur * 0.5f);
        \\        float s_cov = 1.0f - smoothstep(-sigma * 0.5f, sigma * 2.0f, sd_shadow);
        \\        if (s_cov > 0.001f) {{
        \\            out_col = porter_duff_over(out_col, inst.shadow_rgba, s_cov);
        \\        }}
        \\    }}
        \\
        \\    float sd = sd_rounded_box4(in.pixel_pos - center, half_ext, r4);
        \\    float fill_cov = clamp(0.5f - sd, 0.0f, 1.0f);
        \\    float ny = (in.pixel_pos.y - inst.rect.y) / max(1.0f, inst.rect.w);
        \\    if (fill_cov > 0.001f) {{
        \\        float4 col = inst.fill_rgba;
        \\        if (grad) {{
        \\            float nx = (in.pixel_pos.x - inst.rect.x) / max(1.0f, inst.rect.z);
        \\            float ang = inst.shadow_offset_x;
        \\            float t = clamp((nx - 0.5f) * cos(ang) + (ny - 0.5f) * sin(ang) + 0.5f, 0.0f, 1.0f);
        \\            col = mix(inst.fill_rgba, inst.border_rgba, t);
        \\        }}
        \\        if (col.a > 0.001f) {{
        \\            out_col = porter_duff_over(out_col, col, fill_cov);
        \\        }}
        \\    }}
        \\
        \\    if (!grad && inst.border_width > 0.001f && inst.border_rgba.a > 0.001f && fill_cov > 0.001f) {{
        \\        float inner_cov = clamp(0.5f - (sd + inst.border_width), 0.0f, 1.0f);
        \\        float ring_cov = max(0.0f, fill_cov - inner_cov);
        \\        if (ring_cov > 0.001f) {{
        \\            out_col = porter_duff_over(out_col, inst.border_rgba, ring_cov);
        \\        }}
        \\    }}
        \\
        \\    if (spec && fill_cov > 0.001f) {{
        \\        float inner_cov = clamp(0.5f - (sd + 1.4f), 0.0f, 1.0f);
        \\        float rim_cov = max(0.0f, fill_cov - inner_cov);
        \\        float top_bias = clamp(1.25f - ny * 1.6f, 0.15f, 1.0f);
        \\        if (rim_cov > 0.001f) {{
        \\            out_col = porter_duff_over(out_col, float4(1.0f, 1.0f, 1.0f, 0.45f * top_bias), rim_cov);
        \\        }}
        \\    }}
        \\
        \\    if (out_col.a <= 0.001f) {{ discard_fragment(); }}
        \\    return out_col;
        \\}}
        \\
    , .{
        KIND_GLYPH,
        KIND_GLOW,
        KIND_SEGMENT,
        KIND_ARC,
        KIND_IMAGE,
        KIND_BEZIER_GLYPH,
        KIND_SHARD,
        FLAG_CLIP_ENABLED,
        FLAG_GRADIENT,
        FLAG_SPECULAR_RIM,
        FLAG_BLEND_MULTIPLY,
        NUM_BANDS,
        imageUvGuard(.native_metal),
        imageTapClamp(.native_metal),
    });
}

/// Emits the WebGL2 GLSL ES 3.00 instanced vertex shader.
pub fn emitWebGl2Vertex(writer: anytype) !void {
    // Quad corners come from comparisons, not a dynamically indexed local array: the Android
    // emulator's SwiftShader GLES translator turns that lookup into degenerate triangles.
    try writer.print(
        \\#version 300 es
        \\precision highp float;
        \\layout(location = 0) in vec4 i_rect;
        \\layout(location = 1) in vec4 i_radii;
        \\layout(location = 2) in vec4 i_fill_rgba;
        \\layout(location = 3) in vec4 i_border_rgba;
        \\layout(location = 4) in vec4 i_shadow_rgba;
        \\layout(location = 5) in vec4 i_clip_rect;
        \\layout(location = 6) in vec4 i_params;
        \\layout(location = 7) in uvec4 i_meta;
        \\uniform vec2 u_viewport;
        \\out vec2 v_logical_pos;
        \\flat out vec4 v_rect;
        \\flat out vec4 v_radii;
        \\flat out vec4 v_fill_rgba;
        \\flat out vec4 v_border_rgba;
        \\flat out vec4 v_shadow_rgba;
        \\flat out vec4 v_clip_rect;
        \\flat out vec4 v_params;
        \\flat out uint v_kind;
        \\flat out uint v_flags;
        \\void main() {{
        \\    int corner = gl_VertexID % 6;
        \\    vec2 uv = vec2((corner == 1 || corner == 4 || corner == 5) ? 1.0 : 0.0,
        \\                   (corner == 2 || corner == 3 || corner == 5) ? 1.0 : 0.0);
        \\    bool grad = (i_meta.y & {d}u) != 0u;
        \\    bool spec = (i_meta.y & {d}u) != 0u;
        \\    float shadow_ox = grad ? 0.0 : i_params.z;
        \\    float shadow_oy = spec ? 0.0 : i_params.w;
        \\    float pad = (i_meta.x == {d}u) ? (i_params.y * 2.5 + max(abs(shadow_ox), abs(shadow_oy)) + 2.0) : 2.0;
        \\    vec2 box_min = (i_meta.x == {d}u) ? (min(i_rect.xy, i_rect.zw) - vec2(max(0.5, i_params.x * 0.5) + i_params.y + 2.0))
        \\                 : (i_meta.x == {d}u) ? (i_rect.xy - vec2(i_rect.z + max(0.5, i_rect.w * 0.5) + i_radii.z + 2.0))
        \\                 : (i_meta.x == {d}u) ? (min(min(i_rect.xy, i_rect.zw), i_radii.xy) - vec2(max(0.5, i_params.x * 0.5) + 2.0))
        \\                 : (i_rect.xy - vec2(pad));
        \\    vec2 box_max = (i_meta.x == {d}u) ? (max(i_rect.xy, i_rect.zw) + vec2(max(0.5, i_params.x * 0.5) + i_params.y + 2.0))
        \\                 : (i_meta.x == {d}u) ? (i_rect.xy + vec2(i_rect.z + max(0.5, i_rect.w * 0.5) + i_radii.z + 2.0))
        \\                 : (i_meta.x == {d}u) ? (max(max(i_rect.xy, i_rect.zw), i_radii.xy) + vec2(max(0.5, i_params.x * 0.5) + 2.0))
        \\                 : (i_rect.xy + i_rect.zw + vec2(pad));
        \\    if (i_meta.x == {d}u && (i_meta.y & {d}u) != 0u) {{
        \\        if (i_clip_rect.z <= 0.0 || i_clip_rect.w <= 0.0) {{
        \\            box_max = box_min;
        \\        }} else {{
        \\            vec2 c0 = i_clip_rect.xy;
        \\            vec2 c1 = c0 + i_clip_rect.zw;
        \\            box_min = max(box_min, c0);
        \\            box_max = max(box_min, min(box_max, c1));
        \\        }}
        \\    }}
        \\    vec2 p = mix(box_min, box_max, uv);
        \\    vec2 ndc = vec2((p.x / u_viewport.x) * 2.0 - 1.0, 1.0 - (p.y / u_viewport.y) * 2.0);
        \\    gl_Position = vec4(ndc, 0.0, 1.0);
        \\    v_logical_pos = p;
        \\    v_rect = i_rect;
        \\    v_radii = i_radii;
        \\    v_fill_rgba = i_fill_rgba;
        \\    v_border_rgba = i_border_rgba;
        \\    v_shadow_rgba = i_shadow_rgba;
        \\    v_clip_rect = i_clip_rect;
        \\    v_params = i_params;
        \\    v_kind = i_meta.x;
        \\    v_flags = i_meta.y;
        \\}}
        \\
    , .{
        FLAG_GRADIENT,
        FLAG_SPECULAR_RIM,
        KIND_RECT,
        KIND_SEGMENT,
        KIND_ARC,
        KIND_SHARD,
        KIND_SEGMENT,
        KIND_ARC,
        KIND_SHARD,
        KIND_SHARD,
        FLAG_CLIP_ENABLED,
    });
}

/// Emits the WebGL2 GLSL ES 3.00 instanced fragment shader with full Porter-Duff parity.
pub fn emitWebGl2Fragment(writer: anytype) !void {
    try writer.print(
        \\#version 300 es
        \\precision highp float;
        \\in vec2 v_logical_pos;
        \\flat in vec4 v_rect;
        \\flat in vec4 v_radii;
        \\flat in vec4 v_fill_rgba;
        \\flat in vec4 v_border_rgba;
        \\flat in vec4 v_shadow_rgba;
        \\flat in vec4 v_clip_rect;
        \\flat in vec4 v_params;
        \\flat in uint v_kind;
        \\flat in uint v_flags;
        \\uniform sampler2D u_glyph_atlas;
        \\uniform sampler2D u_image_atlas;
        \\uniform vec2 u_glyph_atlas_size;
        \\uniform vec2 u_image_atlas_size;
        \\out vec4 fragColor;
        \\const uint KIND_GLYPH = {d}u;
        \\const uint KIND_BACKDROP = {d}u;
        \\const uint KIND_GLOW = {d}u;
        \\const uint KIND_SEGMENT = {d}u;
        \\const uint KIND_ARC = {d}u;
        \\const uint KIND_IMAGE = {d}u;
        \\const uint KIND_SHARD = {d}u;
        \\const uint FLAG_CLIP_ENABLED = {d}u;
        \\const uint FLAG_GRADIENT = {d}u;
        \\const uint FLAG_SPECULAR_RIM = {d}u;
        \\const uint FLAG_BLEND_MULTIPLY = {d}u;
        \\float sdRoundedBox(vec2 p, vec2 b, float r) {{
        \\    vec2 q = abs(p) - b + r;
        \\    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
        \\}}
        \\float sdRoundedBox4(vec2 p, vec2 b, vec4 radii) {{
        \\    vec2 rx = (p.x > 0.0) ? radii.yz : radii.xw;
        \\    float r = (p.y > 0.0) ? rx.y : rx.x;
        \\    return sdRoundedBox(p, b, r);
        \\}}
        \\float sdTriangle(vec2 p, vec2 p0, vec2 p1, vec2 p2) {{
        \\    vec2 e0 = p1 - p0;
        \\    vec2 e1 = p2 - p1;
        \\    vec2 e2 = p0 - p2;
        \\    vec2 v0 = p - p0;
        \\    vec2 v1 = p - p1;
        \\    vec2 v2 = p - p2;
        \\    vec2 pq0 = v0 - e0 * clamp(dot(v0, e0) / max(dot(e0, e0), 1e-6), 0.0, 1.0);
        \\    vec2 pq1 = v1 - e1 * clamp(dot(v1, e1) / max(dot(e1, e1), 1e-6), 0.0, 1.0);
        \\    vec2 pq2 = v2 - e2 * clamp(dot(v2, e2) / max(dot(e2, e2), 1e-6), 0.0, 1.0);
        \\    float s = ((e0.x * e2.y - e0.y * e2.x) >= 0.0) ? 1.0 : -1.0;
        \\    vec2 d0 = vec2(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x));
        \\    vec2 d1 = vec2(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x));
        \\    vec2 d2 = vec2(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x));
        \\    vec2 d = min(min(d0, d1), d2);
        \\    return -sqrt(d.x) * ((d.y >= 0.0) ? 1.0 : -1.0);
        \\}}
        \\float sdSegment(vec2 p, vec2 a, vec2 b) {{
        \\    vec2 pa = p - a, ba = b - a;
        \\    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
        \\    return length(pa - ba * h);
        \\}}
        \\vec4 porterDuffOver(vec4 dst, vec4 src, float cov) {{
        \\    float sa = clamp(src.a * cov, 0.0, 1.0);
        \\    if (sa <= 0.0001) return dst;
        \\    float inv_sa = 1.0 - sa;
        \\    float out_a = sa + dst.a * inv_sa;
        \\    if (out_a <= 0.0001) return vec4(0.0);
        \\    vec3 out_rgb = (src.rgb * sa + dst.rgb * dst.a * inv_sa) / out_a;
        \\    return vec4(out_rgb, out_a);
        \\}}
        \\void main() {{
        \\    if ((v_flags & FLAG_CLIP_ENABLED) != 0u) {{
        \\        if (v_clip_rect.z <= 0.0 || v_clip_rect.w <= 0.0 ||
        \\            v_logical_pos.x < v_clip_rect.x || v_logical_pos.y < v_clip_rect.y ||
        \\            v_logical_pos.x > v_clip_rect.x + v_clip_rect.z || v_logical_pos.y > v_clip_rect.y + v_clip_rect.w) {{
        \\            discard;
        \\        }}
        \\    }}
        \\    if (v_kind == KIND_GLYPH) {{
        \\        if (v_rect.z <= 0.0 || v_rect.w <= 0.0) discard;
        \\        vec2 t = (v_logical_pos - v_rect.xy) / v_rect.zw;
        \\        if (t.x < 0.0 || t.y < 0.0 || t.x > 1.0 || t.y > 1.0) discard;
        \\        vec2 uv = mix(v_radii.xy, v_radii.zw, t) / max(u_glyph_atlas_size, vec2(1.0));
        \\        float cov = texture(u_glyph_atlas, uv).r;
        \\        fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * cov);
        \\    }} else if (v_kind == KIND_BACKDROP) {{
        \\        if (v_rect.z <= 0.0 || v_rect.w <= 0.0) discard;
        \\        vec2 half_ext = v_rect.zw * 0.5;
        \\        vec2 center = v_rect.xy + half_ext;
        \\        float max_r = min(half_ext.x, half_ext.y);
        \\        vec4 r4 = clamp(v_radii, vec4(0.0), vec4(max_r));
        \\        float sd = sdRoundedBox4(v_logical_pos - center, half_ext, r4);
        \\        float cov = clamp(0.5 - sd, 0.0, 1.0);
        \\        if (cov <= 0.001) discard;
        \\        float ty = clamp((v_logical_pos.y - v_rect.y) / max(v_rect.w, 1.0), 0.0, 1.0);
        \\        vec4 col = mix(v_fill_rgba, vec4(v_fill_rgba.rgb * 0.92 + v_shadow_rgba.rgb * 0.08, v_fill_rgba.a), ty);
        \\        vec4 out_col = vec4(0.0);
        \\        if (col.a > 0.001) out_col = porterDuffOver(out_col, col, cov);
        \\        if (v_params.x > 0.001 && v_border_rgba.a > 0.001) {{
        \\            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
        \\            float ring = max(0.0, cov - inner);
        \\            if (ring > 0.001) out_col = porterDuffOver(out_col, v_border_rgba, ring);
        \\        }}
        \\        if (out_col.a <= 0.001) discard;
        \\        fragColor = out_col;
        \\    }} else if (v_kind == KIND_GLOW) {{
        \\        if (v_rect.z <= 0.0 || v_rect.w <= 0.0) discard;
        \\        vec2 half_ext = v_rect.zw * 0.5;
        \\        vec2 center = v_rect.xy + half_ext;
        \\        float d = length((v_logical_pos - center) / max(half_ext, vec2(1e-4)));
        \\        float t = clamp(1.0 - d, 0.0, 1.0);
        \\        float falloff = t * t * (3.0 - 2.0 * t);
        \\        if (falloff <= 0.001) discard;
        \\        fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * falloff);
        \\    }} else if (v_kind == KIND_SHARD) {{
        \\        vec2 p0 = v_rect.xy;
        \\        vec2 p1 = v_rect.zw;
        \\        vec2 p2 = v_radii.xy;
        \\        vec2 e0 = p1 - p0;
        \\        vec2 e2 = p0 - p2;
        \\        if (abs(e0.x * e2.y - e0.y * e2.x) <= 1e-4) discard;
        \\        float d = sdTriangle(v_logical_pos, p0, p1, p2);
        \\        vec4 out_col = vec4(0.0);
        \\        float cov = clamp(0.5 - d, 0.0, 1.0);
        \\        if (cov > 0.001) out_col = porterDuffOver(out_col, v_fill_rgba, cov);
        \\        if (v_params.x > 0.05 && v_border_rgba.a > 0.001) {{
        \\            float bcov = clamp(0.5 - (abs(d) - v_params.x * 0.5), 0.0, 1.0);
        \\            if (bcov > 0.001) out_col = porterDuffOver(out_col, v_border_rgba, bcov);
        \\        }}
        \\        if (out_col.a <= 0.001) discard;
        \\        fragColor = out_col;
        \\    }} else if (v_kind == KIND_SEGMENT) {{
        \\        float r = max(0.5, v_params.x * 0.5);
        \\        float d = sdSegment(v_logical_pos, v_rect.xy, v_rect.zw);
        \\        vec4 out_col = vec4(0.0);
        \\        if (v_params.y > 0.1 && v_shadow_rgba.a > 0.001 && d < r + v_params.y) {{
        \\            float gt = clamp(1.0 - (d - r) / v_params.y, 0.0, 1.0);
        \\            out_col = porterDuffOver(out_col, v_shadow_rgba, gt * gt);
        \\        }}
        \\        float cov = clamp(0.5 + (r - d), 0.0, 1.0);
        \\        if (cov > 0.001) out_col = porterDuffOver(out_col, v_fill_rgba, cov);
        \\        if (out_col.a <= 0.001) discard;
        \\        fragColor = out_col;
        \\    }} else if (v_kind == KIND_ARC) {{
        \\        float sweep = clamp(v_radii.y, 0.0, 6.2831853);
        \\        if (v_rect.z <= 0.5 || sweep <= 0.001) discard;
        \\        vec2 d = v_logical_pos - v_rect.xy;
        \\        float radius = v_rect.z;
        \\        float half_t = max(0.5, v_rect.w * 0.5);
        \\        float rel = mod(atan(d.y, d.x) - v_radii.x, 6.2831853);
        \\        float arc_d = abs(length(d) - radius);
        \\        if (rel > sweep) {{
        \\            vec2 c0 = vec2(cos(v_radii.x), sin(v_radii.x)) * radius;
        \\            float end_a = v_radii.x + sweep;
        \\            vec2 c1 = vec2(cos(end_a), sin(end_a)) * radius;
        \\            arc_d = min(length(d - c0), length(d - c1));
        \\        }}
        \\        vec4 out_col = vec4(0.0);
        \\        float glow = v_radii.z;
        \\        if (glow > 0.1 && v_shadow_rgba.a > 0.001 && arc_d < half_t + glow) {{
        \\            float gt = clamp(1.0 - (arc_d - half_t) / glow, 0.0, 1.0);
        \\            out_col = porterDuffOver(out_col, v_shadow_rgba, gt * gt);
        \\        }}
        \\        float cov = clamp(0.5 + (half_t - arc_d), 0.0, 1.0);
        \\        if (cov > 0.001) out_col = porterDuffOver(out_col, v_fill_rgba, cov);
        \\        if (out_col.a <= 0.001) discard;
        \\        fragColor = out_col;
        \\    }} else if (v_kind == KIND_IMAGE) {{
        \\        if (v_rect.z <= 0.0 || v_rect.w <= 0.0) discard;
        \\{s}
        \\        vec2 half_ext = v_rect.zw * 0.5;
        \\        vec2 center = v_rect.xy + half_ext;
        \\        float r = clamp(v_params.z, 0.0, min(half_ext.x, half_ext.y));
        \\        float sd = sdRoundedBox(v_logical_pos - center, half_ext, r);
        \\        float cov = clamp(0.5 - sd, 0.0, 1.0);
        \\        if (cov <= 0.001) discard;
        \\        vec2 t = clamp((v_logical_pos - v_rect.xy) / v_rect.zw, 0.0, 1.0);
        \\{s}
        \\        vec2 uv = mix(v_radii.xy, v_radii.zw, tap) / max(u_image_atlas_size, vec2(1.0));
        \\        vec4 tex = texture(u_image_atlas, uv) * v_fill_rgba;
        \\        vec4 out_col = porterDuffOver(vec4(0.0), tex, cov);
        \\        if (v_params.x > 0.001 && v_border_rgba.a > 0.001) {{
        \\            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
        \\            float ring = max(0.0, cov - inner);
        \\            if (ring > 0.001) out_col = porterDuffOver(out_col, v_border_rgba, ring);
        \\        }}
        \\        if (out_col.a <= 0.001) discard;
        \\        if ((v_flags & FLAG_BLEND_MULTIPLY) != 0u) out_col = vec4(out_col.rgb * out_col.a, out_col.a);
        \\        fragColor = out_col;
        \\    }} else {{
        \\        if (v_rect.z <= 0.0 || v_rect.w <= 0.0) discard;
        \\        vec2 half_ext = v_rect.zw * 0.5;
        \\        vec2 center = v_rect.xy + half_ext;
        \\        float max_r = min(half_ext.x, half_ext.y);
        \\        vec4 r4 = clamp(v_radii, vec4(0.0), vec4(max_r));
        \\        bool is_grad = (v_flags & FLAG_GRADIENT) != 0u;
        \\        bool spec = (v_flags & FLAG_SPECULAR_RIM) != 0u;
        \\        float shadow_ox = is_grad ? 0.0 : v_params.z;
        \\        float shadow_oy = spec ? 0.0 : v_params.w;
        \\        vec4 out_col = vec4(0.0);
        \\        if (v_shadow_rgba.a > 0.001 && v_params.y > 0.001) {{
        \\            float sd_shadow = sdRoundedBox4(v_logical_pos - (center + vec2(shadow_ox, shadow_oy)), half_ext, r4);
        \\            float sigma = max(0.5, v_params.y * 0.5);
        \\            float s_cov = 1.0 - smoothstep(-sigma * 0.5, sigma * 2.0, sd_shadow);
        \\            if (s_cov > 0.001) out_col = porterDuffOver(out_col, v_shadow_rgba, s_cov);
        \\        }}
        \\        float sd = sdRoundedBox4(v_logical_pos - center, half_ext, r4);
        \\        float fill_cov = clamp(0.5 - sd, 0.0, 1.0);
        \\        float ny = (v_logical_pos.y - v_rect.y) / max(1.0, v_rect.w);
        \\        if (fill_cov > 0.001) {{
        \\            vec4 col = v_fill_rgba;
        \\            if (is_grad) {{
        \\                float nx = (v_logical_pos.x - v_rect.x) / max(1.0, v_rect.z);
        \\                float ang = v_params.z;
        \\                float gt = clamp((nx - 0.5) * cos(ang) + (ny - 0.5) * sin(ang) + 0.5, 0.0, 1.0);
        \\                col = mix(v_fill_rgba, v_border_rgba, gt);
        \\            }}
        \\            if (col.a > 0.001) out_col = porterDuffOver(out_col, col, fill_cov);
        \\        }}
        \\        if (!is_grad && v_params.x > 0.001 && v_border_rgba.a > 0.001 && fill_cov > 0.001) {{
        \\            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
        \\            float ring = max(0.0, fill_cov - inner);
        \\            if (ring > 0.001) out_col = porterDuffOver(out_col, v_border_rgba, ring);
        \\        }}
        \\        if (spec && fill_cov > 0.001) {{
        \\            float inner = clamp(0.5 - (sd + 1.4), 0.0, 1.0);
        \\            float rim = max(0.0, fill_cov - inner);
        \\            float top_bias = clamp(1.25 - ny * 1.6, 0.15, 1.0);
        \\            if (rim > 0.001) out_col = porterDuffOver(out_col, vec4(1.0, 1.0, 1.0, 0.45 * top_bias), rim);
        \\        }}
        \\        if (out_col.a <= 0.001) discard;
        \\        fragColor = out_col;
        \\    }}
        \\}}
        \\
    , .{
        KIND_GLYPH,
        KIND_BACKDROP,
        KIND_GLOW,
        KIND_SEGMENT,
        KIND_ARC,
        KIND_IMAGE,
        KIND_SHARD,
        FLAG_CLIP_ENABLED,
        FLAG_GRADIENT,
        FLAG_SPECULAR_RIM,
        FLAG_BLEND_MULTIPLY,
        imageUvGuard(.webgl2_fragment),
        imageTapClamp(.webgl2_fragment),
    });
}

/// Emits the browser WebGPU WGSL instanced shader.
pub fn emitWebGpuWgsl(writer: anytype) !void {
    try writer.print(
        \\struct Instance {{
        \\    rect: vec4<f32>,
        \\    radii: vec4<f32>,
        \\    fill_rgba: vec4<f32>,
        \\    border_rgba: vec4<f32>,
        \\    shadow_rgba: vec4<f32>,
        \\    clip_rect: vec4<f32>,
        \\    params: vec4<f32>,
        \\    meta_packed: vec4<u32>,
        \\}};
        \\struct VsOut {{
        \\    @builtin(position) clip_pos: vec4<f32>,
        \\    @location(0) pixel_pos: vec2<f32>,
        \\    @location(1) @interpolate(flat) iid: u32,
        \\}};
        \\@group(0) @binding(0) var<uniform> u_viewport: vec4<f32>;
        \\@group(0) @binding(1) var<storage, read> instances: array<Instance>;
        \\@group(0) @binding(2) var glyph_tex: texture_2d<f32>;
        \\@group(0) @binding(3) var image_tex: texture_2d<f32>;
        \\@group(0) @binding(4) var linear_samp: sampler;
        \\const KIND_GLYPH: u32 = {d}u;
        \\const KIND_BACKDROP: u32 = {d}u;
        \\const KIND_GLOW: u32 = {d}u;
        \\const KIND_SEGMENT: u32 = {d}u;
        \\const KIND_ARC: u32 = {d}u;
        \\const KIND_IMAGE: u32 = {d}u;
        \\const KIND_SHARD: u32 = {d}u;
        \\const FLAG_CLIP_ENABLED: u32 = {d}u;
        \\const FLAG_GRADIENT: u32 = {d}u;
        \\const FLAG_SPECULAR_RIM: u32 = {d}u;
        \\const FLAG_BLEND_MULTIPLY: u32 = {d}u;
        \\fn sd_rounded_box(p: vec2<f32>, b: vec2<f32>, r: f32) -> f32 {{
        \\    let q = abs(p) - b + vec2<f32>(r, r);
        \\    return min(max(q.x, q.y), 0.0) + length(max(q, vec2<f32>(0.0, 0.0))) - r;
        \\}}
        \\fn sd_rounded_box4(p: vec2<f32>, b: vec2<f32>, radii: vec4<f32>) -> f32 {{
        \\    let rx = select(radii.xw, radii.yz, p.x > 0.0);
        \\    let r = select(rx.x, rx.y, p.y > 0.0);
        \\    return sd_rounded_box(p, b, r);
        \\}}
        \\fn sd_triangle(p: vec2<f32>, p0: vec2<f32>, p1: vec2<f32>, p2: vec2<f32>) -> f32 {{
        \\    let e0 = p1 - p0;
        \\    let e1 = p2 - p1;
        \\    let e2 = p0 - p2;
        \\    let v0 = p - p0;
        \\    let v1 = p - p1;
        \\    let v2 = p - p2;
        \\    let pq0 = v0 - e0 * clamp(dot(v0, e0) / max(dot(e0, e0), 1e-6), 0.0, 1.0);
        \\    let pq1 = v1 - e1 * clamp(dot(v1, e1) / max(dot(e1, e1), 1e-6), 0.0, 1.0);
        \\    let pq2 = v2 - e2 * clamp(dot(v2, e2) / max(dot(e2, e2), 1e-6), 0.0, 1.0);
        \\    let s = select(-1.0, 1.0, (e0.x * e2.y - e0.y * e2.x) >= 0.0);
        \\    let d0 = vec2<f32>(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x));
        \\    let d1 = vec2<f32>(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x));
        \\    let d2 = vec2<f32>(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x));
        \\    let d = min(min(d0, d1), d2);
        \\    return -sqrt(d.x) * select(-1.0, 1.0, d.y >= 0.0);
        \\}}
        \\
        \\fn sd_segment(p: vec2<f32>, a: vec2<f32>, b: vec2<f32>) -> f32 {{
        \\    let pa = p - a;
        \\    let ba = b - a;
        \\    let h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
        \\    return length(pa - ba * h);
        \\}}
        \\fn porter_duff_over(dst: vec4<f32>, src: vec4<f32>, cov: f32) -> vec4<f32> {{
        \\    let sa = clamp(src.a * cov, 0.0, 1.0);
        \\    if (sa <= 0.0001) {{ return dst; }}
        \\    let inv_sa = 1.0 - sa;
        \\    let out_a = sa + dst.a * inv_sa;
        \\    if (out_a <= 0.0001) {{ return vec4<f32>(0.0, 0.0, 0.0, 0.0); }}
        \\    let out_rgb = (src.rgb * sa + dst.rgb * dst.a * inv_sa) / out_a;
        \\    return vec4<f32>(out_rgb, out_a);
        \\}}
        \\@vertex
        \\fn vs_main(@builtin(vertex_index) vid: u32, @builtin(instance_index) iid: u32) -> VsOut {{
        \\    let inst = instances[iid];
        \\    let kind = inst.meta_packed.x;
        \\    let flags = inst.meta_packed.y;
        \\    let grad = (flags & FLAG_GRADIENT) != 0u;
        \\    let spec = (flags & FLAG_SPECULAR_RIM) != 0u;
        \\    let shadow_ox = select(inst.params.z, 0.0, grad);
        \\    let shadow_oy = select(inst.params.w, 0.0, spec);
        \\    let pad = inst.params.y * 2.5 + max(abs(shadow_ox), abs(shadow_oy)) + 2.0;
        \\    var min_p = inst.rect.xy - vec2<f32>(pad, pad);
        \\    var max_p = inst.rect.xy + inst.rect.zw + vec2<f32>(pad, pad);
        \\    if (kind == KIND_SEGMENT) {{
        \\        let sp = max(0.5, inst.params.x * 0.5) + inst.params.y + 2.0;
        \\        min_p = min(inst.rect.xy, inst.rect.zw) - vec2<f32>(sp, sp);
        \\        max_p = max(inst.rect.xy, inst.rect.zw) + vec2<f32>(sp, sp);
        \\    }} else if (kind == KIND_ARC) {{
        \\        let ap = inst.rect.z + max(0.5, inst.rect.w * 0.5) + inst.radii.z + 2.0;
        \\        min_p = inst.rect.xy - vec2<f32>(ap, ap);
        \\        max_p = inst.rect.xy + vec2<f32>(ap, ap);
        \\    }} else if (kind == KIND_SHARD) {{
        \\        let shp = max(0.5, inst.params.x * 0.5) + 2.0;
        \\        min_p = min(min(inst.rect.xy, inst.rect.zw), inst.radii.xy) - vec2<f32>(shp, shp);
        \\        max_p = max(max(inst.rect.xy, inst.rect.zw), inst.radii.xy) + vec2<f32>(shp, shp);
        \\        if ((flags & FLAG_CLIP_ENABLED) != 0u) {{
        \\            if (inst.clip_rect.z <= 0.0 || inst.clip_rect.w <= 0.0) {{
        \\                max_p = min_p;
        \\            }} else {{
        \\                let c0 = inst.clip_rect.xy;
        \\                let c1 = c0 + inst.clip_rect.zw;
        \\                min_p = max(min_p, c0);
        \\                max_p = max(min_p, min(max_p, c1));
        \\            }}
        \\        }}
        \\    }}
        \\    let corner = vec2<f32>(f32((vid == 1u) || (vid == 3u)), f32(vid >= 2u));
        \\    let px = mix(min_p, max_p, corner);
        \\    let ndc = vec2<f32>((px.x / u_viewport.x) * 2.0 - 1.0, 1.0 - (px.y / u_viewport.y) * 2.0);
        \\    var out: VsOut;
        \\    out.clip_pos = vec4<f32>(ndc, 0.0, 1.0);
        \\    out.pixel_pos = px;
        \\    out.iid = iid;
        \\    return out;
        \\}}
        \\@fragment
        \\fn fs_main(in: VsOut) -> @location(0) vec4<f32> {{
        \\    let inst = instances[in.iid];
        \\    let kind = inst.meta_packed.x;
        \\    let flags = inst.meta_packed.y;
        \\    if ((flags & FLAG_CLIP_ENABLED) != 0u) {{
        \\        let c0 = inst.clip_rect.xy;
        \\        let c1 = c0 + inst.clip_rect.zw;
        \\        if (inst.clip_rect.z <= 0.0 || inst.clip_rect.w <= 0.0 || in.pixel_pos.x < c0.x || in.pixel_pos.y < c0.y || in.pixel_pos.x > c1.x || in.pixel_pos.y > c1.y) {{
        \\            discard;
        \\        }}
        \\    }}
        \\    if (kind == KIND_GLYPH) {{
        \\        if (inst.rect.z <= 0.0 || inst.rect.w <= 0.0) {{ discard; }}
        \\        let raw_t = (in.pixel_pos - inst.rect.xy) / inst.rect.zw;
        \\        if (raw_t.x < 0.0 || raw_t.y < 0.0 || raw_t.x > 1.0 || raw_t.y > 1.0) {{ discard; }}
        \\        let uv = mix(inst.radii.xy, inst.radii.zw, raw_t) / max(vec2<f32>(textureDimensions(glyph_tex)), vec2<f32>(1.0, 1.0));
        \\        let cov = textureSampleLevel(glyph_tex, linear_samp, uv, 0.0).r;
        \\        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
        \\    }}
        \\    if (kind == KIND_IMAGE) {{
        \\        if (inst.rect.z <= 0.0 || inst.rect.w <= 0.0) {{ discard; }}
        \\{s}
        \\        let half_ext = inst.rect.zw * 0.5;
        \\        let center = inst.rect.xy + half_ext;
        \\        let r = clamp(inst.params.z, 0.0, min(half_ext.x, half_ext.y));
        \\        let sd = sd_rounded_box(in.pixel_pos - center, half_ext, r);
        \\        let cov = clamp(0.5 - sd, 0.0, 1.0);
        \\        if (cov <= 0.001) {{ discard; }}
        \\        let t = clamp((in.pixel_pos - inst.rect.xy) / inst.rect.zw, vec2<f32>(0.0, 0.0), vec2<f32>(1.0, 1.0));
        \\{s}
        \\        let uv = mix(inst.radii.xy, inst.radii.zw, tap) / max(vec2<f32>(textureDimensions(image_tex)), vec2<f32>(1.0, 1.0));
        \\        let col = textureSampleLevel(image_tex, linear_samp, uv, 0.0) * inst.fill_rgba;
        \\        var out_col = porter_duff_over(vec4<f32>(0.0, 0.0, 0.0, 0.0), col, cov);
        \\        if (inst.params.x > 0.001 && inst.border_rgba.a > 0.001) {{
        \\            let inner = clamp(0.5 - (sd + inst.params.x), 0.0, 1.0);
        \\            let ring = max(0.0, cov - inner);
        \\            if (ring > 0.001) {{ out_col = porter_duff_over(out_col, inst.border_rgba, ring); }}
        \\        }}
        \\        if ((flags & FLAG_BLEND_MULTIPLY) != 0u) {{ return vec4<f32>(out_col.rgb * out_col.a, out_col.a); }}
        \\        return out_col;
        \\    }}
        \\    if (kind == KIND_GLOW) {{
        \\        if (inst.rect.z <= 0.0 || inst.rect.w <= 0.0) {{ discard; }}
        \\        let half_ext = inst.rect.zw * 0.5;
        \\        let center = inst.rect.xy + half_ext;
        \\        let d = length((in.pixel_pos - center) / max(half_ext, vec2<f32>(1e-4, 1e-4)));
        \\        let t = clamp(1.0 - d, 0.0, 1.0);
        \\        let falloff = t * t * (3.0 - 2.0 * t);
        \\        if (falloff <= 0.001) {{ discard; }}
        \\        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * falloff);
        \\    }}
        \\    if (kind == KIND_SHARD) {{
        \\        let p0 = inst.rect.xy;
        \\        let p1 = inst.rect.zw;
        \\        let p2 = inst.radii.xy;
        \\        let e0 = p1 - p0;
        \\        let e2 = p0 - p2;
        \\        if (abs(e0.x * e2.y - e0.y * e2.x) <= 1e-4) {{ discard; }}
        \\        let d = sd_triangle(in.pixel_pos, p0, p1, p2);
        \\        var out_col = vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\        let cov = clamp(0.5 - d, 0.0, 1.0);
        \\        if (cov > 0.001) {{ out_col = porter_duff_over(out_col, inst.fill_rgba, cov); }}
        \\        if (inst.params.x > 0.05 && inst.border_rgba.a > 0.001) {{
        \\            let bcov = clamp(0.5 - (abs(d) - inst.params.x * 0.5), 0.0, 1.0);
        \\            if (bcov > 0.001) {{ out_col = porter_duff_over(out_col, inst.border_rgba, bcov); }}
        \\        }}
        \\        if (out_col.a <= 0.001) {{ discard; }}
        \\        return out_col;
        \\    }}
        \\    if (kind == KIND_SEGMENT) {{
        \\        let r = max(0.5, inst.params.x * 0.5);
        \\        let d = sd_segment(in.pixel_pos, inst.rect.xy, inst.rect.zw);
        \\        var out_col = vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\        if (inst.params.y > 0.1 && inst.shadow_rgba.a > 0.001 && d < r + inst.params.y) {{
        \\            let gt = clamp(1.0 - (d - r) / inst.params.y, 0.0, 1.0);
        \\            out_col = porter_duff_over(out_col, inst.shadow_rgba, gt * gt);
        \\        }}
        \\        let cov = clamp(0.5 + (r - d), 0.0, 1.0);
        \\        if (cov > 0.001) {{ out_col = porter_duff_over(out_col, inst.fill_rgba, cov); }}
        \\        if (out_col.a <= 0.001) {{ discard; }}
        \\        return out_col;
        \\    }}
        \\    if (kind == KIND_ARC) {{
        \\        let sweep = clamp(inst.radii.y, 0.0, 6.2831853);
        \\        if (inst.rect.z <= 0.5 || sweep <= 0.001) {{ discard; }}
        \\        let d = in.pixel_pos - inst.rect.xy;
        \\        let radius = inst.rect.z;
        \\        let half_t = max(0.5, inst.rect.w * 0.5);
        \\        let raw_rel = atan2(d.y, d.x) - inst.radii.x;
        \\        let rel = raw_rel - floor(raw_rel / 6.2831853) * 6.2831853;
        \\        var arc_d = abs(length(d) - radius);
        \\        if (rel > sweep) {{
        \\            let c0 = vec2<f32>(cos(inst.radii.x), sin(inst.radii.x)) * radius;
        \\            let end_a = inst.radii.x + sweep;
        \\            let c1 = vec2<f32>(cos(end_a), sin(end_a)) * radius;
        \\            arc_d = min(length(d - c0), length(d - c1));
        \\        }}
        \\        var out_col = vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\        let glow = inst.radii.z;
        \\        if (glow > 0.1 && inst.shadow_rgba.a > 0.001 && arc_d < half_t + glow) {{
        \\            let gt = clamp(1.0 - (arc_d - half_t) / glow, 0.0, 1.0);
        \\            out_col = porter_duff_over(out_col, inst.shadow_rgba, gt * gt);
        \\        }}
        \\        let cov = clamp(0.5 + (half_t - arc_d), 0.0, 1.0);
        \\        if (cov > 0.001) {{ out_col = porter_duff_over(out_col, inst.fill_rgba, cov); }}
        \\        if (out_col.a <= 0.001) {{ discard; }}
        \\        return out_col;
        \\    }}
        \\    if (inst.rect.z <= 0.0 || inst.rect.w <= 0.0) {{ discard; }}
        \\    let half_ext = inst.rect.zw * 0.5;
        \\    let center = inst.rect.xy + half_ext;
        \\    let max_r = min(half_ext.x, half_ext.y);
        \\    let r4 = clamp(inst.radii, vec4<f32>(0.0, 0.0, 0.0, 0.0), vec4<f32>(max_r, max_r, max_r, max_r));
        \\    let is_grad = (flags & FLAG_GRADIENT) != 0u;
        \\    let spec = (flags & FLAG_SPECULAR_RIM) != 0u;
        \\    let shadow_ox = select(inst.params.z, 0.0, is_grad);
        \\    let shadow_oy = select(inst.params.w, 0.0, spec);
        \\    var out_col = vec4<f32>(0.0, 0.0, 0.0, 0.0);
        \\    if (kind != KIND_BACKDROP && inst.shadow_rgba.a > 0.001 && inst.params.y > 0.001) {{
        \\        let sd_shadow = sd_rounded_box4(in.pixel_pos - (center + vec2<f32>(shadow_ox, shadow_oy)), half_ext, r4);
        \\        let sigma = max(0.5, inst.params.y * 0.5);
        \\        let s_cov = 1.0 - smoothstep(-sigma * 0.5, sigma * 2.0, sd_shadow);
        \\        if (s_cov > 0.001) {{ out_col = porter_duff_over(out_col, inst.shadow_rgba, s_cov); }}
        \\    }}
        \\    let sd = sd_rounded_box4(in.pixel_pos - center, half_ext, r4);
        \\    let fill_cov = clamp(0.5 - sd, 0.0, 1.0);
        \\    let ny = (in.pixel_pos.y - inst.rect.y) / max(1.0, inst.rect.w);
        \\    if (fill_cov > 0.001) {{
        \\        var col = inst.fill_rgba;
        \\        if (kind == KIND_BACKDROP) {{
        \\            let ty = clamp(ny, 0.0, 1.0);
        \\            col = mix(inst.fill_rgba, vec4<f32>(inst.fill_rgba.rgb * 0.92 + inst.shadow_rgba.rgb * 0.08, inst.fill_rgba.a), ty);
        \\        }} else if (is_grad) {{
        \\            let nx = (in.pixel_pos.x - inst.rect.x) / max(1.0, inst.rect.z);
        \\            let ang = inst.params.z;
        \\            let gt = clamp((nx - 0.5) * cos(ang) + (ny - 0.5) * sin(ang) + 0.5, 0.0, 1.0);
        \\            col = mix(inst.fill_rgba, inst.border_rgba, gt);
        \\        }}
        \\        if (col.a > 0.001) {{ out_col = porter_duff_over(out_col, col, fill_cov); }}
        \\    }}
        \\    if ((!is_grad || kind == KIND_BACKDROP) && inst.params.x > 0.001 && inst.border_rgba.a > 0.001 && fill_cov > 0.001) {{
        \\        let inner = clamp(0.5 - (sd + inst.params.x), 0.0, 1.0);
        \\        let ring = max(0.0, fill_cov - inner);
        \\        if (ring > 0.001) {{ out_col = porter_duff_over(out_col, inst.border_rgba, ring); }}
        \\    }}
        \\    if (spec && kind != KIND_BACKDROP && fill_cov > 0.001) {{
        \\        let inner = clamp(0.5 - (sd + 1.4), 0.0, 1.0);
        \\        let rim = max(0.0, fill_cov - inner);
        \\        let top_bias = clamp(1.25 - ny * 1.6, 0.15, 1.0);
        \\        if (rim > 0.001) {{ out_col = porter_duff_over(out_col, vec4<f32>(1.0, 1.0, 1.0, 0.45 * top_bias), rim); }}
        \\    }}
        \\    if (out_col.a <= 0.001) {{ discard; }}
        \\    return out_col;
        \\}}
        \\
    , .{
        KIND_GLYPH,
        KIND_BACKDROP,
        KIND_GLOW,
        KIND_SEGMENT,
        KIND_ARC,
        KIND_IMAGE,
        KIND_SHARD,
        FLAG_CLIP_ENABLED,
        FLAG_GRADIENT,
        FLAG_SPECULAR_RIM,
        FLAG_BLEND_MULTIPLY,
        imageUvGuard(.webgpu_wgsl),
        imageTapClamp(.webgpu_wgsl),
    });
}

test "shader_gen emits all 5 shader targets with synchronized ABI constants and parity math" {
    var buf: [24 * 1024]u8 = undefined;

    const wgsl = try emitToBuf(.native_wgsl, &buf);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "const FLAG_SPECULAR_RIM: u32 = 4u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "const FLAG_BLEND_MULTIPLY: u32 = 32u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "return vec4<f32>(out_col.rgb * out_col.a, out_col.a);") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "fn porter_duff_over(") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "1.0 - smoothstep(-sigma * 0.5, sigma * 2.0, sd_shadow)") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgsl, "KIND_BEZIER_GLYPH") != null);

    const metal = try emitToBuf(.native_metal, &buf);
    try std.testing.expect(std.mem.indexOf(u8, metal, "constant uint FLAG_SPECULAR_RIM = 4u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "constant uint FLAG_BLEND_MULTIPLY = 32u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "return float4(out_col.rgb * out_col.a, out_col.a);") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "porter_duff_over(") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "KIND_BEZIER_GLYPH") != null);
    try std.testing.expect(std.mem.indexOf(u8, metal, "eval_bezier_coverage(") != null);

    const gl_vs = try emitToBuf(.webgl2_vertex, &buf);
    try std.testing.expect(std.mem.indexOf(u8, gl_vs, "#version 300 es") != null);

    const gl_fs = try emitToBuf(.webgl2_fragment, &buf);
    try std.testing.expect(std.mem.indexOf(u8, gl_fs, "const uint FLAG_BLEND_MULTIPLY = 32u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, gl_fs, "if ((v_flags & FLAG_BLEND_MULTIPLY) != 0u) out_col = vec4(out_col.rgb * out_col.a, out_col.a);") != null);
    try std.testing.expect(std.mem.indexOf(u8, gl_fs, "vec4 porterDuffOver(") != null);

    const wgpu = try emitToBuf(.webgpu_wgsl, &buf);
    try std.testing.expect(std.mem.indexOf(u8, wgpu, "const FLAG_BLEND_MULTIPLY: u32 = 32u;") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgpu, "if ((flags & FLAG_BLEND_MULTIPLY) != 0u) { return vec4<f32>(out_col.rgb * out_col.a, out_col.a); }") != null);
    try std.testing.expect(std.mem.indexOf(u8, wgpu, "fn porter_duff_over(") != null);
}

test "webgl2 GLSL avoids constructs the Android emulator's SwiftShader GLES miscompiles" {
    var buf: [24 * 1024]u8 = undefined;
    inline for (.{ Target.webgl2_vertex, Target.webgl2_fragment }) |target| {
        const src = try emitToBuf(target, &buf);
        // Array constructors are the only way to build a local array to index dynamically.
        try std.testing.expect(std.mem.indexOf(u8, src, "[6](") == null);
        try std.testing.expect(std.mem.indexOf(u8, src, "gl_VertexID % 6]") == null);
        // No float literal carries an f suffix.
        for (src, 0..) |c, i| {
            if (c != 'f' or i == 0 or !std.ascii.isDigit(src[i - 1])) continue;
            var start = i - 1;
            while (start > 0 and (std.ascii.isAlphanumeric(src[start - 1]) or src[start - 1] == '_' or
                src[start - 1] == '.')) start -= 1;
            try std.testing.expect(!std.ascii.isDigit(src[start]) and src[start] != '.');
        }
    }
}

test "each image fragment path rejects invalid UVs before sampling" {
    var buf: [24 * 1024]u8 = undefined;
    inline for (.{ Target.native_wgsl, Target.webgpu_wgsl, Target.native_metal, Target.webgl2_fragment }) |target| {
        const src = try emitToBuf(target, &buf);
        const image = std.mem.indexOf(u8, src, "== KIND_IMAGE)") orelse return error.TestUnexpectedResult;
        const sample = switch (target) {
            .native_wgsl, .webgpu_wgsl => "textureSampleLevel(",
            .native_metal => "image_atlas.sample(",
            .webgl2_fragment => "texture(u_image_atlas",
            .webgl2_vertex => unreachable,
        };
        const end = std.mem.indexOfPos(u8, src, image, sample) orelse return error.TestUnexpectedResult;
        try std.testing.expect(std.mem.indexOf(u8, src[image..end], imageUvGuard(target)) != null);
    }
}

test "each image fragment path keeps sprite taps on texel centers like cpu_raster" {
    var buf: [24 * 1024]u8 = undefined;
    inline for (.{ Target.native_wgsl, Target.webgpu_wgsl, Target.native_metal, Target.webgl2_fragment }) |target| {
        const src = try emitToBuf(target, &buf);
        const image = std.mem.indexOf(u8, src, "== KIND_IMAGE)") orelse return error.TestUnexpectedResult;
        const sample = switch (target) {
            .native_wgsl, .webgpu_wgsl => "textureSampleLevel(",
            .native_metal => "image_atlas.sample(",
            .webgl2_fragment => "texture(u_image_atlas",
            .webgl2_vertex => unreachable,
        };
        const end = std.mem.indexOfPos(u8, src, image, sample) orelse return error.TestUnexpectedResult;
        const body = src[image..end];
        // The clamp lands after the full-coverage t and before the UV interpolation that samples.
        const clamp_at = std.mem.indexOf(u8, body, imageTapClamp(target)) orelse return error.TestUnexpectedResult;
        // Raw image callers may fill shadow_rgba, so the span only applies under FLAG_IMAGE_TAPS.
        const gate = std.fmt.comptimePrint(" & {d}u) != 0u", .{instance.Instance.FLAG_IMAGE_TAPS});
        try std.testing.expect(std.mem.indexOf(u8, imageTapClamp(target), gate) != null);
        const mix_at = std.mem.indexOf(u8, body, "zw, tap)") orelse return error.TestUnexpectedResult;
        try std.testing.expect(clamp_at < mix_at);
        try std.testing.expect(std.mem.indexOf(u8, body, "zw, t)") == null);
    }
}
