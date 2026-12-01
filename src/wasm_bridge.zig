//! Reusable, zero-allocation WebAssembly host bridge for Burin applications.
//! Decouples downstream `wasm32-freestanding` apps from the multi-demo showcase (`wasm_api.zig`)
//! and exports:
//! 1. Compact 128-byte `Instance[]` draw buffers + R8 `GlyphAtlas` and RGBA8 `ImageAtlas` descriptors
//!    with monotonic `generation` counters for 120fps WebGL2/WebGPU instanced rendering at HiDPI DPR,
//! 2. Ready-to-compile WebGL2 GLSL ES 3.00 (`WEBGL2_UBER_VERTEX_GLSL`, `WEBGL2_UBER_FRAGMENT_GLSL`)
//!    and WebGPU WGSL (`WEBGPU_UBER_WGSL`) instanced uber-quad shaders covering all 7 `instance.Kind` primitives,
//! 3. Browser/OS native ergonomics bridge: smooth wheel scroll physics, stateful text editing,
//!    clipboard copy/cut/paste, IME UTF-8 text commit, keyboard shortcuts, and hidden ARIA DOM mirror HTML,
//! 4. Optional tiled CPU fallback rasterizer (`rasterizeTileRgba`).

const std = @import("std");
const assert = std.debug.assert;
const instance = @import("instance.zig");
const theme = @import("theme.zig");
const atlas_mod = @import("atlas.zig");
const image_atlas_mod = @import("image_atlas.zig");
const kit = @import("kit.zig");
const hit_test = @import("hit_test.zig");
const cpu_raster = @import("cpu_raster.zig");
const scroll_mod = @import("scroll.zig");
const input_mod = @import("input.zig");
const a11y_mod = @import("a11y.zig");

pub const PointerButton = enum(u8) {
    left = 0,
    middle = 1,
    right = 2,
};

pub const MOD_SHIFT: u8 = 1 << 0;
pub const MOD_CTRL: u8 = 1 << 1;
pub const MOD_ALT: u8 = 1 << 2;
pub const MOD_META: u8 = 1 << 3;

pub const KEY_BACKSPACE: u32 = 8;
pub const KEY_TAB: u32 = 9;
pub const KEY_ENTER: u32 = 13;
pub const KEY_ESCAPE: u32 = 27;
pub const KEY_END: u32 = 35;
pub const KEY_HOME: u32 = 36;
pub const KEY_LEFT: u32 = 37;
pub const KEY_UP: u32 = 38;
pub const KEY_RIGHT: u32 = 39;
pub const KEY_DOWN: u32 = 40;
pub const KEY_DELETE: u32 = 46;
pub const KEY_A: u32 = 65;
pub const KEY_Z: u32 = 90;

/// Zero-copy texture upload descriptor for WebGL2 `gl.texSubImage2D` / WebGPU `queue.writeTexture`.
pub const AtlasTextureDescriptor = extern struct {
    ptr: [*]const u8,
    byte_len: u32,
    width: u32,
    height: u32,
    channels: u32,
    generation: u32,
};

pub fn describeGlyphAtlas(ga: *const atlas_mod.GlyphAtlas) AtlasTextureDescriptor {
    return .{
        .ptr = &ga.pixels,
        .byte_len = @intCast(ga.pixels.len),
        .width = atlas_mod.ATLAS_W,
        .height = atlas_mod.ATLAS_H,
        .channels = 1,
        .generation = ga.generation,
    };
}

pub fn describeImageAtlas(ia: *const image_atlas_mod.ImageAtlas) AtlasTextureDescriptor {
    return .{
        .ptr = &ia.pixels,
        .byte_len = @intCast(ia.pixels.len),
        .width = image_atlas_mod.IMG_ATLAS_W,
        .height = image_atlas_mod.IMG_ATLAS_H,
        .channels = 4,
        .generation = ia.generation,
    };
}

/// WebGL2 GLSL ES 3.00 instanced vertex shader consuming the 128-byte `Instance` layout
/// (uploaded as 8 `vec4` per-instance attributes at locations 0..7 or fetched from an instance texture).
pub const WEBGL2_UBER_VERTEX_GLSL: []const u8 =
    \\#version 300 es
    \\precision highp float;
    \\layout(location = 0) in vec4 i_rect;        // x, y, w, h (or x0, y0, x1, y1 for segment)
    \\layout(location = 1) in vec4 i_radii;       // r_tl, r_tr, r_br, r_bl (or atlas UVs for glyph/image)
    \\layout(location = 2) in vec4 i_fill_rgba;
    \\layout(location = 3) in vec4 i_border_rgba;
    \\layout(location = 4) in vec4 i_shadow_rgba;
    \\layout(location = 5) in vec4 i_clip_rect;
    \\layout(location = 6) in vec4 i_params;      // border_w, shadow_blur, shadow_ox (or image corner_r), shadow_oy
    \\layout(location = 7) in uvec4 i_meta;       // kind, flags, z_order, node_id
    \\uniform vec2 u_viewport;                    // logical CSS viewport (width, height)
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
    \\void main() {
    \\    vec2 corners[6] = vec2[6](
    \\        vec2(0.0, 0.0), vec2(1.0, 0.0), vec2(0.0, 1.0),
    \\        vec2(0.0, 1.0), vec2(1.0, 0.0), vec2(1.0, 1.0)
    \\    );
    \\    vec2 uv = corners[gl_VertexID % 6];
    \\    float pad = (i_meta.x == 0u) ? (i_params.y * 2.5 + 2.0) : 2.0;
    \\    vec2 box_min = (i_meta.x == 4u) ? (min(i_rect.xy, i_rect.zw) - vec2(i_params.x + pad))
    \\                 : (i_meta.x == 5u) ? (i_rect.xy - vec2(i_rect.z + max(0.5, i_rect.w * 0.5) + i_radii.z + pad))
    \\                 : (i_rect.xy - vec2(pad));
    \\    vec2 box_max = (i_meta.x == 4u) ? (max(i_rect.xy, i_rect.zw) + vec2(i_params.x + pad))
    \\                 : (i_meta.x == 5u) ? (i_rect.xy + vec2(i_rect.z + max(0.5, i_rect.w * 0.5) + i_radii.z + pad))
    \\                 : (i_rect.xy + i_rect.zw + vec2(pad));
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
    \\}
