#include <metal_stdlib>
using namespace metal;

// Burin native Apple Metal instanced uber-quad shader.
// Consumes the exact 128-byte `Instance` record defined in `src/instance.zig`.

struct ViewportUniform {
    float2 size;
    float2 atlas_size;
};

struct Instance {
    float4 rect;
    float4 radii;
    float4 fill_rgba;
    float4 border_rgba;
    float4 shadow_rgba;
    float4 clip_rect;
    float border_width;
    float shadow_blur;
    float shadow_offset_x;
    float shadow_offset_y;
    uint kind;
    uint flags;
    uint node_id;
    uint z_order;
};

constant uint KIND_GLYPH    = 1u;
constant uint KIND_GLOW     = 3u;
constant uint KIND_SEGMENT  = 4u;
constant uint KIND_ARC      = 5u;
constant uint KIND_IMAGE    = 6u;

constant uint FLAG_CLIP_ENABLED = 1u;
constant uint FLAG_GRADIENT     = 2u;

struct VsOut {
    float4 clip_pos [[position]];
    float2 pixel_pos;
    uint inst_idx [[flat]];
};

vertex VsOut vs_main(
    uint vid [[vertex_id]],
    uint iid [[instance_id]],
    constant ViewportUniform& viewport [[buffer(0)]],
    device const Instance* instances [[buffer(1)]]
) {
    Instance inst = instances[iid];
    float pad = inst.shadow_blur * 2.5 + max(abs(inst.shadow_offset_x), abs(inst.shadow_offset_y)) + 2.0;

    float2 min_p = inst.rect.xy - float2(pad, pad);
    float2 max_p = inst.rect.xy + inst.rect.zw + float2(pad, pad);

    if (inst.kind == KIND_SEGMENT) {
        float sp = inst.border_width * 0.5 + inst.shadow_blur + 2.0;
        min_p = min(inst.rect.xy, inst.rect.zw) - float2(sp, sp);
        max_p = max(inst.rect.xy, inst.rect.zw) + float2(sp, sp);
    } else if (inst.kind == KIND_ARC) {
        float ap = inst.rect.z + max(0.5, inst.rect.w * 0.5) + inst.radii.z + 2.0;
        min_p = inst.rect.xy - float2(ap, ap);
        max_p = inst.rect.xy + float2(ap, ap);
    }

    float2 corner = float2(float((vid == 1u) || (vid == 3u)), float(vid >= 2u));
    float2 px = mix(min_p, max_p, corner);
    float2 ndc = float2((px.x / viewport.size.x) * 2.0 - 1.0, 1.0 - (px.y / viewport.size.y) * 2.0);

    VsOut out;
    out.clip_pos = float4(ndc, 0.0, 1.0);
    out.pixel_pos = px;
    out.inst_idx = iid;
    return out;
}

static inline float sd_rounded_box(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + float2(r, r);
    return length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - r;
}

static inline float sd_segment(float2 p, float2 a, float2 b) {
    float2 pa = p - a;
    float2 ba = b - a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    return length(pa - ba * h);
}

