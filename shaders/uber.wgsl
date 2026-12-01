// Burin instanced uber-quad WGSL shader.
// Consumes the exact 128-byte `Instance` record defined in `src/instance.zig`,
// plus band-indexed quadratic Bezier curve buffers defined in `src/ttf.zig`.

struct ViewportUniform {
    size: vec2<f32>,
    atlas_size: vec2<f32>,
};

struct Instance {
    rect: vec4<f32>,
    radii: vec4<f32>,
    fill_rgba: vec4<f32>,
    border_rgba: vec4<f32>,
    shadow_rgba: vec4<f32>,
    clip_rect: vec4<f32>,
    border_width: f32,
    shadow_blur: f32,
    shadow_offset_x: f32,
    shadow_offset_y: f32,
    kind: u32,
    flags: u32,
    node_id: u32,
    z_order: u32,
};

struct GpuCurve {
    p0: vec2<f32>,
    p1: vec2<f32>,
    p2: vec2<f32>,
    _pad: vec2<f32>,
};

struct GpuBandHeader {
    curve_offset: u32,
    curve_count: u32,
    min_bound: f32,
    max_bound: f32,
};

@group(0) @binding(0) var<uniform> viewport: ViewportUniform;
@group(0) @binding(1) var<storage, read> instances: array<Instance>;
@group(0) @binding(2) var glyph_atlas: texture_2d<f32>;
@group(0) @binding(3) var glyph_sampler: sampler;
@group(0) @binding(4) var<storage, read> bezier_curves: array<GpuCurve>;
@group(0) @binding(5) var<storage, read> bezier_bands: array<GpuBandHeader>;
@group(0) @binding(6) var image_atlas: texture_2d<f32>;

const KIND_GLYPH: u32 = 1u;
const KIND_GLOW: u32 = 3u;
const KIND_SEGMENT: u32 = 4u;
const KIND_ARC: u32 = 5u;
const KIND_IMAGE: u32 = 6u;
const KIND_BEZIER_GLYPH: u32 = 7u;

const FLAG_CLIP_ENABLED: u32 = 1u;
const FLAG_GRADIENT: u32 = 2u;
const NUM_BANDS: u32 = 8u;

struct VsOut {
    @builtin(position) clip_pos: vec4<f32>,
    @location(0) pixel_pos: vec2<f32>,
    @location(1) @interpolate(flat) inst_idx: u32,
};

@vertex
fn vs_main(@builtin(vertex_index) vid: u32, @builtin(instance_index) iid: u32) -> VsOut {
    let inst = instances[iid];
    let pad = inst.shadow_blur * 2.5 + max(abs(inst.shadow_offset_x), abs(inst.shadow_offset_y)) + 2.0;

    var min_p = inst.rect.xy - vec2<f32>(pad, pad);
    var max_p = inst.rect.xy + inst.rect.zw + vec2<f32>(pad, pad);
    if (inst.kind == KIND_SEGMENT) {
        let sp = inst.border_width * 0.5 + inst.shadow_blur + 2.0;
        min_p = min(inst.rect.xy, inst.rect.zw) - vec2<f32>(sp, sp);
        max_p = max(inst.rect.xy, inst.rect.zw) + vec2<f32>(sp, sp);
    } else if (inst.kind == KIND_ARC) {
        let ap = inst.rect.z + max(0.5, inst.rect.w * 0.5) + inst.radii.z + 2.0;
        min_p = inst.rect.xy - vec2<f32>(ap, ap);
        max_p = inst.rect.xy + vec2<f32>(ap, ap);
    }

    let corner = vec2<f32>(f32((vid == 1u) || (vid == 3u)), f32(vid >= 2u));
    let px = mix(min_p, max_p, corner);
    let ndc = vec2<f32>((px.x / viewport.size.x) * 2.0 - 1.0, 1.0 - (px.y / viewport.size.y) * 2.0);

    var out: VsOut;
    out.clip_pos = vec4<f32>(ndc, 0.0, 1.0);
    out.pixel_pos = px;
    out.inst_idx = iid;
    return out;
}