;

/// WebGL2 GLSL ES 3.00 fragment shader evaluating analytic SDF rounded rects, R8 glyphs,
/// frosted-glass surfaces, radial glows, capsule line segments, radial arcs, and rounded RGBA8 images.
pub const WEBGL2_UBER_FRAGMENT_GLSL: []const u8 =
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
    \\float sdRoundedBox(vec2 p, vec2 b, float r) {
    \\    vec2 q = abs(p) - b + r;
    \\    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    \\}
    \\float sdSegment(vec2 p, vec2 a, vec2 b) {
    \\    vec2 pa = p - a, ba = b - a;
    \\    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    \\    return length(pa - ba * h);
    \\}
    \\void main() {
    \\    if ((v_flags & 1u) != 0u) {
    \\        if (v_logical_pos.x < v_clip_rect.x || v_logical_pos.y < v_clip_rect.y ||
    \\            v_logical_pos.x > v_clip_rect.x + v_clip_rect.z || v_logical_pos.y > v_clip_rect.y + v_clip_rect.w) {
    \\            discard;
    \\        }
    \\    }
    \\    if (v_kind == 1u) {
    \\        vec2 t = (v_logical_pos - v_rect.xy) / max(v_rect.zw, vec2(1e-4));
    \\        if (t.x < 0.0 || t.y < 0.0 || t.x > 1.0 || t.y > 1.0) discard;
    \\        vec2 uv = mix(v_radii.xy, v_radii.zw, t) / u_glyph_atlas_size;
    \\        float cov = texture(u_glyph_atlas, uv).r;
    \\        fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * cov);
    \\    } else if (v_kind == 2u) {
    \\        vec2 half_ext = v_rect.zw * 0.5;
    \\        vec2 center = v_rect.xy + half_ext;
    \\        float r = min(v_radii.x, min(half_ext.x, half_ext.y));
    \\        float sd = sdRoundedBox(v_logical_pos - center, half_ext, r);
    \\        float cov = clamp(0.5 - sd, 0.0, 1.0);
    \\        if (cov <= 0.001) discard;
    \\        float ty = clamp((v_logical_pos.y - v_rect.y) / max(v_rect.w, 1.0), 0.0, 1.0);
    \\        vec4 col = mix(v_fill_rgba, vec4(v_fill_rgba.rgb * 0.92 + v_shadow_rgba.rgb * 0.08, v_fill_rgba.a), ty);
    \\        if (v_params.x > 0.01 && v_border_rgba.a > 0.01) {
    \\            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
    \\            float ring = max(0.0, cov - inner) / max(cov, 1e-4);
    \\            col = mix(col, v_border_rgba, ring);
    \\        }
    \\        fragColor = vec4(col.rgb, col.a * cov);
    \\    } else if (v_kind == 3u) {
    \\        vec2 half_ext = max(v_rect.zw * 0.5, vec2(1.0));
    \\        vec2 center = v_rect.xy + half_ext;
    \\        float d = length((v_logical_pos - center) / half_ext);
    \\        float t = clamp(1.0 - d, 0.0, 1.0);
    \\        float falloff = t * t * (3.0 - 2.0 * t);
    \\        if (falloff <= 0.001) discard;
    \\        fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * falloff);
    \\    } else if (v_kind == 5u) {
    \\        float sweep = clamp(v_radii.y, 0.0, 6.2831853);
    \\        if (sweep <= 1e-4) discard;
    \\        vec2 d = v_logical_pos - v_rect.xy;
    \\        float radius = v_rect.z;
    \\        float half_t = max(0.5, v_rect.w * 0.5);
    \\        float rel = mod(atan(d.y, d.x) - v_radii.x, 6.2831853);
    \\        float arc_d = abs(length(d) - radius);
    \\        if (rel > sweep) {
    \\            vec2 c0 = vec2(cos(v_radii.x), sin(v_radii.x)) * radius;
    \\            float end_a = v_radii.x + sweep;
    \\            vec2 c1 = vec2(cos(end_a), sin(end_a)) * radius;
    \\            arc_d = min(length(d - c0), length(d - c1));
    \\        }
    \\        float cov = clamp(0.5 - (arc_d - half_t), 0.0, 1.0);
    \\        float glow = v_radii.z;
    \\        float glow_a = 0.0;
    \\        if (glow > 0.1 && v_shadow_rgba.a > 0.001 && arc_d < half_t + glow) {
    \\            float gt = clamp(1.0 - (arc_d - half_t) / glow, 0.0, 1.0);
    \\            glow_a = v_shadow_rgba.a * gt * gt;
    \\        }
    \\        float stroke_a = v_fill_rgba.a * cov;
    \\        float out_a = clamp(stroke_a + glow_a * (1.0 - stroke_a), 0.0, 1.0);
    \\        if (out_a <= 0.001) discard;
    \\        vec3 out_rgb = (v_fill_rgba.rgb * stroke_a + v_shadow_rgba.rgb * glow_a * (1.0 - stroke_a)) / max(out_a, 1e-4);
    \\        fragColor = vec4(out_rgb, out_a);
    \\    } else if (v_kind == 6u) {
    \\        vec2 half_ext = v_rect.zw * 0.5;
    \\        vec2 center = v_rect.xy + half_ext;
    \\        float r = clamp(v_params.z, 0.0, min(half_ext.x, half_ext.y));
    \\        float sd = sdRoundedBox(v_logical_pos - center, half_ext, r);
    \\        float cov = clamp(0.5 - sd, 0.0, 1.0);
    \\        if (cov <= 0.001) discard;
    \\        vec2 t = clamp((v_logical_pos - v_rect.xy) / max(v_rect.zw, vec2(1e-4)), 0.0, 1.0);
    \\        vec2 uv = mix(v_radii.xy, v_radii.zw, t) / u_image_atlas_size;
    \\        vec4 tex = texture(u_image_atlas, uv) * v_fill_rgba;
    \\        if (v_params.x > 0.01 && v_border_rgba.a > 0.01) {
    \\            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
    \\            float ring = max(0.0, cov - inner) / max(cov, 1e-4);
    \\            float ba = clamp(v_border_rgba.a * ring, 0.0, 1.0);
    \\            float out_a = ba + tex.a * (1.0 - ba);
    \\            vec3 out_rgb = (v_border_rgba.rgb * ba + tex.rgb * tex.a * (1.0 - ba)) / max(out_a, 1e-4);
    \\            tex = vec4(out_rgb, out_a);
    \\        }
    \\        fragColor = vec4(tex.rgb, tex.a * cov);
    \\    } else if (v_kind == 4u) {
    \\        float r = max(0.5, v_params.x * 0.5);
    \\        float d = sdSegment(v_logical_pos, v_rect.xy, v_rect.zw);
    \\        float cov = clamp(0.5 + (r - d), 0.0, 1.0);
    \\        if (cov <= 0.001) discard;
    \\        fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * cov);
    \\    } else {
    \\        if (v_rect.z <= 0.0 || v_rect.w <= 0.0) discard;
    \\        vec2 half_ext = v_rect.zw * 0.5;
    \\        vec2 center = v_rect.xy + half_ext;
    \\        float r = min(v_radii.x, min(half_ext.x, half_ext.y));
    \\        float sd = sdRoundedBox(v_logical_pos - center, half_ext, r);
    \\        float cov = clamp(0.5 - sd, 0.0, 1.0);
    \\        if (cov <= 0.001) discard;
    \\        vec4 col = v_fill_rgba;
    \\        bool is_grad = (v_flags & 2u) != 0u;
    \\        if (is_grad) {
    \\            vec2 uv = (v_logical_pos - v_rect.xy) / max(v_rect.zw, vec2(1.0));
    \\            float ang = v_params.z;
    \\            float gt = clamp((uv.x - 0.5) * cos(ang) + (uv.y - 0.5) * sin(ang) + 0.5, 0.0, 1.0);
    \\            col = mix(v_fill_rgba, v_border_rgba, gt);
    \\        }
    \\        if (!is_grad && v_params.x > 0.01 && v_border_rgba.a > 0.01) {
    \\            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
    \\            float ring = max(0.0, cov - inner) / max(cov, 1e-4);
    \\            col = mix(col, v_border_rgba, ring);
    \\        }
    \\        fragColor = vec4(col.rgb, col.a * cov);
    \\    }
    \\}