fragment float4 fs_main(
    VsOut in [[stage_in]],
    constant ViewportUniform& viewport [[buffer(0)]],
    device const Instance* instances [[buffer(1)]],
    texture2d<float> glyph_atlas [[texture(0)]],
    texture2d<float> image_atlas [[texture(1)]],
    sampler glyph_sampler [[sampler(0)]]
) {
    Instance inst = instances[in.inst_idx];

    if ((inst.flags & FLAG_CLIP_ENABLED) != 0u) {
        float2 c0 = inst.clip_rect.xy;
        float2 c1 = c0 + inst.clip_rect.zw;
        if (in.pixel_pos.x < c0.x || in.pixel_pos.y < c0.y || in.pixel_pos.x > c1.x || in.pixel_pos.y > c1.y) {
            discard_fragment();
        }
    }

    if (inst.kind == KIND_GLYPH) {
        float2 raw_t = (in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, float2(1e-4));
        if (raw_t.x < 0.0 || raw_t.y < 0.0 || raw_t.x > 1.0 || raw_t.y > 1.0) { discard_fragment(); }
        float2 uv = mix(inst.radii.xy, inst.radii.zw, raw_t) / viewport.atlas_size;
        float cov = glyph_atlas.sample(glyph_sampler, uv).r;
        return float4(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
    }

    if (inst.kind == KIND_IMAGE) {
        float2 half_ext = inst.rect.zw * 0.5;
        float2 center = inst.rect.xy + half_ext;
        float r = clamp(inst.shadow_offset_x, 0.0, min(half_ext.x, half_ext.y));
        float sd = sd_rounded_box(in.pixel_pos - center, half_ext, r);
        float cov = clamp(0.5 - sd, 0.0, 1.0);
        if (cov <= 0.001) { discard_fragment(); }
        float2 t = clamp((in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, float2(1.0)), float2(0.0), float2(1.0));
        float2 tex_dims = float2(image_atlas.get_width(), image_atlas.get_height());
        float2 uv = mix(inst.radii.xy, inst.radii.zw, t) / max(tex_dims, float2(1.0));
        float4 col = image_atlas.sample(glyph_sampler, uv) * inst.fill_rgba;
        if (inst.border_width > 0.01 && inst.border_rgba.a > 0.01) {
            float inner = clamp(0.5 - (sd + inst.border_width), 0.0, 1.0);
            float ring = max(0.0, cov - inner) / max(cov, 1e-4);
            float ba = clamp(inst.border_rgba.a * ring, 0.0, 1.0);
            float out_a = ba + col.a * (1.0 - ba);
            float3 out_rgb = (inst.border_rgba.rgb * ba + col.rgb * col.a * (1.0 - ba)) / max(out_a, 1e-4);
            col = float4(out_rgb, out_a);
        }
        return float4(col.rgb, col.a * cov);
    }

    if (inst.kind == KIND_GLOW) {
        float2 half_ext = inst.rect.zw * 0.5;
        float2 center = inst.rect.xy + half_ext;
        float d = length((in.pixel_pos - center) / max(half_ext, float2(1.0)));
        float t = clamp(1.0 - d, 0.0, 1.0);
        float falloff = t * t * (3.0 - 2.0 * t);
        return float4(inst.fill_rgba.rgb, inst.fill_rgba.a * falloff);
    }

    if (inst.kind == KIND_SEGMENT) {
        float r = max(0.5, inst.border_width * 0.5);
        float d = sd_segment(in.pixel_pos, inst.rect.xy, inst.rect.zw);
        float cov = clamp(0.5 + (r - d), 0.0, 1.0);
        return float4(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
    }

    if (inst.kind == KIND_ARC) {
        float radius = inst.rect.z;
        float sweep = clamp(inst.radii.y, 0.0, 6.2831853);
        if (radius <= 0.5 || sweep <= 0.001) { discard_fragment(); }
        float2 d = in.pixel_pos - inst.rect.xy;
        float half_t = max(0.5, inst.rect.w * 0.5);
        float raw_rel = atan2(d.y, d.x) - inst.radii.x;
        float rel = raw_rel - floor(raw_rel / 6.2831853) * 6.2831853;
        float arc_d = abs(length(d) - radius);
        if (rel > sweep) {
            float2 c0 = float2(cos(inst.radii.x), sin(inst.radii.x)) * radius;
            float end_a = inst.radii.x + sweep;
            float2 c1 = float2(cos(end_a), sin(end_a)) * radius;
            arc_d = min(length(d - c0), length(d - c1));
        }
        float cov = clamp(0.5 - (arc_d - half_t), 0.0, 1.0);
        float glow = inst.radii.z;
        float glow_a = 0.0;
        if (glow > 0.1 && inst.shadow_rgba.a > 0.001 && arc_d < half_t + glow) {
            float gt = clamp(1.0 - (arc_d - half_t) / glow, 0.0, 1.0);
            glow_a = inst.shadow_rgba.a * gt * gt;
        }
        float stroke_a = inst.fill_rgba.a * cov;
        float out_a = clamp(stroke_a + glow_a * (1.0 - stroke_a), 0.0, 1.0);
        if (out_a <= 0.001) { discard_fragment(); }
        float3 out_rgb = (inst.fill_rgba.rgb * stroke_a + inst.shadow_rgba.rgb * glow_a * (1.0 - stroke_a)) / max(out_a, 1e-4f);
        return float4(out_rgb, out_a);
    }

    float2 half_ext = inst.rect.zw * 0.5;
    float2 center = inst.rect.xy + half_ext;
    float radius = min(inst.radii.x, min(half_ext.x, half_ext.y));
    float sd = sd_rounded_box(in.pixel_pos - center, half_ext, radius);
    float fill_cov = clamp(0.5 - sd, 0.0, 1.0);

    float4 col = inst.fill_rgba;
    if ((inst.flags & FLAG_GRADIENT) != 0u) {
        float2 uv = (in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, float2(1.0));
        float ang = inst.shadow_offset_x;
        float t = clamp((uv.x - 0.5) * cos(ang) + (uv.y - 0.5) * sin(ang) + 0.5, 0.0, 1.0);
        col = mix(inst.fill_rgba, inst.border_rgba, t);
    }

    float4 out_col = float4(col.rgb, col.a * fill_cov);
    if ((inst.flags & FLAG_GRADIENT) == 0u && inst.border_width > 0.001) {
        float inner_cov = clamp(0.5 - (sd + inst.border_width), 0.0, 1.0);
        float ring = max(0.0, fill_cov - inner_cov);
        out_col = mix(out_col, inst.border_rgba, ring * inst.border_rgba.a);
    }
    return out_col;
}
