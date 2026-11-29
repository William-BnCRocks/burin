// Burin instanced uber-quad WGSL shader.
// Consumes the exact 128-byte `Instance` record defined in `src/instance.zig`.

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

@group(0) @binding(0) var<uniform> viewport: ViewportUniform;
@group(0) @binding(1) var<storage, read> instances: array<Instance>;
@group(0) @binding(2) var glyph_atlas: texture_2d<f32>;
@group(0) @binding(3) var glyph_sampler: sampler;

const KIND_RECT: u32 = 0u;
const KIND_GLYPH: u32 = 1u;
const KIND_BACKDROP: u32 = 2u;
const KIND_GLOW: u32 = 3u;
const KIND_SEGMENT: u32 = 4u;
const KIND_ARC: u32 = 5u;

const FLAG_CLIP_ENABLED: u32 = 1u;
const FLAG_GRADIENT: u32 = 2u;
const FLAG_SPECULAR_RIM: u32 = 4u;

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
        let ap = inst.rect.z + inst.rect.w * 0.5 + inst.radii.z + 2.0;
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
        let t = clamp((in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, vec2<f32>(1.0)), vec2<f32>(0.0), vec2<f32>(1.0));
        let uv = mix(inst.radii.xy, inst.radii.zw, t) / viewport.atlas_size;
        let cov = textureSample(glyph_atlas, glyph_sampler, uv).r;
        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
    }

    if (inst.kind == KIND_GLOW) {
        let half = inst.rect.zw * 0.5;
        let center = inst.rect.xy + half;
        let d = length((in.pixel_pos - center) / max(half, vec2<f32>(1.0)));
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

    let half = inst.rect.zw * 0.5;
    let center = inst.rect.xy + half;
    let radius = min(inst.radii.x, min(half.x, half.y));
    let sd = sd_rounded_box(in.pixel_pos - center, half, radius);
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