;

/// WebGPU WGSL instanced shader consuming a storage buffer of 128-byte `Instance` records (`array<Instance>`).
pub const WEBGPU_UBER_WGSL: []const u8 =
    \\struct Instance {
    \\    rect: vec4<f32>,
    \\    radii: vec4<f32>,
    \\    fill_rgba: vec4<f32>,
    \\    border_rgba: vec4<f32>,
    \\    shadow_rgba: vec4<f32>,
    \\    clip_rect: vec4<f32>,
    \\    params: vec4<f32>,
    \\    meta_packed: vec4<u32>,
    \\};
    \\struct VsOut {
    \\    @builtin(position) clip_pos: vec4<f32>,
    \\    @location(0) pixel_pos: vec2<f32>,
    \\    @location(1) @interpolate(flat) iid: u32,
    \\};
    \\@group(0) @binding(0) var<uniform> u_viewport: vec4<f32>;
    \\@group(0) @binding(1) var<storage, read> instances: array<Instance>;
    \\@group(0) @binding(2) var glyph_tex: texture_2d<f32>;
    \\@group(0) @binding(3) var image_tex: texture_2d<f32>;
    \\@group(0) @binding(4) var linear_samp: sampler;
    \\const KIND_RECT: u32 = 0u;
    \\const KIND_GLYPH: u32 = 1u;
    \\const KIND_BACKDROP: u32 = 2u;
    \\const KIND_GLOW: u32 = 3u;
    \\const KIND_SEGMENT: u32 = 4u;
    \\const KIND_ARC: u32 = 5u;
    \\const KIND_IMAGE: u32 = 6u;
    \\fn sd_rounded_box(p: vec2<f32>, b: vec2<f32>, r: f32) -> f32 {
    \\    let q = abs(p) - b + vec2<f32>(r, r);
    \\    return min(max(q.x, q.y), 0.0) + length(max(q, vec2<f32>(0.0, 0.0))) - r;
    \\}
    \\fn sd_segment(p: vec2<f32>, a: vec2<f32>, b: vec2<f32>) -> f32 {
    \\    let pa = p - a;
    \\    let ba = b - a;
    \\    let h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
    \\    return length(pa - ba * h);
    \\}
    \\@vertex
    \\fn vs_main(@builtin(vertex_index) vid: u32, @builtin(instance_index) iid: u32) -> VsOut {
    \\    let inst = instances[iid];
    \\    let kind = inst.meta_packed.x;
    \\    let pad = inst.params.y * 2.5 + max(abs(inst.params.z), abs(inst.params.w)) + 2.0;
    \\    var min_p = inst.rect.xy - vec2<f32>(pad, pad);
    \\    var max_p = inst.rect.xy + inst.rect.zw + vec2<f32>(pad, pad);
    \\    if (kind == KIND_SEGMENT) {
    \\        let sp = inst.params.x * 0.5 + inst.params.y + 2.0;
    \\        min_p = min(inst.rect.xy, inst.rect.zw) - vec2<f32>(sp, sp);
    \\        max_p = max(inst.rect.xy, inst.rect.zw) + vec2<f32>(sp, sp);
    \\    } else if (kind == KIND_ARC) {
    \\        let ap = inst.rect.z + max(0.5, inst.rect.w * 0.5) + inst.radii.z + 2.0;
    \\        min_p = inst.rect.xy - vec2<f32>(ap, ap);
    \\        max_p = inst.rect.xy + vec2<f32>(ap, ap);
    \\    }
    \\    let corner = vec2<f32>(f32((vid == 1u) || (vid == 3u)), f32(vid >= 2u));
    \\    let px = mix(min_p, max_p, corner);
    \\    let ndc = vec2<f32>((px.x / u_viewport.x) * 2.0 - 1.0, 1.0 - (px.y / u_viewport.y) * 2.0);
    \\    var out: VsOut;
    \\    out.clip_pos = vec4<f32>(ndc, 0.0, 1.0);
    \\    out.pixel_pos = px;
    \\    out.iid = iid;
    \\    return out;
    \\}
    \\@fragment
    \\fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
    \\    let inst = instances[in.iid];
    \\    let kind = inst.meta_packed.x;
    \\    let flags = inst.meta_packed.y;
    \\    if ((flags & 1u) != 0u) {
    \\        let c0 = inst.clip_rect.xy;
    \\        let c1 = c0 + inst.clip_rect.zw;
    \\        if (in.pixel_pos.x < c0.x || in.pixel_pos.y < c0.y || in.pixel_pos.x > c1.x || in.pixel_pos.y > c1.y) {
    \\            discard;
    \\        }
    \\    }
    \\    if (kind == KIND_GLYPH) {
    \\        let raw_t = (in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, vec2<f32>(1e-4));
    \\        if (raw_t.x < 0.0 || raw_t.y < 0.0 || raw_t.x > 1.0 || raw_t.y > 1.0) { discard; }
    \\        let uv = mix(inst.radii.xy, inst.radii.zw, raw_t) / max(vec2<f32>(textureDimensions(glyph_tex)), vec2<f32>(1.0));
    \\        let cov = textureSampleLevel(glyph_tex, linear_samp, uv, 0.0).r;
    \\        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
    \\    }
    \\    if (kind == KIND_IMAGE) {
    \\        let half_ext = inst.rect.zw * 0.5;
    \\        let center = inst.rect.xy + half_ext;
    \\        let r = clamp(inst.params.z, 0.0, min(half_ext.x, half_ext.y));
    \\        let sd = sd_rounded_box(in.pixel_pos - center, half_ext, r);
    \\        let cov = clamp(0.5 - sd, 0.0, 1.0);
    \\        if (cov <= 0.001) { discard; }
    \\        if (inst.rect.z <= 0.0 || inst.rect.w <= 0.0) { discard; }
    \\        let t = clamp((in.pixel_pos - inst.rect.xy) / inst.rect.zw, vec2<f32>(0.0), vec2<f32>(1.0));
    \\        let uv = mix(inst.radii.xy, inst.radii.zw, t) / max(vec2<f32>(textureDimensions(image_tex)), vec2<f32>(1.0));
    \\        var col = textureSampleLevel(image_tex, linear_samp, uv, 0.0) * inst.fill_rgba;
    \\        if (inst.params.x > 0.01 && inst.border_rgba.a > 0.01) {
    \\            let inner = clamp(0.5 - (sd + inst.params.x), 0.0, 1.0);
    \\            let ring = max(0.0, cov - inner) / max(cov, 1e-4);
    \\            let ba = clamp(inst.border_rgba.a * ring, 0.0, 1.0);
    \\            let out_a = ba + col.a * (1.0 - ba);
    \\            let out_rgb = (inst.border_rgba.rgb * ba + col.rgb * col.a * (1.0 - ba)) / max(out_a, 1e-4);
    \\            col = vec4<f32>(out_rgb, out_a);
    \\        }
    \\        return vec4<f32>(col.rgb, col.a * cov);
    \\    }
    \\    if (kind == KIND_GLOW) {
    \\        let half_ext = max(inst.rect.zw * 0.5, vec2<f32>(1.0));
    \\        let center = inst.rect.xy + half_ext;
    \\        let d = length((in.pixel_pos - center) / half_ext);
    \\        let t = clamp(1.0 - d, 0.0, 1.0);
    \\        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * t * t * (3.0 - 2.0 * t));
    \\    }
    \\    if (kind == KIND_SEGMENT) {
    \\        let r = max(0.5, inst.params.x * 0.5);
    \\        let cov = clamp(0.5 + (r - sd_segment(in.pixel_pos, inst.rect.xy, inst.rect.zw)), 0.0, 1.0);
    \\        return vec4<f32>(inst.fill_rgba.rgb, inst.fill_rgba.a * cov);
    \\    }
    \\    if (kind == KIND_ARC) {
    \\        let sweep = clamp(inst.radii.y, 0.0, 6.2831853);
    \\        if (sweep <= 1e-4) { discard; }
    \\        let d = in.pixel_pos - inst.rect.xy;
    \\        let radius = inst.rect.z;
    \\        let half_t = max(0.5, inst.rect.w * 0.5);
    \\        let raw_rel = atan2(d.y, d.x) - inst.radii.x;
    \\        let rel = raw_rel - floor(raw_rel / 6.2831853) * 6.2831853;
    \\        var arc_d = abs(length(d) - radius);
    \\        if (rel > sweep) {
    \\            let c0 = vec2<f32>(cos(inst.radii.x), sin(inst.radii.x)) * radius;
    \\            let end_a = inst.radii.x + sweep;
    \\            let c1 = vec2<f32>(cos(end_a), sin(end_a)) * radius;
    \\            arc_d = min(length(d - c0), length(d - c1));
    \\        }
    \\        let cov = clamp(0.5 - (arc_d - half_t), 0.0, 1.0);
    \\        let glow = inst.radii.z;
    \\        var glow_a: f32 = 0.0;
    \\        if (glow > 0.1 && inst.shadow_rgba.a > 0.001 && arc_d < half_t + glow) {
    \\            let gt = clamp(1.0 - (arc_d - half_t) / glow, 0.0, 1.0);
    \\            glow_a = inst.shadow_rgba.a * gt * gt;
    \\        }
    \\        let stroke_a = inst.fill_rgba.a * cov;
    \\        let out_a = clamp(stroke_a + glow_a * (1.0 - stroke_a), 0.0, 1.0);
    \\        if (out_a <= 0.001) { discard; }
    \\        let out_rgb = (inst.fill_rgba.rgb * stroke_a + inst.shadow_rgba.rgb * glow_a * (1.0 - stroke_a)) / max(out_a, 1e-4);
    \\        return vec4<f32>(out_rgb, out_a);
    \\    }
    \\    if (inst.rect.z <= 0.0 || inst.rect.w <= 0.0) { discard; }
    \\    let half_ext = inst.rect.zw * 0.5;
    \\    let center = inst.rect.xy + half_ext;
    \\    let r = min(inst.radii.x, min(half_ext.x, half_ext.y));
    \\    let sd = sd_rounded_box(in.pixel_pos - center, half_ext, r);
    \\    let cov = clamp(0.5 - sd, 0.0, 1.0);
    \\    if (cov <= 0.001) { discard; }
    \\    var col = inst.fill_rgba;
    \\    let is_grad = (flags & 2u) != 0u;
    \\    if (kind == KIND_BACKDROP) {
    \\        let ty = clamp((in.pixel_pos.y - inst.rect.y) / max(inst.rect.w, 1.0), 0.0, 1.0);
    \\        col = mix(inst.fill_rgba, vec4<f32>(inst.fill_rgba.rgb * 0.92 + inst.shadow_rgba.rgb * 0.08, inst.fill_rgba.a), ty);
    \\    } else if (is_grad) {
    \\        let uv = (in.pixel_pos - inst.rect.xy) / max(inst.rect.zw, vec2<f32>(1.0));
    \\        let ang = inst.params.z;
    \\        let gt = clamp((uv.x - 0.5) * cos(ang) + (uv.y - 0.5) * sin(ang) + 0.5, 0.0, 1.0);
    \\        col = mix(inst.fill_rgba, inst.border_rgba, gt);
    \\    }
    \\    if ((!is_grad || kind == KIND_BACKDROP) && inst.params.x > 0.01 && inst.border_rgba.a > 0.01) {
    \\        let inner = clamp(0.5 - (sd + inst.params.x), 0.0, 1.0);
    \\        let ring = max(0.0, cov - inner) / max(cov, 1e-4);
    \\        col = mix(col, inst.border_rgba, ring);
    \\    }
    \\    return vec4<f32>(col.rgb, col.a * cov);
    \\}