fn sd_rounded_box(p: vec2<f32>, b: vec2<f32>, r: f32) -> f32 {
    let q = abs(p) - b + vec2<f32>(r, r);
    return length(max(q, vec2<f32>(0.0))) + min(max(q.x, q.y), 0.0) - r;
}

fn sd_segment(p: vec2<f32>, a: vec2<f32>, b: vec2<f32>) -> f32 {
    let pa = p - a;
    let ba = b - a;
    let h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    return length(pa - ba * h);
}

fn calc_root_code(y0: f32, y1: f32, y2: f32) -> u32 {
    let shift = (select(0u, 4u, y2 > 0.0)) | (select(0u, 2u, y1 > 0.0)) | (select(0u, 1u, y0 > 0.0));
    return (0x2E74u >> (shift * 2u)) & 3u;
}

fn solve_quad_roots(y0: f32, y1: f32, y2: f32) -> vec2<f32> {
    let a = y0 - 2.0 * y1 + y2;
    let b = y0 - y1;
    let c = y0;
    if (abs(a) < 1e-5) {
        let t = select(0.0, c / (2.0 * b), abs(b) > 1e-6);
        return vec2<f32>(t, t);
    }
    let s = sqrt(max(0.0, b * b - a * c));
    let inv_a = 1.0 / a;
    return vec2<f32>((b - s) * inv_a, (b + s) * inv_a);
}

fn eval_bezier_coverage(em_pos: vec2<f32>, em_bounds: vec4<f32>, band_base: u32, inv_em_px: f32) -> f32 {
    let span = max(vec2<f32>(1.0), em_bounds.zw - em_bounds.xy);
    let bi_y = min(NUM_BANDS - 1u, u32(max(0.0, floor(((em_pos.y - em_bounds.y) / span.y) * f32(NUM_BANDS)))));
    let h_hdr = bezier_bands[band_base + bi_y];

    var xcov: f32 = 0.0;
    for (var i: u32 = 0u; i < h_hdr.curve_count; i = i + 1u) {
        let c = bezier_curves[h_hdr.curve_offset + i];
        let p0 = c.p0 - em_pos;
        let p1 = c.p1 - em_pos;
        let p2 = c.p2 - em_pos;
        if (max(p0.x, max(p1.x, p2.x)) * inv_em_px < -0.5) { break; }
        let code = calc_root_code(p0.y, p1.y, p2.y);
        if (code == 0u) { continue; }
        let roots = solve_quad_roots(p0.y, p1.y, p2.y);
        if ((code & 1u) != 0u) {
            let t = roots.x;
            let ax = (1.0 - t) * (1.0 - t) * p0.x + 2.0 * (1.0 - t) * t * p1.x + t * t * p2.x;
            xcov += clamp(ax * inv_em_px + 0.5, 0.0, 1.0);
        }
        if ((code & 2u) != 0u) {
            let t = roots.y;
            let ax = (1.0 - t) * (1.0 - t) * p0.x + 2.0 * (1.0 - t) * t * p1.x + t * t * p2.x;
            xcov -= clamp(ax * inv_em_px + 0.5, 0.0, 1.0);
        }
    }

    let bi_x = min(NUM_BANDS - 1u, u32(max(0.0, floor(((em_pos.x - em_bounds.x) / span.x) * f32(NUM_BANDS)))));
    let v_hdr = bezier_bands[band_base + NUM_BANDS + bi_x];

    var ycov: f32 = 0.0;
    for (var j: u32 = 0u; j < v_hdr.curve_count; j = j + 1u) {
        let c = bezier_curves[v_hdr.curve_offset + j];
        let p0 = c.p0 - em_pos;
        let p1 = c.p1 - em_pos;
        let p2 = c.p2 - em_pos;
        if (max(p0.y, max(p1.y, p2.y)) * inv_em_px < -0.5) { break; }
        let code = calc_root_code(p0.x, p1.x, p2.x);
        if (code == 0u) { continue; }
        let roots = solve_quad_roots(p0.x, p1.x, p2.x);
        if ((code & 1u) != 0u) {
            let t = roots.x;
            let ay = (1.0 - t) * (1.0 - t) * p0.y + 2.0 * (1.0 - t) * t * p1.y + t * t * p2.y;
            ycov -= clamp(ay * inv_em_px + 0.5, 0.0, 1.0);
        }
        if ((code & 2u) != 0u) {
            let t = roots.y;
            let ay = (1.0 - t) * (1.0 - t) * p0.y + 2.0 * (1.0 - t) * t * p1.y + t * t * p2.y;
            ycov += clamp(ay * inv_em_px + 0.5, 0.0, 1.0);
        }
    }

    return clamp((clamp(abs(xcov), 0.0, 1.0) + clamp(abs(ycov), 0.0, 1.0)) * 0.5, 0.0, 1.0);
}

