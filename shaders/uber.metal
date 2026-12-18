#include <metal_stdlib>
using namespace metal;

// Burin native Apple Metal instanced uber-quad shader. Edit src/shader_gen.zig to regenerate.
// Consumes the exact 128-byte `Instance` record defined in `src/instance.zig`,
// plus band-indexed quadratic Bezier curve buffers defined in `src/ttf.zig`.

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

struct GpuCurve {
    float2 p0;
    float2 p1;
    float2 p2;
    float2 _pad;
};

struct GpuBandHeader {
    uint curve_offset;
    uint curve_count;
    float min_bound;
    float max_bound;
};

constant uint KIND_GLYPH        = 1u;
constant uint KIND_GLOW         = 3u;
constant uint KIND_SEGMENT      = 4u;
constant uint KIND_ARC          = 5u;
constant uint KIND_IMAGE        = 6u;
constant uint KIND_BEZIER_GLYPH = 7u;
constant uint KIND_SHARD        = 8u;

constant uint FLAG_CLIP_ENABLED = 1u;
constant uint FLAG_GRADIENT     = 2u;
constant uint FLAG_SPECULAR_RIM = 4u;
constant uint FLAG_BLEND_MULTIPLY = 32u;
constant uint NUM_BANDS         = 8u;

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
    bool grad = (inst.flags & FLAG_GRADIENT) != 0u;
    bool spec = (inst.flags & FLAG_SPECULAR_RIM) != 0u;
    float shadow_ox = grad ? 0.0f : inst.shadow_offset_x;
    float shadow_oy = spec ? 0.0f : inst.shadow_offset_y;
    float pad = inst.shadow_blur * 2.5f + max(abs(shadow_ox), abs(shadow_oy)) + 2.0f;

    float2 min_p = inst.rect.xy - float2(pad, pad);
    float2 max_p = inst.rect.xy + inst.rect.zw + float2(pad, pad);

    if (inst.kind == KIND_SEGMENT) {
        float sp = max(0.5f, inst.border_width * 0.5f) + inst.shadow_blur + 2.0f;
        min_p = min(inst.rect.xy, inst.rect.zw) - float2(sp, sp);
        max_p = max(inst.rect.xy, inst.rect.zw) + float2(sp, sp);
    } else if (inst.kind == KIND_ARC) {
        float ap = inst.rect.z + max(0.5f, inst.rect.w * 0.5f) + inst.radii.z + 2.0f;
        min_p = inst.rect.xy - float2(ap, ap);
        max_p = inst.rect.xy + float2(ap, ap);
    } else if (inst.kind == KIND_SHARD) {
        float shp = max(0.5f, inst.border_width * 0.5f) + 2.0f;
        min_p = min(min(inst.rect.xy, inst.rect.zw), inst.radii.xy) - float2(shp, shp);
        max_p = max(max(inst.rect.xy, inst.rect.zw), inst.radii.xy) + float2(shp, shp);
        if ((inst.flags & FLAG_CLIP_ENABLED) != 0u) {
            if (inst.clip_rect.z <= 0.0f || inst.clip_rect.w <= 0.0f) {
                max_p = min_p;
            } else {
                float2 c0 = inst.clip_rect.xy;
                float2 c1 = c0 + inst.clip_rect.zw;
                min_p = max(min_p, c0);
                max_p = max(min_p, min(max_p, c1));
            }
        }
    }

    float2 corner = float2(float((vid == 1u) || (vid == 3u)), float(vid >= 2u));
    float2 px = mix(min_p, max_p, corner);
    float2 ndc = float2((px.x / viewport.size.x) * 2.0f - 1.0f, 1.0f - (px.y / viewport.size.y) * 2.0f);

    VsOut out;
    out.clip_pos = float4(ndc, 0.0f, 1.0f);
    out.pixel_pos = px;
    out.inst_idx = iid;
    return out;
}

static inline float sd_rounded_box(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + float2(r, r);
    return length(max(q, float2(0.0f))) + min(max(q.x, q.y), 0.0f) - r;
}

static inline float sd_rounded_box4(float2 p, float2 b, float4 radii) {
    float2 rx = (p.x > 0.0f) ? radii.yz : radii.xw;
    float r = (p.y > 0.0f) ? rx.y : rx.x;
    return sd_rounded_box(p, b, r);
}