;

/// Parameterized zero-heap WebAssembly bridge holding the frame's `Instance[]` command stream,
/// viewport/HiDPI state, pointer/keyboard input state, smooth scroll physics, stateful text editor
/// (with clipboard copy/cut/paste and IME input), hit-tested widget ID, and resolved cursor.
pub fn WasmHostBridge(comptime max_instances: usize) type {
    comptime {
        assert(max_instances >= 16);
    }

    return struct {
        const Self = @This();

        width: u32 = 1280,
        height: u32 = 720,
        scale_factor: f32 = 1.0,
        frame_index: u64 = 0,

        pointer_x: f32 = 0.0,
        pointer_y: f32 = 0.0,
        pointer_down: bool = false,
        pointer_button: u8 = 0,
        scroll_dx: f32 = 0.0,
        scroll_dy: f32 = 0.0,

        last_key_code: u32 = 0,
        key_down: bool = false,
        modifiers: u8 = 0,

        active_cursor: kit.CursorKind = .default,
        hovered_node_id: u32 = 0,
        pressed_node_id: u32 = 0,
        focused_node_id: u32 = 0,

        scroll: scroll_mod.ScrollViewport = .{
            .occupied = true,
            .node_id = 1,
            .viewport_w = 1280.0,
            .viewport_h = 720.0,
            .content_w = 1280.0,
            .content_h = 720.0,
        },
        editor: input_mod.TextEdit = .{},

        instances: [max_instances]instance.Instance = @splat(.{}),
        instance_count: u32 = 0,

        pub fn reset(self: *Self, width: u32, height: u32, scale_factor: f32) void {
            self.width = @max(1, width);
            self.height = @max(1, height);
            self.scale_factor = if (std.math.isFinite(scale_factor) and scale_factor >= 0.5 and scale_factor <= 4.0) scale_factor else 1.0;
            self.frame_index = 0;
            self.pointer_x = 0.0;
            self.pointer_y = 0.0;
            self.pointer_down = false;
            self.pointer_button = 0;
            self.scroll_dx = 0.0;
            self.scroll_dy = 0.0;
            self.last_key_code = 0;
            self.key_down = false;
            self.modifiers = 0;
            self.active_cursor = .default;
            self.hovered_node_id = 0;
            self.pressed_node_id = 0;
            self.focused_node_id = 0;
            self.scroll = .{
                .occupied = true,
                .node_id = 1,
                .viewport_w = @floatFromInt(self.width),
                .viewport_h = @floatFromInt(self.height),
                .content_w = @floatFromInt(self.width),
                .content_h = @floatFromInt(self.height),
            };
            self.editor.init();
            self.instance_count = 0;
        }

        pub fn setViewport(self: *Self, ga: ?*atlas_mod.GlyphAtlas, width: u32, height: u32, scale_factor: f32) void {
            self.width = @max(1, width);
            self.height = @max(1, height);
            self.scroll.viewport_w = @floatFromInt(self.width);
            self.scroll.viewport_h = @floatFromInt(self.height);
            if (std.math.isFinite(scale_factor) and scale_factor >= 0.5 and scale_factor <= 4.0) {
                self.scale_factor = scale_factor;
                if (ga) |a| {
                    a.setScaleFactor(scale_factor) catch {};
                }
            }
        }

        pub fn physicalWidth(self: *const Self) u32 {
            const scaled = @round(@as(f64, @floatFromInt(self.width)) * @as(f64, self.scale_factor));
            const clamped = std.math.clamp(scaled, 1.0, @as(f64, @floatFromInt(std.math.maxInt(u32))));
            return @intFromFloat(clamped);
        }

        pub fn physicalHeight(self: *const Self) u32 {
            const scaled = @round(@as(f64, @floatFromInt(self.height)) * @as(f64, self.scale_factor));
            const clamped = std.math.clamp(scaled, 1.0, @as(f64, @floatFromInt(std.math.maxInt(u32))));
            return @intFromFloat(clamped);
        }

        pub fn onPointerMove(self: *Self, x: f32, y: f32) void {
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) return;
            self.pointer_x = x;
            self.pointer_y = y;
            self.hovered_node_id = hit_test.hitTestWidgetId(self.instanceSlice(), x, y) orelse 0;
        }

        pub fn onPointerButton(self: *Self, x: f32, y: f32, button: u8, down: bool) u32 {
            if (!std.math.isFinite(x) or !std.math.isFinite(y)) return 0;
            self.onPointerMove(x, y);
            self.pointer_button = button;
            self.pointer_down = down;
            if (down) {
                self.pressed_node_id = self.hovered_node_id;
                self.focused_node_id = self.hovered_node_id;
            }
            return self.hovered_node_id;
        }

        pub fn onWheel(self: *Self, dx: f32, dy: f32) void {
            if (!std.math.isFinite(dx) or !std.math.isFinite(dy)) return;
            const cdx = std.math.clamp(dx, -1e6, 1e6);
            const cdy = std.math.clamp(dy, -1e6, 1e6);
            self.scroll_dx = std.math.clamp(self.scroll_dx + cdx, -1e7, 1e7);
            self.scroll_dy = std.math.clamp(self.scroll_dy + cdy, -1e7, 1e7);
        }

        /// Feeds browser/OS wheel deltas directly into `self.scroll` physics with rubber-band bounds.
        pub fn onWheelSmooth(self: *Self, dx: f32, dy: f32, max_scroll_y: f32) void {
            if (!std.math.isFinite(dx) or !std.math.isFinite(dy) or !std.math.isFinite(max_scroll_y)) return;
            const cdx = std.math.clamp(dx, -1e6, 1e6);
            const cdy = std.math.clamp(dy, -1e6, 1e6);
            const cmax = std.math.clamp(max_scroll_y, 0.0, 1e7);
            self.onWheel(cdx, cdy);
            self.scroll.content_h = self.scroll.viewport_h + cmax;
            self.scroll.applyImpulse(cdx, cdy, 0.0, cdy * 6.0);
        }

        pub fn tickScroll(self: *Self, dt_sec: f32, max_scroll_y: f32) f32 {
            if (!std.math.isFinite(dt_sec) or !std.math.isFinite(max_scroll_y)) return self.scroll.offset_y;
            const cmax = std.math.clamp(max_scroll_y, 0.0, 1e7);
            self.scroll.content_h = self.scroll.viewport_h + cmax;
            const clamped_dt = std.math.clamp(dt_sec, 0.0, 0.25);
            const dt_ns: u64 = @intFromFloat(clamped_dt * 1_000_000_000.0);
            _ = self.scroll.step(dt_ns);
            return self.scroll.offset_y;
        }

        pub fn consumeWheel(self: *Self) [2]f32 {
            const out = [2]f32{ self.scroll_dx, self.scroll_dy };
            self.scroll_dx = 0.0;
            self.scroll_dy = 0.0;
            return out;
        }

        pub fn onKey(self: *Self, key_code: u32, down: bool, modifiers: u8) void {
            self.last_key_code = key_code;
            self.key_down = down;
            self.modifiers = modifiers;
        }

        /// Handles standard desktop/browser editing shortcuts (Ctrl/Cmd+A, Ctrl/Cmd+Z, Backspace,
        /// Delete, Enter, Arrow keys, Home/End) on `self.editor`. Returns `true` if handled.
        pub fn onKeyShortcut(self: *Self, key_code: u32, modifiers: u8) bool {
            const shift = (modifiers & MOD_SHIFT) != 0;
            const cmd_or_ctrl = (modifiers & (MOD_CTRL | MOD_META)) != 0;

            if (cmd_or_ctrl) {
                if (key_code == KEY_A) {
                    self.editor.selectAll();
                    return true;
                }
                if (key_code == KEY_Z) {
                    if (shift) {
                        _ = self.editor.redo();
                    } else {
                        _ = self.editor.undo();
                    }
                    return true;
                }
            }

            switch (key_code) {
                KEY_BACKSPACE => {
                    self.editor.backspace();
                    return true;
                },
                KEY_DELETE => {
                    self.editor.deleteForward();
                    return true;
                },
                KEY_ENTER => {
                    _ = self.editor.handleEnter(shift, false) catch {};
                    return true;
                },
                KEY_LEFT => {
                    self.editor.moveLeft(shift);
                    return true;
                },
                KEY_RIGHT => {
                    self.editor.moveRight(shift);
                    return true;
                },
                KEY_HOME => {
                    self.editor.moveDocHome(shift);
                    return true;
                },
                KEY_END => {
                    self.editor.moveDocEnd(shift);
                    return true;
                },
                else => return false,
            }
        }

        /// Copies the active selection (or full buffer if none) in `self.editor` into `out_buf` for browser/OS clipboard export.
        pub fn onClipboardCopy(self: *const Self, out_buf: []u8) error{BufferTooSmall}![]const u8 {
            const src = self.editor.copySlice();
            if (src.len > out_buf.len) return error.BufferTooSmall;
            if (src.len > 0) @memcpy(out_buf[0..src.len], src);
            return out_buf[0..src.len];
        }

        /// Cuts only the active selection in `self.editor` into `out_buf` (no-op if no selection).
        pub fn onClipboardCut(self: *Self, out_buf: []u8) error{BufferTooSmall}![]const u8 {
            if (!self.editor.hasSelection()) return out_buf[0..0];
            const src = self.editor.copySlice();
            if (src.len > out_buf.len) return error.BufferTooSmall;
            if (src.len > 0) @memcpy(out_buf[0..src.len], src);
            self.editor.deleteSelection();
            return out_buf[0..src.len];
        }

        /// Pastes UTF-8 clipboard bytes into `self.editor` (replacing any active selection).
        pub fn onClipboardPaste(self: *Self, utf8_bytes: []const u8) !void {
            try self.editor.insert(utf8_bytes);
        }

        /// Commits an IME composition string (UTF-8) into `self.editor`.
        pub fn onImeCommit(self: *Self, utf8_bytes: []const u8) !void {
            try self.editor.commitComposition(utf8_bytes);
        }

        /// Starts a new frame and returns a `kit.DrawBuilder` writing directly into `self.instances`.
        pub fn beginFrame(self: *Self, tokens: *const theme.ThemeTokens, ga: *atlas_mod.GlyphAtlas) kit.DrawBuilder {
            self.instance_count = 0;
            return kit.DrawBuilder.init(&self.instances, tokens, ga);
        }

        /// Finalizes the frame, updates cursor & hit-test state at `(pointer_x, pointer_y)`,
        /// and increments `frame_index`.
        pub fn endFrame(self: *Self, ui: *const kit.DrawBuilder) void {
            self.instance_count = ui.len;
            self.active_cursor = ui.resolveCursor(self.pointer_x, self.pointer_y);
            self.hovered_node_id = hit_test.hitTestWidgetId(self.instanceSlice(), self.pointer_x, self.pointer_y) orelse 0;
            self.frame_index += 1;
        }

        pub fn instanceSlice(self: *const Self) []const instance.Instance {
            return self.instances[0..self.instance_count];
        }

        /// Pointer to the packed 128-byte `Instance[]` array in WASM linear memory for WebGL2/WebGPU upload.
        pub fn instancePtr(self: *const Self) [*]const instance.Instance {
            return &self.instances;
        }

        /// Raw byte pointer to the `Instance[]` command stream (`instanceByteLen()` bytes).
        pub fn instanceBytesPtr(self: *const Self) [*]const u8 {
            return @ptrCast(&self.instances);
        }

        pub fn instanceCount(self: *const Self) u32 {
            return self.instance_count;
        }

        pub fn instanceByteLen(self: *const Self) usize {
            return @as(usize, self.instance_count) * @sizeOf(instance.Instance);
        }

        /// Rasterizes a small `(tile_w x tile_h)` viewport tile on the CPU into `out_rgba`
        /// so software fallback hosts can render arbitrary 4K/HiDPI viewports in bounded tile memory
        /// (e.g., `256x256x4 = 256 KiB`) instead of allocating a 3.6+ MiB full-screen static buffer.
        pub fn rasterizeTileRgba(
            self: *const Self,
            ga: *const atlas_mod.GlyphAtlas,
            clear_color: theme.Color,
            tile_x: u32,
            tile_y: u32,
            tile_w: u32,
            tile_h: u32,
            out_rgba: []u8,
        ) error{TileBufferTooSmall}!void {
            return self.rasterizeTileRgbaWithAtlases(ga, null, clear_color, tile_x, tile_y, tile_w, tile_h, out_rgba);
        }

        pub fn rasterizeTileRgbaWithAtlases(
            self: *const Self,
            ga: *const atlas_mod.GlyphAtlas,
            ia: ?*const image_atlas_mod.ImageAtlas,
            clear_color: theme.Color,
            tile_x: u32,
            tile_y: u32,
            tile_w: u32,
            tile_h: u32,
            out_rgba: []u8,
        ) error{TileBufferTooSmall}!void {
            if (tile_w == 0 or tile_h == 0) return;
            if (tile_w > cpu_raster.MAX_FB_DIM or tile_h > cpu_raster.MAX_FB_DIM) return error.TileBufferTooSmall;
            const px_count = std.math.mul(usize, @as(usize, tile_w), @as(usize, tile_h)) catch return error.TileBufferTooSmall;
            const needed = std.math.mul(usize, px_count, 4) catch return error.TileBufferTooSmall;
            if (out_rgba.len < needed) return error.TileBufferTooSmall;

            // Translate instances into tile-local coordinates on the stack in chunks of 64.
            var fb = cpu_raster.Framebuffer.init(tile_w, tile_h, out_rgba[0..needed]);
            fb.clear(clear_color);

            const tx_f: f32 = @floatFromInt(tile_x);
            const ty_f: f32 = @floatFromInt(tile_y);
            const tw_f: f32 = @floatFromInt(tile_w);
            const th_f: f32 = @floatFromInt(tile_h);

            var local_batch: [64]instance.Instance = undefined;
            var batch_len: usize = 0;

            for (self.instanceSlice()) |inst| {
                var shifted = cpu_raster.scaleInstanceForFb(&inst, self.scale_factor);
                const k = std.enums.fromInt(instance.Kind, shifted.kind) orelse continue;
                switch (k) {
                    .rect, .glyph, .backdrop_blur, .glow, .image => {
                        shifted.rect[0] -= tx_f;
                        shifted.rect[1] -= ty_f;
                        const pad = shifted.shadow_blur * 2.5 + @max(@abs(shifted.shadow_offset_x), @abs(shifted.shadow_offset_y)) + shifted.border_width + 4.0;
                        if (shifted.rect[0] + shifted.rect[2] + pad < 0.0 or
                            shifted.rect[1] + shifted.rect[3] + pad < 0.0 or
                            shifted.rect[0] - pad > tw_f or
                            shifted.rect[1] - pad > th_f)
                        {
                            continue;
                        }
                    },
                    .segment => {
                        shifted.rect[0] -= tx_f;
                        shifted.rect[1] -= ty_f;
                        shifted.rect[2] -= tx_f;
                        shifted.rect[3] -= ty_f;
                    },
                    .arc => {
                        shifted.rect[0] -= tx_f;
                        shifted.rect[1] -= ty_f;
                    },
                }
                if (shifted.clipEnabled()) {
                    shifted.clip_rect[0] -= tx_f;
                    shifted.clip_rect[1] -= ty_f;
                }
                local_batch[batch_len] = shifted;
                batch_len += 1;
                if (batch_len == local_batch.len) {
                    cpu_raster.rasterizeOverlayWithAtlases(&fb, local_batch[0..batch_len], ga, ia, null);
                    batch_len = 0;
                }
            }
            if (batch_len > 0) {
                cpu_raster.rasterizeOverlayWithAtlases(&fb, local_batch[0..batch_len], ga, ia, null);
            }
        }
    };
}