@fragment
fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
    let inst = instances[in.inst_idx];

    if ((inst.flags & FLAG_CLIP_ENABLED) != 0u) {
        let c0 = inst.clip_rect.xy;
        let c1 = c0 + inst.clip_rect.zw;
        if (in.pixel_pos.x < c0.x || in.pixel_pos.y < c0.y || in.pixel_pos.x > c1.x || in.pixel_pos.y > c1.y) {
            discard;
        }
    }

    if (inst.kind == KIND_GLYPH) {
        let raw_t = (in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, vec2<f32>(1e-4));
        if (raw_t.x < 0.0 || raw_t.y < 0.0 || raw_t.x > 1.0 || raw_t.y > 1.0) { discard; }
        let uv = mix(inst.radii.xy, inst.radii.zw, raw_t) / viewport.atlas_size;
        let cov = textureSampleLevel(glyph_atlas, glyph_sampler, uv, 0.0).r;
        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
    }

    if (inst.kind == KIND_IMAGE) {
        let half_ext = inst.rect.zw * 0.5;
        let center = inst.rect.xy + half_ext;
        let r = clamp(inst.shadow_offset_x, 0.0, min(half_ext.x, half_ext.y));
        let sd = sd_rounded_box(in.pixel_pos - center, half_ext, r);
        let cov = clamp(0.5 - sd, 0.0, 1.0);
        if (cov <= 0.001) { discard; }
        let t = clamp((in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, vec2<f32>(1.0)), vec2<f32>(0.0), vec2<f32>(1.0));
        let tex_dims = vec2<f32>(textureDimensions(image_atlas));
        let uv = mix(inst.radii.xy, inst.radii.zw, t) / max(tex_dims, vec2<f32>(1.0));
        var col = textureSampleLevel(image_atlas, glyph_sampler, uv, 0.0) * inst.fill_rgba;
        if (inst.border_width > 0.01 && inst.border_rgba.a > 0.01) {
            let inner = clamp(0.5 - (sd + inst.border_width), 0.0, 1.0);
            let ring = max(0.0, cov - inner) / max(cov, 1e-4);
            let ba = clamp(inst.border_rgba.a * ring, 0.0, 1.0);
            let out_a = ba + col.a * (1.0 - ba);
            let out_rgb = (inst.border_rgba.rgb * ba + col.rgb * col.a * (1.0 - ba)) / max(out_a, 1e-4);
            col = vec4<f32>(out_rgb, out_a);
        }
        return vec4<f32>(col.rgb, col.a * cov);
    }

    if (inst.kind == KIND_BEZIER_GLYPH) {
        let t = clamp((in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, vec2<f32>(1.0)), vec2<f32>(0.0), vec2<f32>(1.0));
        let em_bounds = inst.radii;
        let em_pos = vec2<f32>(mix(em_bounds.x, em_bounds.z, t.x), mix(em_bounds.w, em_bounds.y, t.y));
        let inv_em_px = inst.rect.w / max(1.0, em_bounds.w - em_bounds.y);
        let cov = eval_bezier_coverage(em_pos, em_bounds, inst.node_id, inv_em_px);
        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
    }

    if (inst.kind == KIND_GLOW) {
        let half_ext = inst.rect.zw * 0.5;
        let center = inst.rect.xy + half_ext;
        let d = length((in.pixel_pos - center) / max(half_ext, vec2<f32>(1.0)));
        let t = clamp(1.0 - d, 0.0, 1.0);
        let falloff = t * t * (3.0 - 2.0 * t);
        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * falloff);
    }

    if (inst.kind == KIND_SEGMENT) {
        let r = max(0.5, inst.border_width * 0.5);
        let d = sd_segment(in.pixel_pos, inst.rect.xy, inst.rect.zw);
        let cov = clamp(0.5 + (r - d), 0.0, 1.0);
        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
    }

    if (inst.kind == KIND_ARC) {
        let radius = inst.rect.z;
        let sweep = clamp(inst.radii.y, 0.0, 6.2831853);
        if (radius <= 0.5 || sweep <= 0.001) { discard; }
        let d = in.pixel_pos - inst.rect.xy;
        let half_t = max(0.5, inst.rect.w * 0.5);
        let raw_rel = atan2(d.y, d.x) - inst.radii.x;
        let rel = raw_rel - floor(raw_rel / 6.2831853) * 6.2831853;
        var arc_d = abs(length(d) - radius);
        if (rel > sweep) {
            let c0 = vec2<f32>(cos(inst.radii.x), sin(inst.radii.x)) * radius;
            let end_a = inst.radii.x + sweep;
            let c1 = vec2<f32>(cos(end_a), sin(end_a)) * radius;
            arc_d = min(length(d - c0), length(d - c1));
        }
        let cov = clamp(0.5 - (arc_d - half_t), 0.0, 1.0);
        let glow = inst.radii.z;
        var glow_a: f32 = 0.0;
        if (glow > 0.1 && inst.shadow_rgba.a > 0.001 && arc_d < half_t + glow) {
            let gt = clamp(1.0 - (arc_d - half_t) / glow, 0.0, 1.0);
            glow_a = inst.shadow_rgba.a * gt * gt;
        }
        let stroke_a = inst.fill_rgba.a * cov;
        let out_a = clamp(stroke_a + glow_a * (1.0 - stroke_a), 0.0, 1.0);
        if (out_a <= 0.001) { discard; }
        let out_rgb = (inst.fill_rgba.rgb * stroke_a + inst.shadow_rgba.rgb * glow_a * (1.0 - stroke_a)) / max(out_a, 1e-4);
        return vec4<f32>(out_rgb, out_a);
    }

    let half_ext = inst.rect.zw * 0.5;
    let center = inst.rect.xy + half_ext;
    let radius = min(inst.radii.x, min(half_ext.x, half_ext.y));
    let sd = sd_rounded_box(in.pixel_pos - center, half_ext, radius);
    let fill_cov = clamp(0.5 - sd, 0.0, 1.0);

    var col = inst.fill_rgba;
    if ((inst.flags & FLAG_GRADIENT) != 0u) {
        let uv = (in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, vec2<f32>(1.0));
        let ang = inst.shadow_offset_x;
        let t = clamp((uv.x - 0.5) * cos(ang) + (uv.y - 0.5) * sin(ang) + 0.5, 0.0, 1.0);
        col = mix(inst.fill_rgba, inst.border_rgba, t);
    }

    var out_col = vec4<f32>(col.rgb, col.a * fill_cov);
    if ((inst.flags & FLAG_GRADIENT) == 0u && inst.border_width > 0.001) {
        let inner_cov = clamp(0.5 - (sd + inst.border_width), 0.0, 1.0);
        let ring = max(0.0, fill_cov - inner_cov);
        out_col = mix(out_col, inst.border_rgba, ring * inst.border_rgba.a);
    }
    return out_col;
}