static inline float sd_triangle(float2 p, float2 p0, float2 p1, float2 p2) {
    float2 e0 = p1 - p0;
    float2 e1 = p2 - p1;
    float2 e2 = p0 - p2;
    float2 v0 = p - p0;
    float2 v1 = p - p1;
    float2 v2 = p - p2;
    float2 pq0 = v0 - e0 * clamp(dot(v0, e0) / max(dot(e0, e0), 1e-6f), 0.0f, 1.0f);
    float2 pq1 = v1 - e1 * clamp(dot(v1, e1) / max(dot(e1, e1), 1e-6f), 0.0f, 1.0f);
    float2 pq2 = v2 - e2 * clamp(dot(v2, e2) / max(dot(e2, e2), 1e-6f), 0.0f, 1.0f);
    float s = ((e0.x * e2.y - e0.y * e2.x) >= 0.0f) ? 1.0f : -1.0f;
    float2 d0 = float2(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x));
    float2 d1 = float2(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x));
    float2 d2 = float2(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x));
    float2 d = min(min(d0, d1), d2);
    return -sqrt(d.x) * ((d.y >= 0.0f) ? 1.0f : -1.0f);
}

static inline float sd_segment(float2 p, float2 a, float2 b) {
    float2 pa = p - a;
    float2 ba = b - a;
    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6f), 0.0f, 1.0f);
    return length(pa - ba * h);
}

static inline float4 porter_duff_over(float4 dst, float4 src, float cov) {
    float sa = clamp(src.a * cov, 0.0f, 1.0f);
    if (sa <= 0.0001f) {
        return dst;
    }
    float inv_sa = 1.0f - sa;
    float out_a = sa + dst.a * inv_sa;
    if (out_a <= 0.0001f) {
        return float4(0.0f);
    }
    float3 out_rgb = (src.rgb * sa + dst.rgb * dst.a * inv_sa) / out_a;
    return float4(out_rgb, out_a);
}

static inline uint calc_root_code(float y0, float y1, float y2) {
    uint shift = (y2 > 0.0f ? 4u : 0u) | (y1 > 0.0f ? 2u : 0u) | (y0 > 0.0f ? 1u : 0u);
    return (0x2E74u >> (shift * 2u)) & 3u;
}

static inline float2 solve_quad_roots(float y0, float y1, float y2) {
    float a = y0 - 2.0f * y1 + y2;
    float b = y0 - y1;
    float c = y0;
    if (abs(a) < 1e-5f) {
        float t = abs(b) > 1e-6f ? (c / (2.0f * b)) : 0.0f;
        return float2(t, t);
    }
    float s = sqrt(max(0.0f, b * b - a * c));
    float inv_a = 1.0f / a;
    return float2((b - s) * inv_a, (b + s) * inv_a);
}

static inline float eval_bezier_coverage(
    float2 em_pos,
    float4 em_bounds,
    uint band_base,
    float inv_em_px,
    device const GpuCurve* bezier_curves,
    device const GpuBandHeader* bezier_bands
) {
    float2 span = max(float2(1.0f), em_bounds.zw - em_bounds.xy);
    uint bi_y = min(NUM_BANDS - 1u, uint(max(0.0f, floor(((em_pos.y - em_bounds.y) / span.y) * float(NUM_BANDS)))));
    GpuBandHeader h_hdr = bezier_bands[band_base + bi_y];

    float xcov = 0.0f;
    for (uint i = 0u; i < h_hdr.curve_count; i = i + 1u) {
        GpuCurve c = bezier_curves[h_hdr.curve_offset + i];
        float2 p0 = c.p0 - em_pos;
        float2 p1 = c.p1 - em_pos;
        float2 p2 = c.p2 - em_pos;
        if (max(p0.x, max(p1.x, p2.x)) * inv_em_px < -0.5f) { break; }
        uint code = calc_root_code(p0.y, p1.y, p2.y);
        if (code == 0u) { continue; }
        float2 roots = solve_quad_roots(p0.y, p1.y, p2.y);
        if ((code & 1u) != 0u) {
            float t = roots.x;
            float ax = (1.0f - t) * (1.0f - t) * p0.x + 2.0f * (1.0f - t) * t * p1.x + t * t * p2.x;
            xcov += clamp(ax * inv_em_px + 0.5f, 0.0f, 1.0f);
        }
        if ((code & 2u) != 0u) {
            float t = roots.y;
            float ax = (1.0f - t) * (1.0f - t) * p0.x + 2.0f * (1.0f - t) * t * p1.x + t * t * p2.x;
            xcov -= clamp(ax * inv_em_px + 0.5f, 0.0f, 1.0f);
        }
    }

    uint bi_x = min(NUM_BANDS - 1u, uint(max(0.0f, floor(((em_pos.x - em_bounds.x) / span.x) * float(NUM_BANDS)))));
    GpuBandHeader v_hdr = bezier_bands[band_base + NUM_BANDS + bi_x];

    float ycov = 0.0f;
    for (uint j = 0u; j < v_hdr.curve_count; j = j + 1u) {
        GpuCurve c = bezier_curves[v_hdr.curve_offset + j];
        float2 p0 = c.p0 - em_pos;
        float2 p1 = c.p1 - em_pos;
        float2 p2 = c.p2 - em_pos;
        if (max(p0.y, max(p1.y, p2.y)) * inv_em_px < -0.5f) { break; }
        uint code = calc_root_code(p0.x, p1.x, p2.x);
        if (code == 0u) { continue; }
        float2 roots = solve_quad_roots(p0.x, p1.x, p2.x);
        if ((code & 1u) != 0u) {
            float t = roots.x;
            float ay = (1.0f - t) * (1.0f - t) * p0.y + 2.0f * (1.0f - t) * t * p1.y + t * t * p2.y;
            ycov -= clamp(ay * inv_em_px + 0.5f, 0.0f, 1.0f);
        }
        if ((code & 2u) != 0u) {
            float t = roots.y;
            float ay = (1.0f - t) * (1.0f - t) * p0.y + 2.0f * (1.0f - t) * t * p1.y + t * t * p2.y;
            ycov += clamp(ay * inv_em_px + 0.5f, 0.0f, 1.0f);
        }
    }

    return clamp((clamp(abs(xcov), 0.0f, 1.0f) + clamp(abs(ycov), 0.0f, 1.0f)) * 0.5f, 0.0f, 1.0f);
}