/// Serializes an `A11ySnapshot` into a screen-reader-navigable hidden HTML ARIA DOM mirror
/// so WebAssembly hosts can sync focus, labels, roles, and bounds into a semantic DOM overlay.
pub fn writeAriaDomMirrorHtml(tree: *const a11y_mod.A11ySnapshot, focused_id: u32, out_buf: []u8) ![]const u8 {
    var fbs = std.Io.Writer.fixed(out_buf);
    try tree.writeAriaDomMirrorHtml(focused_id, &fbs);
    return fbs.buffered();
}

test "wasm_bridge exports compact Instance[] stream, WebGL2/WebGPU shader sources, clipboard/IME/scroll ergonomics, and tiled fallback" {
    const gpa = std.testing.allocator;
    const ga = try gpa.create(atlas_mod.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.reset();

    var bridge: WasmHostBridge(128) = .{};
    bridge.reset(3840, 2160, 2.0);
    bridge.setViewport(ga, 3840, 2160, 2.0);
    try std.testing.expectEqual(@as(f32, 2.0), ga.scale_factor);
    try std.testing.expectEqual(@as(u32, 7680), bridge.physicalWidth());
    try std.testing.expectEqual(@as(u32, 4320), bridge.physicalHeight());

    // Verify WebGL2 & WebGPU shader constants and atlas descriptor.
    try std.testing.expect(std.mem.indexOf(u8, WEBGL2_UBER_VERTEX_GLSL, "#version 300 es") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGL2_UBER_FRAGMENT_GLSL, "u_image_atlas") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGL2_UBER_FRAGMENT_GLSL, "is_grad") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "struct Instance") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "is_grad") != null);
    const ga_desc = describeGlyphAtlas(ga);
    try std.testing.expectEqual(@as(u32, 1024), ga_desc.width);
    try std.testing.expect(ga_desc.generation >= 1);

    // Verify clipboard paste, Ctrl+A selection, clipboard copy, cut, and smooth scroll physics.
    try bridge.onClipboardPaste("Burin 120fps");
    try std.testing.expectEqualStrings("Burin 120fps", bridge.editor.slice());
    try std.testing.expect(bridge.onKeyShortcut(KEY_A, MOD_CTRL));
    var clip_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("Burin 120fps", try bridge.onClipboardCopy(&clip_buf));
    try std.testing.expectEqualStrings("Burin 120fps", try bridge.onClipboardCut(&clip_buf));
    try std.testing.expectEqualStrings("", bridge.editor.slice());
    try bridge.onImeCommit("こんにちは");
    try std.testing.expectEqualStrings("こんにちは", bridge.editor.slice());

    bridge.onWheelSmooth(0.0, 120.0, 1000.0);
    const scroll_y = bridge.tickScroll(1.0 / 120.0, 1000.0);
    try std.testing.expect(scroll_y > 0.0);

    const dark = theme.resolve(true);
    var ui = bridge.beginFrame(dark, ga);
    try ui.card(20, 20, 320, 120, 12, false);
    try ui.button(40, 50, 120, 36, "Deploy", 14, dark.accent, dark.border, dark.text_primary, 8.0, 505);
    bridge.onPointerMove(75.0, 65.0);
    bridge.endFrame(&ui);

    try std.testing.expect(bridge.instanceCount() >= 2);
    try std.testing.expectEqual(@as(usize, bridge.instanceCount()) * 128, bridge.instanceByteLen());
    try std.testing.expectEqual(kit.CursorKind.pointer, bridge.active_cursor);
    try std.testing.expectEqual(@as(u32, 505), bridge.hovered_node_id);
    try std.testing.expectEqual(@as(u32, 505), bridge.onPointerButton(75.0, 65.0, 0, true));

    // At scale_factor = 2.0, logical button (40, 50, 120, 36) maps to physical (80, 100, 240, 72).
    // Render a 64x64 physical tile at (80, 96) using only 16 KiB of pixel memory.
    var tile_rgba: [64 * 64 * 4]u8 = @splat(0);
    try bridge.rasterizeTileRgba(ga, dark.bg, 80, 96, 64, 64, &tile_rgba);
    var non_bg_pixels: u32 = 0;
    const bg_r: u8 = @intFromFloat(@round(dark.bg[0] * 255.0));
    var px: usize = 0;
    while (px < tile_rgba.len) : (px += 4) {
        if (tile_rgba[px] != bg_r) non_bg_pixels += 1;
    }
    try std.testing.expect(non_bg_pixels > 100);
}

test "wasm_bridge rejects non-finite scroll inputs, keeps onKey state-only, supports forward Delete and lossless clipboard, and ships full WGSL stages" {
    const gpa = std.testing.allocator;
    const bridge = try gpa.create(WasmHostBridge(64));
    defer gpa.destroy(bridge);
    bridge.* = .{};
    bridge.setViewport(null, 800, 600, 1.0);

    bridge.onWheelSmooth(0.0, std.math.nan(f32), 100.0);
    bridge.onWheelSmooth(std.math.inf(f32), 10.0, 100.0);
    bridge.onWheelSmooth(0.0, 1e38, 100.0);
    bridge.onWheelSmooth(1e38, -1e38, 1e38);
    _ = bridge.tickScroll(std.math.inf(f32), 100.0);
    _ = bridge.tickScroll(1e20, 100.0);

    try bridge.onClipboardPaste("draft");
    bridge.onKey(KEY_BACKSPACE, true, 0);
    try std.testing.expectEqualStrings("draft", bridge.editor.slice());

    bridge.editor.moveDocHome(false);
    try std.testing.expect(bridge.onKeyShortcut(KEY_DELETE, 0));
    try std.testing.expectEqualStrings("raft", bridge.editor.slice());

    var small: [2]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), (try bridge.onClipboardCut(&small)).len);
    try std.testing.expectEqualStrings("raft", bridge.editor.slice());
    bridge.editor.selectAll();
    try std.testing.expectError(error.BufferTooSmall, bridge.onClipboardCut(&small));
    try std.testing.expectEqualStrings("raft", bridge.editor.slice());

    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "@vertex") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "@fragment") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "KIND_IMAGE: u32 = 6u") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "textureSample(") == null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGPU_UBER_WGSL, "textureSampleLevel(") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGL2_UBER_VERTEX_GLSL, "flat out vec4 v_shadow_rgba;") != null);
    try std.testing.expect(std.mem.indexOf(u8, WEBGL2_UBER_FRAGMENT_GLSL, "flat in vec4 v_shadow_rgba;") != null);
}

test "arc stroke and halo glow pixel parity at (50,32) and (54,32)" {
    var pixels: [64 * 64 * 4]u8 = @splat(0);
    var fb = cpu_raster.Framebuffer.init(64, 64, &pixels);
    const arc_inst = instance.Instance{
        .rect = .{ 32.0, 32.0, 18.0, 4.0 },
        .radii = .{ 0.0, std.math.pi * 2.0, 6.0, 0.0 },
        .fill_rgba = .{ 1.0, 0.0, 0.0, 1.0 },
        .shadow_rgba = .{ 1.0, 0.0, 0.0, 0.45 },
        .kind = @backingInt(instance.Kind.arc),
    };
    cpu_raster.rasterize(&fb, &.{arc_inst}, .{ 0.0, 0.0, 0.0, 1.0 });

    const stroke_off: usize = (32 * 64 + 50) * 4;
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, pixels[stroke_off..][0..4]);

    const halo_off: usize = (32 * 64 + 54) * 4;
    try std.testing.expectEqualSlices(u8, &.{ 39, 0, 0, 255 }, pixels[halo_off..][0..4]);

    const bg_off: usize = (2 * 64 + 2) * 4;
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 255 }, pixels[bg_off..][0..4]);
}