fragment float4 fs_main(
    VsOut in [[stage_in]],
    constant ViewportUniform& viewport [[buffer(0)]],
    device const Instance* instances [[buffer(1)]],
    device const GpuCurve* bezier_curves [[buffer(2)]],
    device const GpuBandHeader* bezier_bands [[buffer(3)]],
    texture2d<float> glyph_atlas [[texture(0)]],
    texture2d<float> image_atlas [[texture(1)]],
    sampler glyph_sampler [[sampler(0)]]
) {
    Instance inst = instances[in.inst_idx];

    if ((inst.flags & FLAG_CLIP_ENABLED) != 0u) {
        float2 c0 = inst.clip_rect.xy;
        float2 c1 = c0 + inst.clip_rect.zw;
        if (inst.clip_rect.z <= 0.0f || inst.clip_rect.w <= 0.0f || in.pixel_pos.x < c0.x || in.pixel_pos.y < c0.y || in.pixel_pos.x > c1.x || in.pixel_pos.y > c1.y) {
            discard_fragment();
        }
    }

    if (inst.kind == KIND_GLYPH) {
        if (inst.rect.z <= 0.0f || inst.rect.w <= 0.0f) { discard_fragment(); }
        float2 raw_t = (in.pixel_pos - inst.rect.xy) / inst.rect.zw;
        if (raw_t.x < 0.0f || raw_t.y < 0.0f || raw_t.x > 1.0f || raw_t.y > 1.0f) { discard_fragment(); }
        float2 uv = mix(inst.radii.xy, inst.radii.zw, raw_t) / viewport.atlas_size;
        float cov = glyph_atlas.sample(glyph_sampler, uv).r;
        return float4(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
    }

    if (inst.kind == KIND_IMAGE) {
        if (inst.rect.z <= 0.0f || inst.rect.w <= 0.0f) { discard_fragment(); }
        // Test unscaled UV order and compare half-spans to half of f32 max to avoid overflow.
        float2 half_uv_span = inst.radii.zw * 0.5f - inst.radii.xy * 0.5f;
        if (!(inst.radii.z > inst.radii.x && inst.radii.w > inst.radii.y &&
              half_uv_span.x <= 1.7014117e38f && half_uv_span.y <= 1.7014117e38f)) { discard_fragment(); }
        float2 half_ext = inst.rect.zw * 0.5f;
        float2 center = inst.rect.xy + half_ext;
        float r = clamp(inst.shadow_offset_x, 0.0f, min(half_ext.x, half_ext.y));
        float sd = sd_rounded_box(in.pixel_pos - center, half_ext, r);
        float cov = clamp(0.5f - sd, 0.0f, 1.0f);
        if (cov <= 0.001f) { discard_fragment(); }
        float2 t = clamp((in.pixel_pos - inst.rect.xy) / inst.rect.zw, float2(0.0f), float2(1.0f));
        float4 taps = (inst.flags & 64u) != 0u ? inst.shadow_rgba : float4(0.0f);
        float2 tap = min(max(t, taps.xy), float2(1.0f) - taps.zw);
        float2 tex_dims = float2(image_atlas.get_width(), image_atlas.get_height());
        float2 uv = mix(inst.radii.xy, inst.radii.zw, tap) / max(tex_dims, float2(1.0f));
        float4 col = image_atlas.sample(glyph_sampler, uv) * inst.fill_rgba;
        float4 out_col = porter_duff_over(float4(0.0f), col, cov);
        if (inst.border_width > 0.001f && inst.border_rgba.a > 0.001f) {
            float inner = clamp(0.5f - (sd + inst.border_width), 0.0f, 1.0f);
            float ring = max(0.0f, cov - inner);
            if (ring > 0.001f) {
                out_col = porter_duff_over(out_col, inst.border_rgba, ring);
            }
        }
        if ((inst.flags & FLAG_BLEND_MULTIPLY) != 0u) {
            return float4(out_col.rgb * out_col.a, out_col.a);
        }
        return out_col;
    }

    if (inst.kind == KIND_BEZIER_GLYPH) {
        if (inst.rect.z <= 0.0f || inst.rect.w <= 0.0f) { discard_fragment(); }
        float2 t = clamp((in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, float2(1.0f)), float2(0.0f), float2(1.0f));
        float4 em_bounds = inst.radii;
        float2 em_pos = float2(mix(em_bounds.x, em_bounds.z, t.x), mix(em_bounds.w, em_bounds.y, t.y));
        float inv_em_px = inst.rect.w / max(1.0f, em_bounds.w - em_bounds.y);
        float cov = eval_bezier_coverage(em_pos, em_bounds, inst.node_id, inv_em_px, bezier_curves, bezier_bands);
        return float4(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
    }

    if (inst.kind == KIND_GLOW) {
        if (inst.rect.z <= 0.0f || inst.rect.w <= 0.0f) { discard_fragment(); }
        float2 half_ext = inst.rect.zw * 0.5f;
        float2 center = inst.rect.xy + half_ext;
        float d = length((in.pixel_pos - center) / max(half_ext, float2(1e-4f)));
        float t = clamp(1.0f - d, 0.0f, 1.0f);
        float falloff = t * t * (3.0f - 2.0f * t);
        if (falloff <= 0.001f) { discard_fragment(); }
        return float4(inst.fill_rgba.rgb, inst.fill_rgba.a * falloff);
    }

    if (inst.kind == KIND_SHARD) {
        float2 p0 = inst.rect.xy;
        float2 p1 = inst.rect.zw;
        float2 p2 = inst.radii.xy;
        float2 e0 = p1 - p0;
        float2 e2 = p0 - p2;
        if (fabs(e0.x * e2.y - e0.y * e2.x) <= 1e-4f) { discard_fragment(); }
        float d = sd_triangle(in.pixel_pos, p0, p1, p2);
        float4 out_col = float4(0.0f);
        float cov = clamp(0.5f - d, 0.0f, 1.0f);
        if (cov > 0.001f) {
            out_col = porter_duff_over(out_col, inst.fill_rgba, cov);
        }
        if (inst.border_width > 0.05f && inst.border_rgba.a > 0.001f) {
            float bcov = clamp(0.5f - (fabs(d) - inst.border_width * 0.5f), 0.0f, 1.0f);
            if (bcov > 0.001f) {
                out_col = porter_duff_over(out_col, inst.border_rgba, bcov);
            }
        }
        if (out_col.a <= 0.001f) { discard_fragment(); }
        return out_col;
    }

    if (inst.kind == KIND_SEGMENT) {
        float r = max(0.5f, inst.border_width * 0.5f);
        float d = sd_segment(in.pixel_pos, inst.rect.xy, inst.rect.zw);
        float4 out_col = float4(0.0f);
        if (inst.shadow_blur > 0.1f && inst.shadow_rgba.a > 0.001f && d < r + inst.shadow_blur) {
            float gt = clamp(1.0f - (d - r) / inst.shadow_blur, 0.0f, 1.0f);
            out_col = porter_duff_over(out_col, inst.shadow_rgba, gt * gt);
        }
        float cov = clamp(0.5f + (r - d), 0.0f, 1.0f);
        if (cov > 0.001f) {
            out_col = porter_duff_over(out_col, inst.fill_rgba, cov);
        }
        if (out_col.a <= 0.001f) { discard_fragment(); }
        return out_col;
    }

    if (inst.kind == KIND_ARC) {
        float radius = inst.rect.z;
        float sweep = clamp(inst.radii.y, 0.0f, 6.2831853f);
        if (radius <= 0.5f || sweep <= 0.001f) { discard_fragment(); }
        float2 d = in.pixel_pos - inst.rect.xy;
        float half_t = max(0.5f, inst.rect.w * 0.5f);
        float raw_rel = atan2(d.y, d.x) - inst.radii.x;
        float rel = raw_rel - floor(raw_rel / 6.2831853f) * 6.2831853f;
        float arc_d = abs(length(d) - radius);
        if (rel > sweep) {
            float2 c0 = float2(cos(inst.radii.x), sin(inst.radii.x)) * radius;
            float end_a = inst.radii.x + sweep;
            float2 c1 = float2(cos(end_a), sin(end_a)) * radius;
            arc_d = min(length(d - c0), length(d - c1));
        }
        float4 out_col = float4(0.0f);
        float glow = inst.radii.z;
        if (glow > 0.1f && inst.shadow_rgba.a > 0.001f && arc_d < half_t + glow) {
            float gt = clamp(1.0f - (arc_d - half_t) / glow, 0.0f, 1.0f);
            out_col = porter_duff_over(out_col, inst.shadow_rgba, gt * gt);
        }
        float cov = clamp(0.5f + (half_t - arc_d), 0.0f, 1.0f);
        if (cov > 0.001f) {
            out_col = porter_duff_over(out_col, inst.fill_rgba, cov);
        }
        if (out_col.a <= 0.001f) { discard_fragment(); }
        return out_col;
    }

    if (inst.rect.z <= 0.0f || inst.rect.w <= 0.0f) { discard_fragment(); }
    float2 half_ext = inst.rect.zw * 0.5f;
    float2 center = inst.rect.xy + half_ext;
    float max_r = min(half_ext.x, half_ext.y);
    float4 r4 = clamp(inst.radii, float4(0.0f), float4(max_r));
    bool grad = (inst.flags & FLAG_GRADIENT) != 0u;
    bool spec = (inst.flags & FLAG_SPECULAR_RIM) != 0u;
    float shadow_ox = grad ? 0.0f : inst.shadow_offset_x;
    float shadow_oy = spec ? 0.0f : inst.shadow_offset_y;

    float4 out_col = float4(0.0f);
    if (inst.shadow_rgba.a > 0.001f && inst.shadow_blur > 0.001f) {
        float sd_shadow = sd_rounded_box4(in.pixel_pos - (center + float2(shadow_ox, shadow_oy)), half_ext, r4);
        float sigma = max(0.5f, inst.shadow_blur * 0.5f);
        float s_cov = 1.0f - smoothstep(-sigma * 0.5f, sigma * 2.0f, sd_shadow);
        if (s_cov > 0.001f) {
            out_col = porter_duff_over(out_col, inst.shadow_rgba, s_cov);
        }
    }

    float sd = sd_rounded_box4(in.pixel_pos - center, half_ext, r4);
    float fill_cov = clamp(0.5f - sd, 0.0f, 1.0f);
    float ny = (in.pixel_pos.y - inst.rect.y) / max(1.0f, inst.rect.w);
    if (fill_cov > 0.001f) {
        float4 col = inst.fill_rgba;
        if (grad) {
            float nx = (in.pixel_pos.x - inst.rect.x) / max(1.0f, inst.rect.z);
            float ang = inst.shadow_offset_x;
            float t = clamp((nx - 0.5f) * cos(ang) + (ny - 0.5f) * sin(ang) + 0.5f, 0.0f, 1.0f);
            col = mix(inst.fill_rgba, inst.border_rgba, t);
        }
        if (col.a > 0.001f) {
            out_col = porter_duff_over(out_col, col, fill_cov);
        }
    }

    if (!grad && inst.border_width > 0.001f && inst.border_rgba.a > 0.001f && fill_cov > 0.001f) {
        float inner_cov = clamp(0.5f - (sd + inst.border_width), 0.0f, 1.0f);
        float ring_cov = max(0.0f, fill_cov - inner_cov);
        if (ring_cov > 0.001f) {
            out_col = porter_duff_over(out_col, inst.border_rgba, ring_cov);
        }
    }

    if (spec && fill_cov > 0.001f) {
        float inner_cov = clamp(0.5f - (sd + 1.4f), 0.0f, 1.0f);
        float rim_cov = max(0.0f, fill_cov - inner_cov);
        float top_bias = clamp(1.25f - ny * 1.6f, 0.15f, 1.0f);
        if (rim_cov > 0.001f) {
            out_col = porter_duff_over(out_col, float4(1.0f, 1.0f, 1.0f, 0.45f * top_bias), rim_cov);
        }
    }

    if (out_col.a <= 0.001f) { discard_fragment(); }
    return out_col;
}
