export const DOM_PATCH_MAGIC = 0xB0D7;
export const PATCH_SIZE = 128;
export const PATCH_FLAG_CHECKED = 1 << 0;
export const PATCH_FLAG_FOCUSABLE = 1 << 1;
export const PATCH_FLAG_FOCUSED = 1 << 2;
export const PATCH_FLAG_RESYNC_BEGIN = 1 << 3;
export const PATCH_FLAG_RESYNC_END = 1 << 4;
export const PATCH_FLAG_TOGGLED = 1 << 5;
export const ETCH_STAGE_ROOT_ID = 0xFFFFFFFE;

export const DEFAULT_DOM_PATCH_LIMITS = Object.freeze({
  maxPatchBytes: 256 * 1024,
  maxPatchOps: 2048,
  maxRetainedNodes: 2048,
  maxRetainedSurfaces: 64,
  maxRetainedIslands: 16,
  maxResyncTrackedIds: 4096,
  maxTreeDepth: 64,
});

export class BurinDomPatchError extends Error {
  constructor(code, message, details = {}) {
    super(message);
    this.name = "BurinDomPatchError";
    this.code = code;
    this.patchIndex = details.patchIndex ?? -1;
    this.nodeId = details.nodeId ?? 0;
    this.parentId = details.parentId ?? 0;
    this.surfaceId = details.surfaceId ?? 0;
    this.limit = details.limit ?? null;
    this.actual = details.actual ?? null;
  }
}

export function normalizeDomPatchLimits(overrides = {}) {
  const src = overrides && typeof overrides === "object" ? overrides : {};
  const pick = (key) => {
    const val = src[key];
    if (typeof val === "number" && Number.isInteger(val) && val > 0) return val;
    return DEFAULT_DOM_PATCH_LIMITS[key];
  };
  return Object.freeze({
    maxPatchBytes: pick("maxPatchBytes"),
    maxPatchOps: pick("maxPatchOps"),
    maxRetainedNodes: pick("maxRetainedNodes"),
    maxRetainedSurfaces: pick("maxRetainedSurfaces"),
    maxRetainedIslands: pick("maxRetainedIslands"),
    maxResyncTrackedIds: pick("maxResyncTrackedIds"),
    maxTreeDepth: pick("maxTreeDepth"),
  });
}

export const OP_SET_TEXT = 1;
export const OP_SET_CHECKED = 2;
export const OP_SET_FOCUS = 3;
export const OP_SET_RECT = 4;
export const OP_INSERT_NODE = 5;
export const OP_REMOVE_NODE = 6;
export const OP_SET_HREF = 7;
export const OP_PUSH_ROUTE = 8;
export const OP_REPLACE_ROUTE = 9;
export const OP_MOUNT_ISLAND = 10;
export const OP_RESYNC = 11;
export const OP_REMOVE_SURFACE = 12;

export const ROLE_TAG = {
  0: "div",      // container
  1: "button",   // button
  2: "button",   // switch_ctrl
  3: "p",        // text
  4: "span",     // badge
  5: "div",      // panel
  6: "h2",       // heading
  7: "nav",      // nav
  8: "a",        // link
  9: "input",    // input
  10: "canvas",  // canvas_island
  11: "div",     // tablist
  12: "button",  // tab
};

export const ROLE_NAME = {
  0: "container",
  1: "button",
  2: "switch_ctrl",
  3: "text",
  4: "badge",
  5: "panel",
  6: "heading",
  7: "nav",
  8: "link",
  9: "input",
  10: "canvas_island",
  11: "tablist",
  12: "tab",
};

const decoder = new TextDecoder("utf-8");

export function isSafeHref(url) {
  if (typeof url !== "string" || url.length === 0) return false;
  for (let i = 0; i < url.length; i++) {
    const c = url.charCodeAt(i);
    if (c <= 0x20 || c >= 0x7f || c === 0x5c || c === 0x3c || c === 0x3e || c === 0x22 || c === 0x27) {
      return false;
    }
  }
  if (url.startsWith("/") && !url.startsWith("//")) return true;
  if (url.startsWith("#")) return true;
  return url.startsWith("https://") || url.startsWith("http://");
}

function makeResyncPatch() {
  return {
    op: OP_RESYNC,
    role: 0,
    nodeId: 0,
    parentId: 0,
    surfaceId: 0,
    rect: [0, 0, 0, 0],
    flags: 0,
    text: "",
  };
}

export function decodePatchBuffer(bytes, limits = null) {
  if (!bytes || bytes.byteLength === 0) return [];
  const lim = limits ? normalizeDomPatchLimits(limits) : DEFAULT_DOM_PATCH_LIMITS;
  if (bytes.byteLength > lim.maxPatchBytes) {
    if (limits && limits.throwOnError) {
      throw new BurinDomPatchError(
        "PATCH_BUFFER_TOO_LARGE",
        `Patch buffer (${bytes.byteLength} bytes) exceeds limit (${lim.maxPatchBytes} bytes)`,
        { limit: lim.maxPatchBytes, actual: bytes.byteLength },
      );
    }
    return [makeResyncPatch()];
  }
  if (bytes.byteLength % PATCH_SIZE !== 0) {
    return [makeResyncPatch()];
  }
  const count = bytes.byteLength / PATCH_SIZE;
  if (count > lim.maxPatchOps) {
    if (limits && limits.throwOnError) {
      throw new BurinDomPatchError(
        "PATCH_OP_LIMIT_EXCEEDED",
        `Patch operation count (${count}) exceeds limit (${lim.maxPatchOps})`,
        { limit: lim.maxPatchOps, actual: count },
      );
    }
    return [makeResyncPatch()];
  }
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const out = [];
  for (let i = 0; i < count; i++) {
    const base = i * PATCH_SIZE;
    const magic = view.getUint16(base + 0, true);
    const op = view.getUint8(base + 2);
    if (magic !== DOM_PATCH_MAGIC || op < OP_SET_TEXT || op > OP_REMOVE_SURFACE) {
      out.push(makeResyncPatch());
      break;
    }
    const role = view.getUint8(base + 3);
    const nodeId = view.getUint32(base + 4, true);
    const parentId = view.getUint32(base + 8, true);
    const surfaceId = view.getUint32(base + 12, true);
    const rect = [
      view.getFloat32(base + 16, true),
      view.getFloat32(base + 20, true),
      view.getFloat32(base + 24, true),
      view.getFloat32(base + 28, true),
    ];
    const flags = view.getUint8(base + 32);
    const rawTextLen = view.getUint8(base + 33);
    if (rawTextLen > 92) {
      out.push(makeResyncPatch());
      break;
    }
    const text = rawTextLen > 0 ? decoder.decode(bytes.subarray(base + 36, base + 36 + rawTextLen)) : "";
    out.push({ op, role, nodeId, parentId, surfaceId, rect, flags, text });
  }
  return out;
}

export const WEBGL2_UBER_VERTEX_GLSL = "#version 300 es\nprecision highp float;\nlayout(location = 0) in vec4 i_rect;\nlayout(location = 1) in vec4 i_radii;\nlayout(location = 2) in vec4 i_fill_rgba;\nlayout(location = 3) in vec4 i_border_rgba;\nlayout(location = 4) in vec4 i_shadow_rgba;\nlayout(location = 5) in vec4 i_clip_rect;\nlayout(location = 6) in vec4 i_params;\nlayout(location = 7) in uvec4 i_meta;\nuniform vec2 u_viewport;\nout vec2 v_logical_pos;\nflat out vec4 v_rect;\nflat out vec4 v_radii;\nflat out vec4 v_fill_rgba;\nflat out vec4 v_border_rgba;\nflat out vec4 v_shadow_rgba;\nflat out vec4 v_clip_rect;\nflat out vec4 v_params;\nflat out uint v_kind;\nflat out uint v_flags;\nvoid main() {\n    int corner = gl_VertexID % 6;\n    vec2 uv = vec2((corner == 1 || corner == 4 || corner == 5) ? 1.0 : 0.0,\n                   (corner == 2 || corner == 3 || corner == 5) ? 1.0 : 0.0);\n    bool grad = (i_meta.y & 2u) != 0u;\n    bool spec = (i_meta.y & 4u) != 0u;\n    float shadow_ox = grad ? 0.0 : i_params.z;\n    float shadow_oy = spec ? 0.0 : i_params.w;\n    float pad = (i_meta.x == 0u) ? (i_params.y * 2.5 + max(abs(shadow_ox), abs(shadow_oy)) + 2.0) : 2.0;\n    vec2 box_min = (i_meta.x == 4u) ? (min(i_rect.xy, i_rect.zw) - vec2(max(0.5, i_params.x * 0.5) + i_params.y + 2.0))\n                 : (i_meta.x == 5u) ? (i_rect.xy - vec2(i_rect.z + max(0.5, i_rect.w * 0.5) + i_radii.z + 2.0))\n                 : (i_meta.x == 8u) ? (min(min(i_rect.xy, i_rect.zw), i_radii.xy) - vec2(max(0.5, i_params.x * 0.5) + 2.0))\n                 : (i_rect.xy - vec2(pad));\n    vec2 box_max = (i_meta.x == 4u) ? (max(i_rect.xy, i_rect.zw) + vec2(max(0.5, i_params.x * 0.5) + i_params.y + 2.0))\n                 : (i_meta.x == 5u) ? (i_rect.xy + vec2(i_rect.z + max(0.5, i_rect.w * 0.5) + i_radii.z + 2.0))\n                 : (i_meta.x == 8u) ? (max(max(i_rect.xy, i_rect.zw), i_radii.xy) + vec2(max(0.5, i_params.x * 0.5) + 2.0))\n                 : (i_rect.xy + i_rect.zw + vec2(pad));\n    if (i_meta.x == 8u && (i_meta.y & 1u) != 0u) {\n        if (i_clip_rect.z <= 0.0 || i_clip_rect.w <= 0.0) {\n            box_max = box_min;\n        } else {\n            vec2 c0 = i_clip_rect.xy;\n            vec2 c1 = c0 + i_clip_rect.zw;\n            box_min = max(box_min, c0);\n            box_max = max(box_min, min(box_max, c1));\n        }\n    }\n    vec2 p = mix(box_min, box_max, uv);\n    vec2 ndc = vec2((p.x / u_viewport.x) * 2.0 - 1.0, 1.0 - (p.y / u_viewport.y) * 2.0);\n    gl_Position = vec4(ndc, 0.0, 1.0);\n    v_logical_pos = p;\n    v_rect = i_rect;\n    v_radii = i_radii;\n    v_fill_rgba = i_fill_rgba;\n    v_border_rgba = i_border_rgba;\n    v_shadow_rgba = i_shadow_rgba;\n    v_clip_rect = i_clip_rect;\n    v_params = i_params;\n    v_kind = i_meta.x;\n    v_flags = i_meta.y;\n}\n";
export const WEBGL2_UBER_FRAGMENT_GLSL = "#version 300 es\nprecision highp float;\nin vec2 v_logical_pos;\nflat in vec4 v_rect;\nflat in vec4 v_radii;\nflat in vec4 v_fill_rgba;\nflat in vec4 v_border_rgba;\nflat in vec4 v_shadow_rgba;\nflat in vec4 v_clip_rect;\nflat in vec4 v_params;\nflat in uint v_kind;\nflat in uint v_flags;\nuniform sampler2D u_glyph_atlas;\nuniform sampler2D u_image_atlas;\nuniform vec2 u_glyph_atlas_size;\nuniform vec2 u_image_atlas_size;\nout vec4 fragColor;\nconst uint KIND_GLYPH = 1u;\nconst uint KIND_BACKDROP = 2u;\nconst uint KIND_GLOW = 3u;\nconst uint KIND_SEGMENT = 4u;\nconst uint KIND_ARC = 5u;\nconst uint KIND_IMAGE = 6u;\nconst uint KIND_SHARD = 8u;\nconst uint FLAG_CLIP_ENABLED = 1u;\nconst uint FLAG_GRADIENT = 2u;\nconst uint FLAG_SPECULAR_RIM = 4u;\nconst uint FLAG_BLEND_MULTIPLY = 32u;\nfloat sdRoundedBox(vec2 p, vec2 b, float r) {\n    vec2 q = abs(p) - b + r;\n    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;\n}\nfloat sdRoundedBox4(vec2 p, vec2 b, vec4 radii) {\n    vec2 rx = (p.x > 0.0) ? radii.yz : radii.xw;\n    float r = (p.y > 0.0) ? rx.y : rx.x;\n    return sdRoundedBox(p, b, r);\n}\nfloat sdTriangle(vec2 p, vec2 p0, vec2 p1, vec2 p2) {\n    vec2 e0 = p1 - p0;\n    vec2 e1 = p2 - p1;\n    vec2 e2 = p0 - p2;\n    vec2 v0 = p - p0;\n    vec2 v1 = p - p1;\n    vec2 v2 = p - p2;\n    vec2 pq0 = v0 - e0 * clamp(dot(v0, e0) / max(dot(e0, e0), 1e-6), 0.0, 1.0);\n    vec2 pq1 = v1 - e1 * clamp(dot(v1, e1) / max(dot(e1, e1), 1e-6), 0.0, 1.0);\n    vec2 pq2 = v2 - e2 * clamp(dot(v2, e2) / max(dot(e2, e2), 1e-6), 0.0, 1.0);\n    float s = ((e0.x * e2.y - e0.y * e2.x) >= 0.0) ? 1.0 : -1.0;\n    vec2 d0 = vec2(dot(pq0, pq0), s * (v0.x * e0.y - v0.y * e0.x));\n    vec2 d1 = vec2(dot(pq1, pq1), s * (v1.x * e1.y - v1.y * e1.x));\n    vec2 d2 = vec2(dot(pq2, pq2), s * (v2.x * e2.y - v2.y * e2.x));\n    vec2 d = min(min(d0, d1), d2);\n    return -sqrt(d.x) * ((d.y >= 0.0) ? 1.0 : -1.0);\n}\nfloat sdSegment(vec2 p, vec2 a, vec2 b) {\n    vec2 pa = p - a, ba = b - a;\n    float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);\n    return length(pa - ba * h);\n}\nvec4 porterDuffOver(vec4 dst, vec4 src, float cov) {\n    float sa = clamp(src.a * cov, 0.0, 1.0);\n    if (sa <= 0.0001) return dst;\n    float inv_sa = 1.0 - sa;\n    float out_a = sa + dst.a * inv_sa;\n    if (out_a <= 0.0001) return vec4(0.0);\n    vec3 out_rgb = (src.rgb * sa + dst.rgb * dst.a * inv_sa) / out_a;\n    return vec4(out_rgb, out_a);\n}\nvoid main() {\n    if ((v_flags & FLAG_CLIP_ENABLED) != 0u) {\n        if (v_clip_rect.z <= 0.0 || v_clip_rect.w <= 0.0 ||\n            v_logical_pos.x < v_clip_rect.x || v_logical_pos.y < v_clip_rect.y ||\n            v_logical_pos.x > v_clip_rect.x + v_clip_rect.z || v_logical_pos.y > v_clip_rect.y + v_clip_rect.w) {\n            discard;\n        }\n    }\n    if (v_kind == KIND_GLYPH) {\n        if (v_rect.z <= 0.0 || v_rect.w <= 0.0) discard;\n        vec2 t = (v_logical_pos - v_rect.xy) / v_rect.zw;\n        if (t.x < 0.0 || t.y < 0.0 || t.x > 1.0 || t.y > 1.0) discard;\n        vec2 uv = mix(v_radii.xy, v_radii.zw, t) / max(u_glyph_atlas_size, vec2(1.0));\n        float cov = texture(u_glyph_atlas, uv).r;\n        fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * cov);\n    } else if (v_kind == KIND_BACKDROP) {\n        if (v_rect.z <= 0.0 || v_rect.w <= 0.0) discard;\n        vec2 half_ext = v_rect.zw * 0.5;\n        vec2 center = v_rect.xy + half_ext;\n        float max_r = min(half_ext.x, half_ext.y);\n        vec4 r4 = clamp(v_radii, vec4(0.0), vec4(max_r));\n        float sd = sdRoundedBox4(v_logical_pos - center, half_ext, r4);\n        float cov = clamp(0.5 - sd, 0.0, 1.0);\n        if (cov <= 0.001) discard;\n        float ty = clamp((v_logical_pos.y - v_rect.y) / max(v_rect.w, 1.0), 0.0, 1.0);\n        vec4 col = mix(v_fill_rgba, vec4(v_fill_rgba.rgb * 0.92 + v_shadow_rgba.rgb * 0.08, v_fill_rgba.a), ty);\n        vec4 out_col = vec4(0.0);\n        if (col.a > 0.001) out_col = porterDuffOver(out_col, col, cov);\n        if (v_params.x > 0.001 && v_border_rgba.a > 0.001) {\n            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);\n            float ring = max(0.0, cov - inner);\n            if (ring > 0.001) out_col = porterDuffOver(out_col, v_border_rgba, ring);\n        }\n        if (out_col.a <= 0.001) discard;\n        fragColor = out_col;\n    } else if (v_kind == KIND_GLOW) {\n        if (v_rect.z <= 0.0 || v_rect.w <= 0.0) discard;\n        vec2 half_ext = v_rect.zw * 0.5;\n        vec2 center = v_rect.xy + half_ext;\n        float d = length((v_logical_pos - center) / max(half_ext, vec2(1e-4)));\n        float t = clamp(1.0 - d, 0.0, 1.0);\n        float falloff = t * t * (3.0 - 2.0 * t);\n        if (falloff <= 0.001) discard;\n        fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * falloff);\n    } else if (v_kind == KIND_SHARD) {\n        vec2 p0 = v_rect.xy;\n        vec2 p1 = v_rect.zw;\n        vec2 p2 = v_radii.xy;\n        vec2 e0 = p1 - p0;\n        vec2 e2 = p0 - p2;\n        if (abs(e0.x * e2.y - e0.y * e2.x) <= 1e-4) discard;\n        float d = sdTriangle(v_logical_pos, p0, p1, p2);\n        vec4 out_col = vec4(0.0);\n        float cov = clamp(0.5 - d, 0.0, 1.0);\n        if (cov > 0.001) out_col = porterDuffOver(out_col, v_fill_rgba, cov);\n        if (v_params.x > 0.05 && v_border_rgba.a > 0.001) {\n            float bcov = clamp(0.5 - (abs(d) - v_params.x * 0.5), 0.0, 1.0);\n            if (bcov > 0.001) out_col = porterDuffOver(out_col, v_border_rgba, bcov);\n        }\n        if (out_col.a <= 0.001) discard;\n        fragColor = out_col;\n    } else if (v_kind == KIND_SEGMENT) {\n        float r = max(0.5, v_params.x * 0.5);\n        float d = sdSegment(v_logical_pos, v_rect.xy, v_rect.zw);\n        vec4 out_col = vec4(0.0);\n        if (v_params.y > 0.1 && v_shadow_rgba.a > 0.001 && d < r + v_params.y) {\n            float gt = clamp(1.0 - (d - r) / v_params.y, 0.0, 1.0);\n            out_col = porterDuffOver(out_col, v_shadow_rgba, gt * gt);\n        }\n        float cov = clamp(0.5 + (r - d), 0.0, 1.0);\n        if (cov > 0.001) out_col = porterDuffOver(out_col, v_fill_rgba, cov);\n        if (out_col.a <= 0.001) discard;\n        fragColor = out_col;\n    } else if (v_kind == KIND_ARC) {\n        float sweep = clamp(v_radii.y, 0.0, 6.2831853);\n        if (v_rect.z <= 0.5 || sweep <= 0.001) discard;\n        vec2 d = v_logical_pos - v_rect.xy;\n        float radius = v_rect.z;\n        float half_t = max(0.5, v_rect.w * 0.5);\n        float rel = mod(atan(d.y, d.x) - v_radii.x, 6.2831853);\n        float arc_d = abs(length(d) - radius);\n        if (rel > sweep) {\n            vec2 c0 = vec2(cos(v_radii.x), sin(v_radii.x)) * radius;\n            float end_a = v_radii.x + sweep;\n            vec2 c1 = vec2(cos(end_a), sin(end_a)) * radius;\n            arc_d = min(length(d - c0), length(d - c1));\n        }\n        vec4 out_col = vec4(0.0);\n        float glow = v_radii.z;\n        if (glow > 0.1 && v_shadow_rgba.a > 0.001 && arc_d < half_t + glow) {\n            float gt = clamp(1.0 - (arc_d - half_t) / glow, 0.0, 1.0);\n            out_col = porterDuffOver(out_col, v_shadow_rgba, gt * gt);\n        }\n        float cov = clamp(0.5 + (half_t - arc_d), 0.0, 1.0);\n        if (cov > 0.001) out_col = porterDuffOver(out_col, v_fill_rgba, cov);\n        if (out_col.a <= 0.001) discard;\n        fragColor = out_col;\n    } else if (v_kind == KIND_IMAGE) {\n        if (v_rect.z <= 0.0 || v_rect.w <= 0.0) discard;\n        // Test unscaled UV order and compare half-spans to half of f32 max to avoid overflow.\n        vec2 half_uv_span = v_radii.zw * 0.5 - v_radii.xy * 0.5;\n        if (!(v_radii.z > v_radii.x && v_radii.w > v_radii.y &&\n              half_uv_span.x <= 1.7014117e38 && half_uv_span.y <= 1.7014117e38)) { discard; }\n        vec2 half_ext = v_rect.zw * 0.5;\n        vec2 center = v_rect.xy + half_ext;\n        float r = clamp(v_params.z, 0.0, min(half_ext.x, half_ext.y));\n        float sd = sdRoundedBox(v_logical_pos - center, half_ext, r);\n        float cov = clamp(0.5 - sd, 0.0, 1.0);\n        if (cov <= 0.001) discard;\n        vec2 t = clamp((v_logical_pos - v_rect.xy) / v_rect.zw, 0.0, 1.0);\n        vec4 taps = (v_flags & 64u) != 0u ? v_shadow_rgba : vec4(0.0);\n        vec2 tap = min(max(t, taps.xy), vec2(1.0) - taps.zw);\n        vec2 uv = mix(v_radii.xy, v_radii.zw, tap) / max(u_image_atlas_size, vec2(1.0));\n        vec4 tex = texture(u_image_atlas, uv) * v_fill_rgba;\n        vec4 out_col = porterDuffOver(vec4(0.0), tex, cov);\n        if (v_params.x > 0.001 && v_border_rgba.a > 0.001) {\n            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);\n            float ring = max(0.0, cov - inner);\n            if (ring > 0.001) out_col = porterDuffOver(out_col, v_border_rgba, ring);\n        }\n        if (out_col.a <= 0.001) discard;\n        if ((v_flags & FLAG_BLEND_MULTIPLY) != 0u) out_col = vec4(out_col.rgb * out_col.a, out_col.a);\n        fragColor = out_col;\n    } else {\n        if (v_rect.z <= 0.0 || v_rect.w <= 0.0) discard;\n        vec2 half_ext = v_rect.zw * 0.5;\n        vec2 center = v_rect.xy + half_ext;\n        float max_r = min(half_ext.x, half_ext.y);\n        vec4 r4 = clamp(v_radii, vec4(0.0), vec4(max_r));\n        bool is_grad = (v_flags & FLAG_GRADIENT) != 0u;\n        bool spec = (v_flags & FLAG_SPECULAR_RIM) != 0u;\n        float shadow_ox = is_grad ? 0.0 : v_params.z;\n        float shadow_oy = spec ? 0.0 : v_params.w;\n        vec4 out_col = vec4(0.0);\n        if (v_shadow_rgba.a > 0.001 && v_params.y > 0.001) {\n            float sd_shadow = sdRoundedBox4(v_logical_pos - (center + vec2(shadow_ox, shadow_oy)), half_ext, r4);\n            float sigma = max(0.5, v_params.y * 0.5);\n            float s_cov = 1.0 - smoothstep(-sigma * 0.5, sigma * 2.0, sd_shadow);\n            if (s_cov > 0.001) out_col = porterDuffOver(out_col, v_shadow_rgba, s_cov);\n        }\n        float sd = sdRoundedBox4(v_logical_pos - center, half_ext, r4);\n        float fill_cov = clamp(0.5 - sd, 0.0, 1.0);\n        float ny = (v_logical_pos.y - v_rect.y) / max(1.0, v_rect.w);\n        if (fill_cov > 0.001) {\n            vec4 col = v_fill_rgba;\n            if (is_grad) {\n                float nx = (v_logical_pos.x - v_rect.x) / max(1.0, v_rect.z);\n                float ang = v_params.z;\n                float gt = clamp((nx - 0.5) * cos(ang) + (ny - 0.5) * sin(ang) + 0.5, 0.0, 1.0);\n                col = mix(v_fill_rgba, v_border_rgba, gt);\n            }\n            if (col.a > 0.001) out_col = porterDuffOver(out_col, col, fill_cov);\n        }\n        if (!is_grad && v_params.x > 0.001 && v_border_rgba.a > 0.001 && fill_cov > 0.001) {\n            float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);\n            float ring = max(0.0, fill_cov - inner);\n            if (ring > 0.001) out_col = porterDuffOver(out_col, v_border_rgba, ring);\n        }\n        if (spec && fill_cov > 0.001) {\n            float inner = clamp(0.5 - (sd + 1.4), 0.0, 1.0);\n            float rim = max(0.0, fill_cov - inner);\n            float top_bias = clamp(1.25 - ny * 1.6, 0.15, 1.0);\n            if (rim > 0.001) out_col = porterDuffOver(out_col, vec4(1.0, 1.0, 1.0, 0.45 * top_bias), rim);\n        }\n        if (out_col.a <= 0.001) discard;\n        fragColor = out_col;\n    }\n}\n";
const DEFAULT_VERT_GLSL = WEBGL2_UBER_VERTEX_GLSL;
const DEFAULT_FRAG_GLSL = WEBGL2_UBER_FRAGMENT_GLSL;

export function readWasmWebGL2Shaders(wasmExports) {
  if (
    !wasmExports ||
    !wasmExports.memory ||
    typeof wasmExports.burin_wasm_webgl2_vert_glsl_ptr !== "function" ||
    typeof wasmExports.burin_wasm_webgl2_vert_glsl_len !== "function" ||
    typeof wasmExports.burin_wasm_webgl2_frag_glsl_ptr !== "function" ||
    typeof wasmExports.burin_wasm_webgl2_frag_glsl_len !== "function"
  ) {
    return {
      vertexGlsl: WEBGL2_UBER_VERTEX_GLSL,
      fragmentGlsl: WEBGL2_UBER_FRAGMENT_GLSL,
    };
  }
  const vPtr = wasmExports.burin_wasm_webgl2_vert_glsl_ptr();
  const vLen = wasmExports.burin_wasm_webgl2_vert_glsl_len();
  const fPtr = wasmExports.burin_wasm_webgl2_frag_glsl_ptr();
  const fLen = wasmExports.burin_wasm_webgl2_frag_glsl_len();
  return {
    vertexGlsl: decoder.decode(new Uint8Array(wasmExports.memory.buffer, vPtr, vLen)),
    fragmentGlsl: decoder.decode(new Uint8Array(wasmExports.memory.buffer, fPtr, fLen)),
  };
}

const DEFAULT_CLEAR_RGBA = [0.07, 0.08, 0.09, 1.0];

function isMultiplyImageBytes(bytes, idx) {
  const off = idx * 128;
  return (
    bytes[off + 112] === 6 &&
    bytes[off + 113] === 0 &&
    bytes[off + 114] === 0 &&
    bytes[off + 115] === 0 &&
    (bytes[off + 116] & 32) !== 0
  );
}

function isMultiplyImageView(view, idx) {
  const off = idx * 128;
  return (
    view.getUint8(off + 112) === 6 &&
    view.getUint8(off + 113) === 0 &&
    view.getUint8(off + 114) === 0 &&
    view.getUint8(off + 115) === 0 &&
    (view.getUint8(off + 116) & 32) !== 0
  );
}

/**
 * Instanced WebGL2 renderer for `<canvas>` islands.
 * By default (`premultipliedFragmentOutput = false`), `drawInstances` blends straight-alpha fragment
 * output (`fragColor = vec4(rgb, a)`) into the `premultipliedAlpha: true` WebGL2 framebuffer using
 * `gl.blendFuncSeparate(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA)`.
 * Pass `{ premultipliedFragmentOutput: true }` when supplying a custom `fragmentGlsl` that already
 * outputs premultiplied RGBA (`fragColor = vec4(rgb * a, a)`) for every instance.
 * Multiply images require premultiplied output. The built-in fragment shader does this
 * selectively. Both draw methods throw before submission for custom straight-alpha
 * shaders (including positional fragment sources) if any image requests multiply.
 */
export class BurinWebGL2Island {
  constructor(canvas, vertexGlsl = DEFAULT_VERT_GLSL, fragmentGlsl = DEFAULT_FRAG_GLSL) {
    const gl = canvas.getContext("webgl2", { alpha: true, antialias: false, premultipliedAlpha: true });
    if (!gl) throw new Error("WebGL2 unavailable");
    this.canvas = canvas;
    this.gl = gl;
    this.premultipliedFragmentOutput = false;
    if (vertexGlsl && typeof vertexGlsl === "object") {
      const resolved = readWasmWebGL2Shaders(vertexGlsl.wasmExports || vertexGlsl);
      this.vertexGlsl = vertexGlsl.vertexGlsl || resolved.vertexGlsl;
      this.fragmentGlsl = vertexGlsl.fragmentGlsl || resolved.fragmentGlsl;
      if (typeof vertexGlsl.premultipliedFragmentOutput === "boolean") {
        this.premultipliedFragmentOutput = vertexGlsl.premultipliedFragmentOutput;
      }
    } else {
      this.vertexGlsl = vertexGlsl;
      this.fragmentGlsl = fragmentGlsl;
    }
    this.contextLost = false;
    this.suspended = false;
    this.destroyed = false;
    this._glResourcesAllocated = false;
    this._loseContextExt = null;
    this._lostViaExtension = false;
    this._lossEventPending = false;
    this._restorePending = false;
    this._restoreQueued = false;
    this._releaseAfterRestore = false;
    this.glyphSize = [1024, 1024];
    this.imageSize = [512, 512];
    this._lastGlyphBytes = null;
    this._lastImageBytes = null;
    this._frameFences = [];
    this._frameRecovery = null;
    this._initGlResources();

    this._onContextLost = (ev) => {
      ev.preventDefault?.();
      this.contextLost = true;
      // WebGL invalidates every sync in the old context.
      this._frameFences.length = 0;
      this._frameRecovery = null;
      this._glResourcesAllocated = false;
      this._lossEventPending = false;
      if (this._restoreQueued && !this.destroyed && !this.suspended && this._loseContextExt && typeof this._loseContextExt.restoreContext === "function") {
        this._restoreQueued = false;
        this._restorePending = true;
        setTimeout(() => {
          if (this.destroyed || this.suspended || !this.gl) {
            this._restorePending = false;
            return;
          }
          if (typeof this.gl.isContextLost === "function" && !this.gl.isContextLost()) {
            this._restorePending = false;
            return;
          }
          this._lostViaExtension = false;
          this._loseContextExt?.restoreContext?.();
        }, 0);
      }
    };
    this._onContextRestored = () => {
      this.contextLost = false;
      this._restorePending = false;
      this._lostViaExtension = false;
      this._lossEventPending = false;
      this._restoreQueued = false;
      if (this.destroyed || !this.gl) return;
      if (this.suspended) {
        if (this._releaseAfterRestore) {
          this._releaseAfterRestore = false;
          const ext = this._loseContextExt || (typeof this.gl.getExtension === "function" ? this.gl.getExtension("WEBGL_lose_context") : null);
          if (ext && typeof ext.loseContext === "function") {
            this._loseContextExt = ext;
            this._lostViaExtension = true;
            this.contextLost = true;
            this._lossEventPending = true;
            ext.loseContext();
          }
        }
        return;
      }
      this._releaseAfterRestore = false;
      this._initGlResources();
      if (this._lastGlyphBytes) {
        this.uploadGlyphAtlasR8(this.glyphSize[0], this.glyphSize[1], this._lastGlyphBytes);
      }
      if (this._lastImageBytes) {
        this.uploadImageAtlasRgba(this.imageSize[0], this.imageSize[1], this._lastImageBytes);
      }
    };
    if (typeof canvas.addEventListener === "function") {
      canvas.addEventListener("webglcontextlost", this._onContextLost);
      canvas.addEventListener("webglcontextrestored", this._onContextRestored);
    }
  }

  _initGlResources() {
    const gl = this.gl;
    this.program = this._compileProgram(gl, this.vertexGlsl, this.fragmentGlsl);
    this._builtinFragment = this.fragmentGlsl === DEFAULT_FRAG_GLSL;
    this.vao = gl.createVertexArray();
    this.instanceBuf = gl.createBuffer();
    this.glyphTex = this._createTexture(gl, gl.TEXTURE0, false);
    this.imageTex = this._createTexture(gl, gl.TEXTURE1, true);
    this.uViewport = gl.getUniformLocation(this.program, "u_viewport");
    this.uGlyphAtlas = gl.getUniformLocation(this.program, "u_glyph_atlas");
    this.uImageAtlas = gl.getUniformLocation(this.program, "u_image_atlas");
    this.uGlyphSize = gl.getUniformLocation(this.program, "u_glyph_atlas_size");
    this.uImageSize = gl.getUniformLocation(this.program, "u_image_atlas_size");

    gl.bindVertexArray(this.vao);
    gl.bindBuffer(gl.ARRAY_BUFFER, this.instanceBuf);
    const stride = 128;
    for (let loc = 0; loc < 7; loc++) {
      gl.enableVertexAttribArray(loc);
      gl.vertexAttribPointer(loc, 4, gl.FLOAT, false, stride, loc * 16);
      gl.vertexAttribDivisor(loc, 1);
    }
    gl.enableVertexAttribArray(7);
    gl.vertexAttribIPointer(7, 4, gl.UNSIGNED_INT, stride, 112);
    gl.vertexAttribDivisor(7, 1);
    gl.bindVertexArray(null);
    this._glResourcesAllocated = true;
  }

  _releaseGlResources() {
    // Suspension can release draw resources without losing the context.
    // Fences (including a missing barrier) still cover submitted commands
    // until they complete, the context is lost, or the island is destroyed.
    if (!this._glResourcesAllocated || this.contextLost || !this.gl) {
      this._glResourcesAllocated = false;
      return;
    }
    const gl = this.gl;
    if (this.glyphTex) gl.deleteTexture(this.glyphTex);
    if (this.imageTex) gl.deleteTexture(this.imageTex);
    if (this.instanceBuf) gl.deleteBuffer(this.instanceBuf);
    if (this.vao) gl.deleteVertexArray(this.vao);
    if (this.program) gl.deleteProgram(this.program);
    this.glyphTex = null;
    this.imageTex = null;
    this.instanceBuf = null;
    this.vao = null;
    this.program = null;
    this._glResourcesAllocated = false;
  }

  suspend(opts = {}) {
    if (this.destroyed) return false;
    const wantRelease = Boolean(opts && opts.releaseContext);
    if (this.suspended) {
      if (wantRelease) {
        const alreadyLost = this.contextLost || this._restorePending || this._lossEventPending ||
          (this.gl && typeof this.gl.isContextLost === "function" && this.gl.isContextLost());
        if (alreadyLost) {
          this._releaseAfterRestore = true;
        } else if (this.gl && typeof this.gl.getExtension === "function") {
          const ext = this._loseContextExt || this.gl.getExtension("WEBGL_lose_context");
          if (ext && typeof ext.loseContext === "function") {
            this._loseContextExt = ext;
            this._lostViaExtension = true;
            this.contextLost = true;
            this._lossEventPending = true;
            this._releaseAfterRestore = false;
            ext.loseContext();
          }
        }
      }
      return true;
    }
    this.suspended = true;
    if (this._restoreQueued) {
      this._restoreQueued = false;
      this._restorePending = false;
    }
    this._releaseGlResources();
    if (wantRelease && this.gl && typeof this.gl.getExtension === "function") {
      const alreadyLost = this.contextLost || this._restorePending || this._lossEventPending ||
        (typeof this.gl.isContextLost === "function" && this.gl.isContextLost());
      if (!alreadyLost) {
        const ext = this._loseContextExt || this.gl.getExtension("WEBGL_lose_context");
        if (ext && typeof ext.loseContext === "function") {
          this._loseContextExt = ext;
          this._lostViaExtension = true;
          this.contextLost = true;
          this._lossEventPending = true;
          this._releaseAfterRestore = false;
          ext.loseContext();
        }
      } else {
        this._releaseAfterRestore = true;
      }
    }
    return true;
  }

  resume() {
    if (this.destroyed || !this.gl) return false;
    if (!this.suspended && this._glResourcesAllocated && !this.contextLost) return true;
    const wasSuspended = this.suspended;
    this.suspended = false;
    this._releaseAfterRestore = false;
    const glCurrentlyLost = typeof this.gl.isContextLost === "function"
      ? this.gl.isContextLost()
      : this.contextLost;
    if (this._lostViaExtension && this._loseContextExt && typeof this._loseContextExt.restoreContext === "function") {
      if (this._lossEventPending) {
        this._restoreQueued = true;
        this._restorePending = true;
      } else if (glCurrentlyLost) {
        this._lostViaExtension = false;
        this._restorePending = true;
        this._loseContextExt.restoreContext();
      } else {
        this._lostViaExtension = false;
      }
    }
    const glLost = this.contextLost || (typeof this.gl.isContextLost === "function" && this.gl.isContextLost());
    if (glLost || this._restorePending || this._restoreQueued) {
      return false;
    }
    if (!this._glResourcesAllocated) {
      try {
        this._initGlResources();
        if (this._lastGlyphBytes) {
          this.uploadGlyphAtlasR8(this.glyphSize[0], this.glyphSize[1], this._lastGlyphBytes);
        }
        if (this._lastImageBytes) {
          this.uploadImageAtlasRgba(this.imageSize[0], this.imageSize[1], this._lastImageBytes);
        }
      } catch (err) {
        this.suspended = wasSuspended;
        throw err;
      }
    }
    return true;
  }

  _compileProgram(gl, vsSrc, fsSrc) {
    const compile = (type, src) => {
      const sh = gl.createShader(type);
      gl.shaderSource(sh, src);
      gl.compileShader(sh);
      if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
        const log = gl.getShaderInfoLog(sh);
        gl.deleteShader(sh);
        throw new Error(`Shader compile error: ${log}`);
      }
      return sh;
    };
    let vs = null;
    let fs = null;
    let prog = null;
    try {
      vs = compile(gl.VERTEX_SHADER, vsSrc);
      fs = compile(gl.FRAGMENT_SHADER, fsSrc);
      prog = gl.createProgram();
      gl.attachShader(prog, vs);
      gl.attachShader(prog, fs);
      gl.linkProgram(prog);
      if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
        const log = gl.getProgramInfoLog(prog);
        gl.deleteProgram(prog);
        prog = null;
        throw new Error(`Program link error: ${log}`);
      }
      return prog;
    } finally {
      if (vs) gl.deleteShader(vs);
      if (fs) gl.deleteShader(fs);
    }
  }

  _createTexture(gl, unit, isRgba) {
    gl.activeTexture(unit);
    const tex = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    if (isRgba) {
      gl.pixelStorei(gl.UNPACK_ALIGNMENT, 4);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([0, 0, 0, 0]));
    } else {
      gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.R8, 1, 1, 0, gl.RED, gl.UNSIGNED_BYTE, new Uint8Array([0]));
    }
    return tex;
  }

  uploadGlyphAtlasR8(width, height, r8Bytes) {
    this.glyphSize = [width, height];
    this._lastGlyphBytes = r8Bytes
      ? (ArrayBuffer.isView(r8Bytes)
          ? new Uint8Array(r8Bytes.buffer, r8Bytes.byteOffset, r8Bytes.byteLength).slice()
          : new Uint8Array(r8Bytes))
      : null;
    if (this.suspended || !this._glResourcesAllocated || this.contextLost || !this.gl || !this._lastGlyphBytes) return;
    const gl = this.gl;
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, this.glyphTex);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.R8, width, height, 0, gl.RED, gl.UNSIGNED_BYTE, this._lastGlyphBytes);
  }

  uploadImageAtlasRgba(width, height, rgbaBytes) {
    this.imageSize = [width, height];
    this._lastImageBytes = rgbaBytes
      ? (ArrayBuffer.isView(rgbaBytes)
          ? new Uint8Array(rgbaBytes.buffer, rgbaBytes.byteOffset, rgbaBytes.byteLength).slice()
          : new Uint8Array(rgbaBytes))
      : null;
    if (this.suspended || !this._glResourcesAllocated || this.contextLost || !this.gl || !this._lastImageBytes) return;
    const gl = this.gl;
    gl.activeTexture(gl.TEXTURE1);
    gl.bindTexture(gl.TEXTURE_2D, this.imageTex);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 4);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, width, height, 0, gl.RGBA, gl.UNSIGNED_BYTE, this._lastImageBytes);
  }

  // Each fence covers every command before it. If the driver fails to
  // create or query one, establish a replacement barrier before drawing
  // again. Never turn a failed poll into unlimited submissions.
  _trackFrame() {
    const gl = this.gl;
    const fence = gl.fenceSync(gl.SYNC_GPU_COMMANDS_COMPLETE, 0);
    if (!fence) this._frameRecovery = "needed";
    else if (this._frameRecovery === "needed") this._frameRecovery = "waiting";
    if (fence) {
      this._frameFences.push(fence);
      gl.flush();
    }
  }

  // Animation callers offer the current frame on every tick. No view into
  // Wasm memory survives this call, even when both slots are busy.
  tryDrawInstances(logicalW, logicalH, instanceBytes, clearRgba) {
    if (!this._drawInstances(logicalW, logicalH, instanceBytes, clearRgba, true)) return false;
    this._trackFrame();
    return true;
  }

  _canSubmitFrame() {
    const gl = this.gl;
    const pending = this._frameFences;
    while (pending.length) {
      const status = gl.clientWaitSync(pending[0], 0, 0);
      if (status === gl.TIMEOUT_EXPIRED) break;
      gl.deleteSync(pending.shift());
      if (status !== gl.ALREADY_SIGNALED && status !== gl.CONDITION_SATISFIED) {
        this._frameRecovery = "needed";
        return false;
      }
    }
    // One replacement sync may cover two unresolved submissions. It cannot
    // be counted as one open slot until its poll establishes completion.
    if (this._frameRecovery === "waiting") {
      if (pending.length) return false;
      this._frameRecovery = null;
    }
    if (this._frameRecovery === "needed") {
      if (!pending.length) this._trackFrame();
      return false;
    }
    return pending.length < 2;
  }

  _bindInstanceAttribOffset(gl, baseIndex) {
    const stride = 128;
    const baseByte = baseIndex * stride;
    for (let loc = 0; loc < 7; loc++) {
      gl.vertexAttribPointer(loc, 4, gl.FLOAT, false, stride, baseByte + loc * 16);
    }
    gl.vertexAttribIPointer(7, 4, gl.UNSIGNED_INT, stride, baseByte + 112);
  }

  drawInstances(logicalW, logicalH, instanceBytes, clearRgba) {
    this._drawInstances(logicalW, logicalH, instanceBytes, clearRgba, false);
  }

  _drawInstances(logicalW, logicalH, instanceBytes, clearRgba = DEFAULT_CLEAR_RGBA, queued) {
    const gl = this.gl;
    if (!gl || this.suspended || !this._glResourcesAllocated || this.contextLost) return false;
    if (typeof gl.isContextLost === "function" && gl.isContextLost()) return false;
    const hasSeparateBlend = typeof gl.blendFuncSeparate === "function";
    const supportsMultiply = hasSeparateBlend && (this._builtinFragment || this.premultipliedFragmentOutput);
    // Keep busy frames cheap unless we must validate before retiring fences.
    if (queued && supportsMultiply && !this._canSubmitFrame()) return false;
    const count = Math.floor(instanceBytes.byteLength / 128);
    const isByteArray = instanceBytes instanceof Uint8Array || instanceBytes instanceof Uint8ClampedArray;
    const isDataView = !isByteArray && instanceBytes instanceof DataView;
    const scanBytes = isByteArray
      ? instanceBytes
      : isDataView
        ? null
        : ArrayBuffer.isView(instanceBytes)
          ? new Uint8Array(instanceBytes.buffer, instanceBytes.byteOffset, count * 128)
          : new Uint8Array(instanceBytes, 0, count * 128);
    let hasMultiply = false;
    for (let i = 0; i < count; i++) {
      if (scanBytes !== null ? isMultiplyImageBytes(scanBytes, i) : isMultiplyImageView(instanceBytes, i)) {
        hasMultiply = true;
        break;
      }
    }
    if (!supportsMultiply) {
      if (hasMultiply) {
        if (!hasSeparateBlend) throw new Error("Multiply images require blendFuncSeparate");
        throw new TypeError("Multiply images require the built-in fragment shader or a premultiplied custom shader with premultipliedFragmentOutput: true");
      }
      if (queued && !this._canSubmitFrame()) return false;
    }

    gl.viewport(0, 0, this.canvas.width, this.canvas.height);
    const ca = clearRgba[3] ?? 1.0;
    gl.clearColor((clearRgba[0] ?? 0.0) * ca, (clearRgba[1] ?? 0.0) * ca, (clearRgba[2] ?? 0.0) * ca, ca);
    gl.clear(gl.COLOR_BUFFER_BIT);
    if (count === 0) return true;

    gl.enable(gl.BLEND);
    const srcRgbFactor = this.premultipliedFragmentOutput ? gl.ONE : gl.SRC_ALPHA;
    if (hasSeparateBlend) {
      gl.blendFuncSeparate(srcRgbFactor, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
    } else {
      gl.blendFunc(srcRgbFactor, gl.ONE_MINUS_SRC_ALPHA);
    }
    gl.useProgram(this.program);
    gl.uniform2f(this.uViewport, logicalW, logicalH);
    gl.uniform1i(this.uGlyphAtlas, 0);
    gl.uniform1i(this.uImageAtlas, 1);
    gl.uniform2f(this.uGlyphSize, this.glyphSize[0], this.glyphSize[1]);
    gl.uniform2f(this.uImageSize, this.imageSize[0], this.imageSize[1]);

    gl.bindVertexArray(this.vao);
    gl.bindBuffer(gl.ARRAY_BUFFER, this.instanceBuf);
    gl.bufferData(gl.ARRAY_BUFFER, instanceBytes, gl.STREAM_DRAW);

    if (!hasMultiply) {
      gl.drawArraysInstanced(gl.TRIANGLES, 0, 6, count);
    } else {
      let i = 0;
      while (i < count) {
        const isMul = scanBytes !== null
          ? isMultiplyImageBytes(scanBytes, i)
          : isMultiplyImageView(instanceBytes, i);
        if (isMul) {
          this._bindInstanceAttribOffset(gl, i);
          // Pass 1: RGB = Cs*as * (Cb*ab) + (Cb*ab)*(1-as), A = ab.
          gl.blendFuncSeparate(gl.DST_COLOR, gl.ONE_MINUS_SRC_ALPHA, gl.ZERO, gl.ONE);
          gl.drawArraysInstanced(gl.TRIANGLES, 0, 6, 1);
          // Pass 2: RGB = Cs*as*(1-ab) + RGB1, A = as + ab*(1-as).
          gl.blendFuncSeparate(gl.ONE_MINUS_DST_ALPHA, gl.ONE, gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
          gl.drawArraysInstanced(gl.TRIANGLES, 0, 6, 1);
          gl.blendFuncSeparate(srcRgbFactor, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
          i += 1;
        } else {
          let j = i + 1;
          while (
            j < count &&
            !(scanBytes !== null
              ? isMultiplyImageBytes(scanBytes, j)
              : isMultiplyImageView(instanceBytes, j))
          ) {
            j += 1;
          }
          this._bindInstanceAttribOffset(gl, i);
          gl.drawArraysInstanced(gl.TRIANGLES, 0, 6, j - i);
          i = j;
        }
      }
      this._bindInstanceAttribOffset(gl, 0);
    }
    gl.bindVertexArray(null);
    return true;
  }

  destroy() {
    if (this.destroyed) return;
    this.destroyed = true;
    if (typeof this.canvas?.removeEventListener === "function") {
      this.canvas.removeEventListener("webglcontextlost", this._onContextLost);
      this.canvas.removeEventListener("webglcontextrestored", this._onContextRestored);
    }
    if (this.gl && !this.contextLost && !this.gl.isContextLost?.()) {
      for (const fence of this._frameFences) this.gl.deleteSync(fence);
    }
    this._frameFences.length = 0;
    this._frameRecovery = null;
    this._releaseGlResources();
    this.suspended = true;
    this.gl = null;
  }
}

export class BurinDomHost {
  constructor({ root, externalRoots = [], callbacks = {}, limits = null }) {
    this.root = root;
    this.externalRoots = Array.isArray(externalRoots) ? externalRoots : [];
    this.callbacks = callbacks;
    this.limits = normalizeDomPatchLimits(limits);
    this.lastError = null;
    this.nodes = new Map();
    this.islands = new Map();
    this.resizeObserver = null;
    this.focusedNodeId = 0;
    this._applyingFocus = false;
    this._resyncActive = false;
    this._resyncSeenNodes = null;
    this._resyncSeenSurfaces = null;
    this._indexExistingDom();
    this._bindEvents();
  }

  _allRoots() {
    return [this.root, ...this.externalRoots].filter(Boolean);
  }

  _shouldApplyInlineBoxSize(roleOrEl) {
    if (typeof roleOrEl === "number") {
      return roleOrEl !== 0 && roleOrEl !== 5 && roleOrEl !== 10;
    }
    if (typeof roleOrEl === "string") {
      return roleOrEl !== "container" && roleOrEl !== "panel" && roleOrEl !== "canvas_island";
    }
    if (roleOrEl && typeof roleOrEl === "object") {
      if (roleOrEl.tagName === "CANVAS" || roleOrEl.hasAttribute?.("data-burin-island-id")) return false;
      const rName = roleOrEl.getAttribute?.("data-role") || "";
      return rName !== "container" && rName !== "panel" && rName !== "canvas_island";
    }
    return true;
  }

  _indexExistingDom() {
    if (typeof this.root?.querySelector === "function") {
      const mainEl = this.root.querySelector("main[data-focused-node]");
      if (mainEl) {
        const fid = Number(mainEl.getAttribute("data-focused-node"));
        if (Number.isFinite(fid) && fid > 0) this.focusedNodeId = fid;
      }
    }
    for (const r of this._allRoots()) {
      if (typeof r.querySelectorAll !== "function") continue;
      const els = r.querySelectorAll("[data-node-id]");
      for (const el of els) {
        const id = Number(el.getAttribute("data-node-id"));
        if (Number.isFinite(id) && id > 0) {
          this.nodes.set(id, el);
          const rectAttr = el.getAttribute?.("data-rect");
          if (rectAttr && el.style && this._shouldApplyInlineBoxSize(el)) {
            const parts = rectAttr.split(",").map(Number);
            if (parts.length === 4 && parts[2] > 0 && parts[3] > 0) {
              el.style.boxSizing = "border-box";
              el.style.width = `${parts[2]}px`;
              el.style.height = `${parts[3]}px`;
            }
          }
          if (el.tagName === "INPUT" || el.getAttribute?.("data-role") === "input") {
            this._ensureInputAccessibleName(el, id);
          }
          if (el.tagName === "CANVAS" || el.hasAttribute("data-burin-island-id")) {
            this._registerIsland(id, el);
          }
        }
      }
    }
  }

  _ensureInputAccessibleName(el, nodeId) {
    if (!el || typeof el.setAttribute !== "function") return;
    el.setAttribute("id", `burin-node-${nodeId}`);
    if (!el.getAttribute("aria-label")) {
      const fallbackName = el.getAttribute("value") || el.value || "filter";
      el.setAttribute("aria-label", fallbackName);
    }
    if (typeof document !== "undefined" && typeof document.getElementById === "function") {
      const extLbl = document.getElementById(`burin-label-${nodeId}`);
      if (extLbl && !el.getAttribute("aria-labelledby")) {
        el.setAttribute("aria-labelledby", `burin-label-${nodeId}`);
      }
    }
  }

  _bindEvents() {
    this._onClick = (ev) => {
      const target = ev.target?.closest?.("[data-node-id]");
      if (!target || !this.root.contains(target)) return;
      const id = Number(target.getAttribute("data-node-id"));
      const href = target.getAttribute("href");
      if (target.tagName === "A" && href && isSafeHref(href) && href.startsWith("/")) {
        if (!ev.metaKey && !ev.ctrlKey && !ev.shiftKey && !ev.altKey) {
          ev.preventDefault();
          this.callbacks.onRouteChange?.(href, id, false);
          return;
        }
      }
      this.callbacks.onClick?.(id, target);
    };

    this._onInput = (ev) => {
      const target = ev.target?.closest?.("[data-node-id]");
      if (!target || !this.root.contains(target)) return;
      const id = Number(target.getAttribute("data-node-id"));
      this.callbacks.onInput?.(id, target.value ?? "");
    };

    this._onKeyDown = (ev) => {
      const target = ev.target?.closest?.("[data-node-id]");
      const id = target && this.root.contains(target) ? Number(target.getAttribute("data-node-id")) : 0;
      this.callbacks.onKeyDown?.(id, ev.key, ev);
    };

    this._onFocusIn = (ev) => {
      if (this._applyingFocus) return;
      const target = ev.target?.closest?.("[data-node-id]");
      if (!target || !this.root.contains(target)) return;
      const id = Number(target.getAttribute("data-node-id"));
      if (Number.isFinite(id) && id > 0) {
        this.focusedNodeId = id;
        this.callbacks.onFocus?.(id, target);
      }
    };

    this._onPopState = (ev) => {
      const stateRoute = typeof ev?.state?.route === "string" ? ev.state.route : null;
      const fullPath = stateRoute || `${window.location.pathname || "/"}${window.location.search || ""}${window.location.hash || ""}`;
      this.callbacks.onRouteChange?.(fullPath, 0, true);
    };

    this.root.addEventListener("click", this._onClick);
    this.root.addEventListener("input", this._onInput);
    this.root.addEventListener("keydown", this._onKeyDown);
    this.root.addEventListener("focusin", this._onFocusIn);
    if (typeof window !== "undefined") {
      window.addEventListener("popstate", this._onPopState);
    }
  }

  _registerIsland(nodeId, canvas) {
    if (this.islands.has(nodeId)) return;
    this.islands.set(nodeId, canvas);
    const syncSize = () => {
      const dpr = Math.max(1, Math.min(4, (typeof window !== "undefined" ? window.devicePixelRatio : 1) || 1));
      const rect = canvas.getBoundingClientRect ? canvas.getBoundingClientRect() : { width: canvas.width || 300, height: canvas.height || 150 };
      const w = Math.max(1, Math.round(rect.width * dpr));
      const h = Math.max(1, Math.round(rect.height * dpr));
      if (canvas.width !== w || canvas.height !== h) {
        canvas.width = w;
        canvas.height = h;
      }
      this.callbacks.onMountIsland?.(nodeId, canvas, rect.width, rect.height, dpr);
    };
    if (typeof ResizeObserver !== "undefined") {
      if (!this.resizeObserver) {
        this.resizeObserver = new ResizeObserver((entries) => {
          for (const entry of entries) {
            const id = Number(entry.target.getAttribute("data-node-id"));
            if (id > 0) {
              const dpr = Math.max(1, Math.min(4, window.devicePixelRatio || 1));
              const r = entry.contentRect;
              const w = Math.max(1, Math.round(r.width * dpr));
              const h = Math.max(1, Math.round(r.height * dpr));
              if (entry.target.width !== w || entry.target.height !== h) {
                entry.target.width = w;
                entry.target.height = h;
              }
              this.callbacks.onMountIsland?.(id, entry.target, r.width, r.height, dpr);
            }
          }
        });
      }
      this.resizeObserver.observe(canvas);
    }
    syncSize();
  }

  reindex() {
    for (const id of this.islands.keys()) {
      this.callbacks.onUnmountIsland?.(id);
    }
    this.resizeObserver?.disconnect();
    this.islands.clear();
    this.nodes.clear();
    this._indexExistingDom();
  }

  _setNodeText(el, text) {
    if (!el.childElementCount) {
      el.textContent = text;
      return;
    }
    const first = el.firstChild;
    if (first && first.nodeType === 3) {
      first.nodeValue = text;
    } else if (typeof document !== "undefined" && typeof document.createTextNode === "function") {
      el.insertBefore(document.createTextNode(text), first || null);
    }
  }

  _cleanupSubtree(rootId, el, keepSeenSet = null) {
    if (typeof el.querySelectorAll === "function") {
      const fallbackRoot =
        (typeof this.root?.querySelector === "function" ? this.root.querySelector("main") : null) ||
        this.root;
      for (const desc of Array.from(el.querySelectorAll("[data-node-id]"))) {
        const did = Number(desc.getAttribute("data-node-id"));
        if (Number.isFinite(did) && did > 0) {
          if (keepSeenSet && keepSeenSet.has(did)) {
            if (fallbackRoot) {
              let anc = desc.parent || desc.parentNode || null;
              let hasKeptAncestor = false;
              while (anc && anc !== el) {
                const aidAttr = anc.getAttribute?.("data-node-id");
                const aid = aidAttr ? Number(aidAttr) : 0;
                if (Number.isFinite(aid) && aid > 0) {
                  hasKeptAncestor = keepSeenSet.has(aid);
                  break;
                }
                anc = anc.parent || anc.parentNode || null;
              }
              if (!hasKeptAncestor) {
                fallbackRoot.appendChild(desc);
              }
            }
            continue;
          }
          if (this.islands.has(did)) {
            this.resizeObserver?.unobserve(desc);
            this.islands.delete(did);
            this.callbacks.onUnmountIsland?.(did);
          }
          this.nodes.delete(did);
          desc.remove?.();
        }
      }
    }
    if (rootId > 0 && (!keepSeenSet || !keepSeenSet.has(rootId))) {
      if (this.islands.has(rootId)) {
        this.resizeObserver?.unobserve(el);
        this.islands.delete(rootId);
        this.callbacks.onUnmountIsland?.(rootId);
      }
      this.nodes.delete(rootId);
    }
  }

  _applyCheckedAttributes(el, role, isChecked) {
    if (!el || typeof el.setAttribute !== "function") return;
    const val = isChecked ? "true" : "false";
    if (role === 1) {
      el.setAttribute("aria-pressed", val);
      el.removeAttribute?.("aria-checked");
      el.removeAttribute?.("aria-selected");
    } else if (role === 2) {
      el.setAttribute("aria-checked", val);
      el.removeAttribute?.("aria-pressed");
      el.removeAttribute?.("aria-selected");
    } else if (role === 12) {
      el.setAttribute("aria-selected", val);
      el.removeAttribute?.("aria-checked");
      el.removeAttribute?.("aria-pressed");
    } else {
      el.removeAttribute?.("aria-checked");
      el.removeAttribute?.("aria-pressed");
      el.removeAttribute?.("aria-selected");
    }
  }

  _configureElementForRole(el, nodeId, role) {
    el.setAttribute("data-node-id", String(nodeId));
    if (ROLE_NAME[role]) el.setAttribute("data-role", ROLE_NAME[role]);
    if (role === 2) el.setAttribute("role", "switch");
    else if (role === 11) el.setAttribute("role", "tablist");
    else if (role === 12) el.setAttribute("role", "tab");
    else if (typeof el.removeAttribute === "function") el.removeAttribute("role");
    if (role === 8) {
      // Snapshots restore bound destinations with OP_SET_HREF after inserting nodes.
      if (this._resyncActive || !el.hasAttribute("href")) el.setAttribute("href", "#");
    } else if (typeof el.removeAttribute === "function") {
      el.removeAttribute("href");
    }
    if (role === 9) {
      el.setAttribute("type", "text");
      this._ensureInputAccessibleName(el, nodeId);
    } else if (typeof el.removeAttribute === "function") {
      el.removeAttribute("type");
    }
    if (role === 10) el.setAttribute("data-burin-island-id", String(nodeId));
    else if (typeof el.removeAttribute === "function") el.removeAttribute("data-burin-island-id");
  }

  _collectSurfaceSections() {
    const sections = [];
    const seen = new Set();
    if (typeof this.root?.querySelectorAll === "function") {
      for (const sec of this.root.querySelectorAll("[data-surface-id]")) {
        if (!seen.has(sec)) {
          seen.add(sec);
          sections.push(sec);
        }
      }
    }
    if (this.root?.children) {
      for (const c of Array.from(this.root.children)) {
        if (c.getAttribute?.("data-surface-id") && !seen.has(c)) {
          seen.add(c);
          sections.push(c);
        }
        if (c.tagName === "MAIN" && c.children) {
          for (const mc of Array.from(c.children)) {
            if (mc.getAttribute?.("data-surface-id") && !seen.has(mc)) {
              seen.add(mc);
              sections.push(mc);
            }
          }
        }
      }
    }
    return sections;
  }

  _findOrCreateSurfaceSection(surfaceId, rootNodeId = 0) {
    if (!(surfaceId > 0)) return null;
    let sec = typeof this.root.querySelector === "function"
      ? this.root.querySelector(`section[data-surface-id="${surfaceId}"]`) || this.root.querySelector(`[data-surface-id="${surfaceId}"]`)
      : null;
    if (!sec && this.root.children) {
      for (const c of Array.from(this.root.children)) {
        if (c.getAttribute?.("data-surface-id") === String(surfaceId)) {
          sec = c;
          break;
        }
        if (c.tagName === "MAIN" && c.children) {
          const found = Array.from(c.children).find((mc) => mc.getAttribute?.("data-surface-id") === String(surfaceId));
          if (found) {
            sec = found;
            break;
          }
        }
      }
    }
    if (!sec && typeof document !== "undefined" && typeof document.createElement === "function") {
      sec = document.createElement("section");
      sec.setAttribute("data-surface-id", String(surfaceId));
      if (rootNodeId > 0) sec.setAttribute("data-root-node-id", String(rootNodeId));
      const mainContainer =
        (typeof this.root.querySelector === "function" ? this.root.querySelector("main") : null) ||
        (this.root.children ? Array.from(this.root.children).find((c) => c.tagName === "MAIN") : null) ||
        this.root;
      mainContainer.appendChild(sec);
    }
    return sec;
  }

  _inferElementRole(el) {
    if (!el) return 0;
    const dataRole = el.getAttribute?.("data-role");
    if (dataRole) {
      for (const [k, v] of Object.entries(ROLE_NAME)) {
        if (v === dataRole) return Number(k);
      }
    }
    if (el.tagName === "INPUT") return 9;
    if (el.tagName === "CANVAS" || el.hasAttribute?.("data-burin-island-id")) return 10;
    if (el.tagName === "A") return 8;
    if (el.tagName === "NAV") return 7;
    if (el.tagName === "H2") return 6;
    if (el.tagName === "SPAN") return 4;
    if (el.tagName === "P") return 3;
    if (el.tagName === "BUTTON") {
      const ariaRole = el.getAttribute?.("role");
      if (ariaRole === "switch") return 2;
      if (ariaRole === "tab") return 12;
      return 1;
    }
    if (el.getAttribute?.("role") === "tablist") return 11;
    return 0;
  }

  _inferElementSurfaceId(el) {
    let cur = el;
    let steps = 0;
    while (cur && steps < 128) {
      const sidAttr = cur.getAttribute?.("data-surface-id");
      if (sidAttr) {
        const sid = Number(sidAttr);
        if (Number.isFinite(sid) && sid > 0) return sid;
      }
      cur = cur.parent || cur.parentNode || null;
      steps += 1;
    }
    return 0;
  }

  _isLeafRole(role) {
    return role === 9 || role === 10;
  }

  _linkShadowChild(shadowChildren, parentId, childId) {
    if (parentId > 0) {
      let set = shadowChildren.get(parentId);
      if (!set) {
        set = new Set();
        shadowChildren.set(parentId, set);
      }
      set.add(childId);
    }
  }

  _unlinkShadowChild(shadowChildren, parentId, childId) {
    if (parentId > 0) {
      const set = shadowChildren.get(parentId);
      if (set) {
        set.delete(childId);
        if (set.size === 0) shadowChildren.delete(parentId);
      }
    }
  }

  _removeShadowSubtree(nodeId, shadowNodes, shadowChildren, shadowIslands, keepSet = null, shadowSeenLiveNodes = null) {
    const queue = [nodeId];
    const visited = new Set();
    while (queue.length > 0) {
      const cur = queue.pop();
      if (visited.has(cur)) continue;
      visited.add(cur);
      const children = shadowChildren.get(cur);
      if (children) {
        for (const cid of Array.from(children)) {
          if (!visited.has(cid)) queue.push(cid);
        }
      }
      const meta = shadowNodes.get(cur);
      if (!keepSet || !keepSet.has(cur)) {
        if (meta && meta.parentId > 0) {
          this._unlinkShadowChild(shadowChildren, meta.parentId, cur);
        }
        shadowChildren.delete(cur);
        shadowNodes.delete(cur);
        shadowIslands.delete(cur);
        shadowSeenLiveNodes?.delete(cur);
      } else if (meta && (meta.parentId === nodeId || !keepSet.has(meta.parentId))) {
        this._unlinkShadowChild(shadowChildren, meta.parentId, cur);
        meta.parentId = 0;
        meta.surfaceId = 0;
        meta.inExternalRoot = false;
        this._updateShadowDescendants(cur, shadowNodes, shadowChildren, 0, false);
      }
    }
  }

  _shadowSubtreeHeight(rootId, shadowChildren, maxDepth) {
    let maxH = 0;
    const stack = [[rootId, 0]];
    const visited = new Set([rootId]);
    while (stack.length > 0) {
      const [cur, h] = stack.pop();
      if (h > maxH) maxH = h;
      if (h > maxDepth) return h;
      const children = shadowChildren.get(cur);
      if (children) {
        for (const cid of children) {
          if (!visited.has(cid)) {
            visited.add(cid);
            stack.push([cid, h + 1]);
          }
        }
      }
    }
    return maxH;
  }

  _updateShadowDescendants(rootId, shadowNodes, shadowChildren, surfaceId, inExternalRoot) {
    const stack = [rootId];
    const visited = new Set([rootId]);
    while (stack.length > 0) {
      const cur = stack.pop();
      const children = shadowChildren.get(cur);
      if (!children) continue;
      for (const cid of children) {
        if (visited.has(cid)) continue;
        visited.add(cid);
        const cMeta = shadowNodes.get(cid);
        if (cMeta) {
          cMeta.surfaceId = surfaceId;
          cMeta.inExternalRoot = inExternalRoot;
          stack.push(cid);
        }
      }
    }
  }

  _validatePatches(patches) {
    const lim = this.limits;
    const shadowNodes = new Map();
    const shadowChildren = new Map();
    for (const [id, el] of this.nodes.entries()) {
      const pEl = el.parent || el.parentNode || null;
      let parentId = 0;
      let anc = pEl;
      let steps = 0;
      while (anc && steps < 256) {
        const pidAttr = anc.getAttribute?.("data-node-id");
        const pid = pidAttr ? Number(pidAttr) : 0;
        if (Number.isFinite(pid) && pid > 0 && this.nodes.has(pid)) {
          parentId = pid;
          break;
        }
        anc = anc.parent || anc.parentNode || null;
        steps += 1;
      }
      const inExternalRoot = this.externalRoots.some(
        (r) => r && (r === pEl || (typeof r.contains === "function" && r.contains(el))),
      );
      shadowNodes.set(id, {
        parentId,
        role: this._inferElementRole(el),
        tagName: el.tagName,
        dataRole: el.getAttribute?.("data-role") || null,
        surfaceId: inExternalRoot ? 0 : this._inferElementSurfaceId(el),
        inExternalRoot,
      });
      this._linkShadowChild(shadowChildren, parentId, id);
    }
    const shadowIslands = new Set(this.islands.keys());
    const shadowSurfaces = new Set();
    for (const sec of this._collectSurfaceSections()) {
      const sid = Number(sec.getAttribute?.("data-surface-id"));
      if (Number.isFinite(sid) && sid > 0) shadowSurfaces.add(sid);
    }

    let shadowResyncActive = this._resyncActive;
    let shadowSeenNodes = this._resyncSeenNodes ? new Set(this._resyncSeenNodes) : null;
    let shadowSeenSurfaces = this._resyncSeenSurfaces ? new Set(this._resyncSeenSurfaces) : null;
    let shadowSeenLiveNodes = shadowSeenNodes
      ? new Set(Array.from(shadowSeenNodes).filter((id) => shadowNodes.has(id)))
      : null;
    let shadowSeenLiveSurfaces = shadowSeenSurfaces
      ? new Set(Array.from(shadowSeenSurfaces).filter((sid) => shadowSurfaces.has(sid)))
      : null;
    let resynced = false;

    for (let i = 0; i < patches.length; i++) {
      const p = patches[i];
      if (p.op === OP_RESYNC) {
        if ((p.flags & PATCH_FLAG_RESYNC_BEGIN) !== 0) {
          shadowResyncActive = true;
          shadowSeenNodes = new Set();
          shadowSeenSurfaces = new Set();
          shadowSeenLiveNodes = new Set();
          shadowSeenLiveSurfaces = new Set();
          resynced = false;
          if (p.surfaceId > 0) {
            shadowSeenSurfaces.add(p.surfaceId);
            if (shadowSurfaces.has(p.surfaceId)) {
              shadowSeenLiveSurfaces.add(p.surfaceId);
              if (shadowSeenLiveSurfaces.size > lim.maxRetainedSurfaces) {
                return {
                  ok: false,
                  error: new BurinDomPatchError(
                    "SURFACE_LIMIT_EXCEEDED",
                    `Retained surface count (${shadowSeenLiveSurfaces.size}) exceeds limit (${lim.maxRetainedSurfaces})`,
                    { patchIndex: i, surfaceId: p.surfaceId, limit: lim.maxRetainedSurfaces, actual: shadowSeenLiveSurfaces.size },
                  ),
                };
              }
            }
          }
          continue;
        }
        if ((p.flags & PATCH_FLAG_RESYNC_END) !== 0) {
          if (shadowResyncActive) {
            for (const id of Array.from(shadowNodes.keys())) {
              if (!shadowSeenNodes.has(id) && shadowNodes.has(id)) {
                this._removeShadowSubtree(id, shadowNodes, shadowChildren, shadowIslands, shadowSeenNodes, shadowSeenLiveNodes);
              }
            }
            for (const sid of Array.from(shadowSurfaces)) {
              if (!shadowSeenSurfaces.has(sid)) {
                for (const [id, meta] of Array.from(shadowNodes.entries())) {
                  if (meta.surfaceId === sid) {
                    if (!shadowSeenNodes.has(id)) {
                      this._removeShadowSubtree(id, shadowNodes, shadowChildren, shadowIslands, shadowSeenNodes, shadowSeenLiveNodes);
                    } else if (meta.parentId === 0) {
                      meta.surfaceId = 0;
                      meta.inExternalRoot = false;
                      this._updateShadowDescendants(id, shadowNodes, shadowChildren, 0, false);
                    }
                  }
                }
                shadowSurfaces.delete(sid);
              }
            }
            shadowResyncActive = false;
            shadowSeenNodes = null;
            shadowSeenSurfaces = null;
            shadowSeenLiveNodes = null;
            shadowSeenLiveSurfaces = null;
          }
          continue;
        }
        resynced = true;
        continue;
      }

      if (resynced && p.op !== OP_PUSH_ROUTE && p.op !== OP_REPLACE_ROUTE) {
        continue;
      }

      if (shadowResyncActive && p.op !== OP_REMOVE_NODE && p.op !== OP_REMOVE_SURFACE) {
        if (p.nodeId > 0 && shadowSeenNodes) {
          shadowSeenNodes.add(p.nodeId);
          if (shadowSeenNodes.size > lim.maxResyncTrackedIds) {
            return {
              ok: false,
              error: new BurinDomPatchError(
                "RESYNC_STATE_LIMIT_EXCEEDED",
                `Resync tracked node count (${shadowSeenNodes.size}) exceeds limit (${lim.maxResyncTrackedIds})`,
                { patchIndex: i, nodeId: p.nodeId, limit: lim.maxResyncTrackedIds, actual: shadowSeenNodes.size },
              ),
            };
          }
          if (shadowNodes.has(p.nodeId) && shadowSeenLiveNodes) {
            shadowSeenLiveNodes.add(p.nodeId);
            if (p.op !== OP_INSERT_NODE && shadowSeenLiveNodes.size > lim.maxRetainedNodes) {
              return {
                ok: false,
                error: new BurinDomPatchError(
                  "NODE_LIMIT_EXCEEDED",
                  `Retained DOM node count (${shadowSeenLiveNodes.size}) exceeds limit (${lim.maxRetainedNodes})`,
                  { patchIndex: i, nodeId: p.nodeId, limit: lim.maxRetainedNodes, actual: shadowSeenLiveNodes.size },
                ),
              };
            }
          }
        }
        if (p.surfaceId > 0 && shadowSeenSurfaces) {
          shadowSeenSurfaces.add(p.surfaceId);
          if (shadowSeenSurfaces.size > lim.maxResyncTrackedIds) {
            return {
              ok: false,
              error: new BurinDomPatchError(
                "RESYNC_STATE_LIMIT_EXCEEDED",
                `Resync tracked surface count (${shadowSeenSurfaces.size}) exceeds limit (${lim.maxResyncTrackedIds})`,
                { patchIndex: i, surfaceId: p.surfaceId, limit: lim.maxResyncTrackedIds, actual: shadowSeenSurfaces.size },
              ),
            };
          }
          if (shadowSurfaces.has(p.surfaceId) && shadowSeenLiveSurfaces) {
            shadowSeenLiveSurfaces.add(p.surfaceId);
            if (shadowSeenLiveSurfaces.size > lim.maxRetainedSurfaces) {
              return {
                ok: false,
                error: new BurinDomPatchError(
                  "SURFACE_LIMIT_EXCEEDED",
                  `Retained surface count (${shadowSeenLiveSurfaces.size}) exceeds limit (${lim.maxRetainedSurfaces})`,
                  { patchIndex: i, nodeId: p.nodeId, surfaceId: p.surfaceId, limit: lim.maxRetainedSurfaces, actual: shadowSeenLiveSurfaces.size },
                ),
              };
            }
          }
        }
      }

      if (p.op === OP_INSERT_NODE) {
        if (!(p.nodeId > 0)) {
          return {
            ok: false,
            error: new BurinDomPatchError(
              "INVALID_NODE_ID",
              `OP_INSERT_NODE requires positive nodeId, got ${p.nodeId}`,
              { patchIndex: i, nodeId: p.nodeId, parentId: p.parentId, surfaceId: p.surfaceId },
            ),
          };
        }
        if (!Object.prototype.hasOwnProperty.call(ROLE_TAG, p.role)) {
          return {
            ok: false,
            error: new BurinDomPatchError(
              "INVALID_ROLE",
              `OP_INSERT_NODE has unsupported role ${p.role}`,
              { patchIndex: i, nodeId: p.nodeId, parentId: p.parentId, surfaceId: p.surfaceId },
            ),
          };
        }
        if (
          !Array.isArray(p.rect) ||
          p.rect.length !== 4 ||
          !Number.isFinite(p.rect[0]) ||
          !Number.isFinite(p.rect[1]) ||
          !Number.isFinite(p.rect[2]) ||
          !Number.isFinite(p.rect[3]) ||
          p.rect[2] < 0 ||
          p.rect[3] < 0
        ) {
          return {
            ok: false,
            error: new BurinDomPatchError(
              "INVALID_RECT",
              `OP_INSERT_NODE has invalid rect geometry for node ${p.nodeId}`,
              { patchIndex: i, nodeId: p.nodeId, parentId: p.parentId, surfaceId: p.surfaceId },
            ),
          };
        }
        if (p.parentId === p.nodeId) {
          return {
            ok: false,
            error: new BurinDomPatchError(
              "INVALID_PARENT_SELF",
              `OP_INSERT_NODE cannot parent node ${p.nodeId} to itself`,
              { patchIndex: i, nodeId: p.nodeId, parentId: p.parentId, surfaceId: p.surfaceId },
            ),
          };
        }

        let effectiveParentId = 0;
        if (p.parentId > 0 && p.parentId !== ETCH_STAGE_ROOT_ID) {
          const parentMeta = shadowNodes.get(p.parentId);
          if (!parentMeta) {
            return {
              ok: false,
              error: new BurinDomPatchError(
                "INVALID_PARENT_MISSING",
                `OP_INSERT_NODE references missing parent ${p.parentId} for node ${p.nodeId}`,
                { patchIndex: i, nodeId: p.nodeId, parentId: p.parentId, surfaceId: p.surfaceId },
              ),
            };
          }
          if (this._isLeafRole(parentMeta.role)) {
            return {
              ok: false,
              error: new BurinDomPatchError(
                "INVALID_PARENT_LEAF",
                `OP_INSERT_NODE cannot attach child ${p.nodeId} to leaf node ${p.parentId} (role=${parentMeta.role})`,
                { patchIndex: i, nodeId: p.nodeId, parentId: p.parentId, surfaceId: p.surfaceId },
              ),
            };
          }
          // Walk ancestors to detect cycles and enforce maxTreeDepth.
          let anc = p.parentId;
          let depth = 1;
          const seenAnc = new Set();
          while (anc > 0) {
            if (anc === p.nodeId) {
              return {
                ok: false,
                error: new BurinDomPatchError(
                  "INVALID_PARENT_CYCLE",
                  `OP_INSERT_NODE would create ancestor cycle parenting ${p.nodeId} under ${p.parentId}`,
                  { patchIndex: i, nodeId: p.nodeId, parentId: p.parentId, surfaceId: p.surfaceId },
                ),
              };
            }
            if (seenAnc.has(anc)) break;
            seenAnc.add(anc);
            const ancMeta = shadowNodes.get(anc);
            if (!ancMeta) break;
            anc = ancMeta.parentId;
            if (anc > 0) depth += 1;
            if (depth > lim.maxTreeDepth) {
              return {
                ok: false,
                error: new BurinDomPatchError(
                  "TREE_DEPTH_EXCEEDED",
                  `DOM tree depth (${depth}) exceeds limit (${lim.maxTreeDepth})`,
                  { patchIndex: i, nodeId: p.nodeId, parentId: p.parentId, limit: lim.maxTreeDepth, actual: depth },
                ),
              };
            }
          }
          const subH = shadowNodes.has(p.nodeId) && !this._isLeafRole(p.role)
            ? this._shadowSubtreeHeight(p.nodeId, shadowChildren, lim.maxTreeDepth)
            : 0;
          if (depth + subH > lim.maxTreeDepth) {
            return {
              ok: false,
              error: new BurinDomPatchError(
                "TREE_DEPTH_EXCEEDED",
                `DOM tree depth (${depth + subH}) exceeds limit (${lim.maxTreeDepth})`,
                { patchIndex: i, nodeId: p.nodeId, parentId: p.parentId, limit: lim.maxTreeDepth, actual: depth + subH },
              ),
            };
          }
          effectiveParentId = p.parentId;
        }

        const existing = shadowNodes.get(p.nodeId);
        const desiredTag = (ROLE_TAG[p.role] || "div").toUpperCase();
        const desiredDataRole = ROLE_NAME[p.role] || null;
        const roleChanged = Boolean(
          existing && (existing.tagName !== desiredTag || existing.dataRole !== desiredDataRole),
        );
        const staysInExternalRoot = Boolean(existing && !roleChanged && existing.inExternalRoot);
        const finalParentId = staysInExternalRoot ? existing.parentId : effectiveParentId;

        if (!staysInExternalRoot && effectiveParentId === 0 && p.surfaceId > 0) {
          const isNewSurface = !shadowSurfaces.has(p.surfaceId);
          const maxSurfInFlight = shadowResyncActive ? lim.maxRetainedSurfaces * 2 : lim.maxRetainedSurfaces;
          const nextSeenLiveSurfaces =
            shadowResyncActive && shadowSeenLiveSurfaces
              ? (shadowSeenLiveSurfaces.has(p.surfaceId) ? shadowSeenLiveSurfaces.size : shadowSeenLiveSurfaces.size + 1)
              : 0;
          const resyncSurfExceeded = shadowResyncActive && nextSeenLiveSurfaces > lim.maxRetainedSurfaces;
          const nextTotalSurfaces = isNewSurface ? shadowSurfaces.size + 1 : shadowSurfaces.size;
          if (resyncSurfExceeded || nextTotalSurfaces > maxSurfInFlight) {
            const actualCount = resyncSurfExceeded ? nextSeenLiveSurfaces : nextTotalSurfaces;
            return {
              ok: false,
              error: new BurinDomPatchError(
                "SURFACE_LIMIT_EXCEEDED",
                `Retained surface count (${actualCount}) exceeds limit (${lim.maxRetainedSurfaces})`,
                { patchIndex: i, nodeId: p.nodeId, surfaceId: p.surfaceId, limit: lim.maxRetainedSurfaces, actual: actualCount },
              ),
            };
          }
          if (isNewSurface) shadowSurfaces.add(p.surfaceId);
          if (shadowResyncActive && shadowSeenLiveSurfaces) shadowSeenLiveSurfaces.add(p.surfaceId);
        }

        if (existing) {
          if (roleChanged) {
            shadowIslands.delete(p.nodeId);
          }
          if (roleChanged && this._isLeafRole(p.role)) {
            const children = shadowChildren.get(p.nodeId);
            if (children) {
              for (const cid of Array.from(children)) {
                this._removeShadowSubtree(cid, shadowNodes, shadowChildren, shadowIslands, null, shadowSeenLiveNodes);
              }
            }
          }
        }

        const maxNodesInFlight = shadowResyncActive ? lim.maxRetainedNodes * 2 : lim.maxRetainedNodes;
        const nextTotalNodes = existing ? shadowNodes.size : shadowNodes.size + 1;
        const nextSeenLiveNodes =
          shadowResyncActive && shadowSeenLiveNodes
            ? (shadowSeenLiveNodes.has(p.nodeId) ? shadowSeenLiveNodes.size : shadowSeenLiveNodes.size + 1)
            : 0;
        const resyncNodesExceeded = shadowResyncActive && nextSeenLiveNodes > lim.maxRetainedNodes;
        if (resyncNodesExceeded || nextTotalNodes > maxNodesInFlight) {
          const actualCount = resyncNodesExceeded ? nextSeenLiveNodes : nextTotalNodes;
          return {
            ok: false,
            error: new BurinDomPatchError(
              "NODE_LIMIT_EXCEEDED",
              `Retained DOM node count (${actualCount}) exceeds limit (${lim.maxRetainedNodes})`,
              { patchIndex: i, nodeId: p.nodeId, parentId: p.parentId, limit: lim.maxRetainedNodes, actual: actualCount },
            ),
          };
        }

        if (p.role === 10 && !shadowIslands.has(p.nodeId)) {
          if (shadowIslands.size + 1 > lim.maxRetainedIslands) {
            return {
              ok: false,
              error: new BurinDomPatchError(
                "ISLAND_LIMIT_EXCEEDED",
                `Retained canvas island count (${shadowIslands.size + 1}) exceeds limit (${lim.maxRetainedIslands})`,
                { patchIndex: i, nodeId: p.nodeId, limit: lim.maxRetainedIslands, actual: shadowIslands.size + 1 },
              ),
            };
          }
          shadowIslands.add(p.nodeId);
        }

        const resolvedInExternalRoot = staysInExternalRoot
          ? true
          : (finalParentId > 0 ? Boolean(shadowNodes.get(finalParentId)?.inExternalRoot) : false);
        const resolvedSurfaceId = resolvedInExternalRoot
          ? 0
          : (finalParentId > 0
            ? (shadowNodes.get(finalParentId)?.surfaceId || 0)
            : (p.surfaceId > 0 ? p.surfaceId : 0));

        if (existing && existing.parentId !== finalParentId) {
          this._unlinkShadowChild(shadowChildren, existing.parentId, p.nodeId);
        }
        if (!existing || existing.parentId !== finalParentId) {
          this._linkShadowChild(shadowChildren, finalParentId, p.nodeId);
        }
        shadowNodes.set(p.nodeId, {
          parentId: finalParentId,
          role: p.role,
          tagName: desiredTag,
          dataRole: desiredDataRole,
          surfaceId: resolvedSurfaceId,
          inExternalRoot: resolvedInExternalRoot,
        });
        if (shadowResyncActive && shadowSeenLiveNodes) {
          shadowSeenLiveNodes.add(p.nodeId);
        }
        if (existing && (existing.surfaceId !== resolvedSurfaceId || existing.inExternalRoot !== resolvedInExternalRoot)) {
          this._updateShadowDescendants(p.nodeId, shadowNodes, shadowChildren, resolvedSurfaceId, resolvedInExternalRoot);
        }
      } else if (p.op === OP_REMOVE_NODE) {
        if (shadowNodes.has(p.nodeId)) {
          this._removeShadowSubtree(p.nodeId, shadowNodes, shadowChildren, shadowIslands, null, shadowSeenLiveNodes);
        }
      } else if (p.op === OP_REMOVE_SURFACE) {
        if (p.surfaceId > 0) {
          for (const [id, meta] of Array.from(shadowNodes.entries())) {
            if (meta.surfaceId === p.surfaceId && !meta.inExternalRoot) {
              this._removeShadowSubtree(id, shadowNodes, shadowChildren, shadowIslands, null, shadowSeenLiveNodes);
            }
          }
          shadowSurfaces.delete(p.surfaceId);
          shadowSeenLiveSurfaces?.delete(p.surfaceId);
        }
        if (p.nodeId > 0 && shadowNodes.has(p.nodeId)) {
          this._removeShadowSubtree(p.nodeId, shadowNodes, shadowChildren, shadowIslands, null, shadowSeenLiveNodes);
        }
      } else if (p.op === OP_SET_RECT) {
        if (
          !Array.isArray(p.rect) ||
          p.rect.length !== 4 ||
          !Number.isFinite(p.rect[0]) ||
          !Number.isFinite(p.rect[1]) ||
          !Number.isFinite(p.rect[2]) ||
          !Number.isFinite(p.rect[3]) ||
          p.rect[2] < 0 ||
          p.rect[3] < 0
        ) {
          return {
            ok: false,
            error: new BurinDomPatchError(
              "INVALID_RECT",
              `OP_SET_RECT has invalid rect geometry for node ${p.nodeId}`,
              { patchIndex: i, nodeId: p.nodeId },
            ),
          };
        }
      } else if (p.op === OP_MOUNT_ISLAND) {
        const targetMeta = shadowNodes.get(p.nodeId);
        if (targetMeta) {
          if (targetMeta.tagName !== "CANVAS") {
            return {
              ok: false,
              error: new BurinDomPatchError(
                "INVALID_ROLE",
                `OP_MOUNT_ISLAND requires a canvas island node, got role ${targetMeta.role} for node ${p.nodeId}`,
                { patchIndex: i, nodeId: p.nodeId },
              ),
            };
          }
          if (!shadowIslands.has(p.nodeId)) {
            if (shadowIslands.size + 1 > lim.maxRetainedIslands) {
              return {
                ok: false,
                error: new BurinDomPatchError(
                  "ISLAND_LIMIT_EXCEEDED",
                  `Retained canvas island count (${shadowIslands.size + 1}) exceeds limit (${lim.maxRetainedIslands})`,
                  { patchIndex: i, nodeId: p.nodeId, limit: lim.maxRetainedIslands, actual: shadowIslands.size + 1 },
                ),
              };
            }
            shadowIslands.add(p.nodeId);
          }
        }
      }
    }

    return { ok: true, patches };
  }

  validatePatchBuffer(bytes) {
    if (!bytes || bytes.byteLength === 0) return { ok: true, patches: [] };
    if (bytes.byteLength > this.limits.maxPatchBytes) {
      return {
        ok: false,
        error: new BurinDomPatchError(
          "PATCH_BUFFER_TOO_LARGE",
          `Patch buffer (${bytes.byteLength} bytes) exceeds limit (${this.limits.maxPatchBytes} bytes)`,
          { limit: this.limits.maxPatchBytes, actual: bytes.byteLength },
        ),
      };
    }
    if (bytes.byteLength % PATCH_SIZE === 0) {
      const count = bytes.byteLength / PATCH_SIZE;
      if (count > this.limits.maxPatchOps) {
        return {
          ok: false,
          error: new BurinDomPatchError(
            "PATCH_OP_LIMIT_EXCEEDED",
            `Patch operation count (${count}) exceeds limit (${this.limits.maxPatchOps})`,
            { limit: this.limits.maxPatchOps, actual: count },
          ),
        };
      }
    }
    const patches = decodePatchBuffer(bytes, this.limits);
    return this._validatePatches(patches);
  }

  applyPatchBuffer(bytes, opts = {}) {
    this.lastError = null;
    if (!bytes || bytes.byteLength === 0) return 0;
    const validation = this.validatePatchBuffer(bytes);
    if (!validation.ok) {
      this.lastError = validation.error;
      this.callbacks.onPatchError?.(validation.error);
      if (opts && opts.throwOnError) {
        throw validation.error;
      }
      return 0;
    }
    const patches = validation.patches;
    let applied = 0;
    let resynced = false;
    for (const p of patches) {
      applied += 1;
      if (p.op === OP_RESYNC) {
        if ((p.flags & PATCH_FLAG_RESYNC_BEGIN) !== 0) {
          this._resyncActive = true;
          this._resyncSeenNodes = new Set();
          this._resyncSeenSurfaces = new Set();
          resynced = false;
          if (p.surfaceId > 0) this._resyncSeenSurfaces.add(p.surfaceId);
          const mainEl = typeof this.root?.querySelector === "function" ? this.root.querySelector("main") : null;
          if (mainEl) {
            if (p.text) mainEl.setAttribute("data-etch-route", p.text);
            if (p.surfaceId > 0) mainEl.setAttribute("data-focused-surface", String(p.surfaceId));
          }
          continue;
        }
        if ((p.flags & PATCH_FLAG_RESYNC_END) !== 0) {
          if (this._resyncActive) {
            for (const [id, el] of Array.from(this.nodes.entries())) {
              if (!this._resyncSeenNodes.has(id) && this.nodes.has(id)) {
                this._cleanupSubtree(id, el, this._resyncSeenNodes);
                el.remove?.();
              }
            }
            if (this._resyncSeenSurfaces) {
              for (const sec of this._collectSurfaceSections()) {
                const sid = Number(sec.getAttribute?.("data-surface-id"));
                if (Number.isFinite(sid) && sid > 0 && !this._resyncSeenSurfaces.has(sid)) {
                  this._cleanupSubtree(0, sec, this._resyncSeenNodes);
                  sec.remove?.();
                }
              }
            }
            this._resyncActive = false;
            this._resyncSeenNodes = null;
            this._resyncSeenSurfaces = null;
          }
          this.callbacks.onResync?.({ binary: true });
          continue;
        }
        resynced = true;
        this.callbacks.onResync?.({ binary: false });
        continue;
      }
      if (resynced && p.op !== OP_PUSH_ROUTE && p.op !== OP_REPLACE_ROUTE) {
        continue;
      }
      if (this._resyncActive && p.op !== OP_REMOVE_NODE && p.op !== OP_REMOVE_SURFACE) {
        if (p.nodeId > 0 && this._resyncSeenNodes) this._resyncSeenNodes.add(p.nodeId);
        if (p.surfaceId > 0 && this._resyncSeenSurfaces) this._resyncSeenSurfaces.add(p.surfaceId);
      }
      this._applyOne(p, opts);
    }
    return applied;
  }

  _applyOne({ op, role, nodeId, parentId, surfaceId, rect, flags, text }, opts = {}) {
    switch (op) {
      case OP_INSERT_NODE: {
        let el = this.nodes.get(nodeId);
        const effectiveParentId = parentId === ETCH_STAGE_ROOT_ID ? 0 : parentId;
        const desiredTag = (ROLE_TAG[role] || "div").toUpperCase();
        const roleChanged = Boolean(el && (el.tagName !== desiredTag || el.getAttribute("data-role") !== (ROLE_NAME[role] || null)));
        const curParent = el ? (el.parent || el.parentNode) : null;
        const inExternalRoot = Boolean(
          el &&
          this.externalRoots.some((r) => r && (r === curParent || (typeof r.contains === "function" && r.contains(el)))),
        );
        const staysInExternalRoot = Boolean(el && !roleChanged && inExternalRoot);
        const targetParent = staysInExternalRoot
          ? curParent
          : ((effectiveParentId > 0 ? this.nodes.get(effectiveParentId) : null) ||
            (surfaceId > 0 ? this._findOrCreateSurfaceSection(surfaceId, effectiveParentId === 0 ? nodeId : 0) : null) ||
            (typeof this.root.querySelector === "function" ? this.root.querySelector("main") : null) ||
            this.root);
        if (el && roleChanged) {
          if (this.islands.has(nodeId)) {
            this.resizeObserver?.unobserve(el);
            this.islands.delete(nodeId);
            this.callbacks.onUnmountIsland?.(nodeId);
          }
          const replacement = document.createElement(ROLE_TAG[role] || "div");
          this._configureElementForRole(replacement, nodeId, role);
          const prevChildren = el.children ? Array.from(el.children) : [];
          if (role !== 9 && role !== 10) {
            for (const child of prevChildren) {
              if (child && child.nodeType === 1) replacement.appendChild(child);
            }
          } else {
            for (const child of prevChildren) {
              if (!child || child.nodeType !== 1) continue;
              const cid = Number(child.getAttribute?.("data-node-id"));
              this._cleanupSubtree(Number.isFinite(cid) && cid > 0 ? cid : 0, child);
            }
          }
          const parent = curParent || targetParent;
          if (typeof el.replaceWith === "function") {
            el.replaceWith(replacement);
          } else if (parent) {
            if (typeof parent.insertBefore === "function") parent.insertBefore(replacement, el);
            el.remove?.();
          }
          if (
            ((effectiveParentId > 0 && this.nodes.has(effectiveParentId)) || effectiveParentId === 0) &&
            (replacement.parent || replacement.parentNode) !== targetParent &&
            !(typeof replacement.contains === "function" && replacement.contains(targetParent))
          ) {
            targetParent.appendChild(replacement);
          }
          el = replacement;
          this.nodes.set(nodeId, el);
        } else if (!el) {
          el = document.createElement(ROLE_TAG[role] || "div");
          this._configureElementForRole(el, nodeId, role);
          targetParent.appendChild(el);
          this.nodes.set(nodeId, el);
        } else {
          this._configureElementForRole(el, nodeId, role);
          if (
            !staysInExternalRoot &&
            curParent &&
            curParent !== targetParent &&
            ((effectiveParentId > 0 && this.nodes.has(effectiveParentId)) || effectiveParentId === 0) &&
            !(typeof el.contains === "function" && el.contains(targetParent))
          ) {
            targetParent.appendChild(el);
          }
        }
        if (role === 9) {
          if (el.value !== text) el.value = text;
          this._ensureInputAccessibleName(el, nodeId);
        } else if (role === 11) {
          if (text) el.setAttribute("aria-label", text);
          else el.removeAttribute?.("aria-label");
          this._setNodeText(el, "");
        } else if (role !== 10) {
          this._setNodeText(el, text);
        }
        if (role === 1) {
          if ((flags & PATCH_FLAG_CHECKED) !== 0) {
            this._applyCheckedAttributes(el, role, true);
          } else if ((flags & PATCH_FLAG_TOGGLED) !== 0 || (!this._resyncActive && typeof el.hasAttribute === "function" && el.hasAttribute("aria-pressed"))) {
            this._applyCheckedAttributes(el, role, false);
          } else {
            this._applyCheckedAttributes(el, 0, false);
          }
        } else {
          this._applyCheckedAttributes(el, role, (flags & PATCH_FLAG_CHECKED) !== 0);
        }
        if (rect[2] > 0 && rect[3] > 0) {
          el.setAttribute("data-rect", `${rect[0].toFixed(1)},${rect[1].toFixed(1)},${rect[2].toFixed(1)},${rect[3].toFixed(1)}`);
          if (el.style && this._shouldApplyInlineBoxSize(role)) {
            el.style.boxSizing = "border-box";
            el.style.width = `${rect[2]}px`;
            el.style.height = `${rect[3]}px`;
          }
        }
        if (role === 10) this._registerIsland(nodeId, el);
        break;
      }
      case OP_REMOVE_NODE: {
        const el = this.nodes.get(nodeId);
        if (el) {
          this._cleanupSubtree(nodeId, el);
          el.remove();
        }
        break;
      }
      case OP_SET_TEXT: {
        const el = this.nodes.get(nodeId);
        if (el) {
          if (el.tagName === "INPUT") {
            if (el.value !== text) el.value = text;
          } else if (el.getAttribute?.("role") === "tablist" || el.getAttribute?.("data-role") === "tablist") {
            if (text) el.setAttribute("aria-label", text);
            else el.removeAttribute?.("aria-label");
          } else {
            this._setNodeText(el, text);
          }
        }
        break;
      }
      case OP_SET_CHECKED: {
        const el = this.nodes.get(nodeId);
        if (el) {
          let resolvedRole = role;
          if (!resolvedRole) {
            const rAttr = el.getAttribute?.("data-role");
            const ariaRole = el.getAttribute?.("role");
            if (ariaRole === "switch" || rAttr === "switch" || rAttr === "switch_ctrl") resolvedRole = 2;
            else if (ariaRole === "tab" || rAttr === "tab") resolvedRole = 12;
            else if (rAttr === "button" || el.tagName === "BUTTON") resolvedRole = 1;
          }
          this._applyCheckedAttributes(el, resolvedRole, (flags & PATCH_FLAG_CHECKED) !== 0);
        }
        break;
      }
      case OP_SET_FOCUS: {
        this._applyingFocus = true;
        try {
          if (nodeId === 0) {
            const prevEl = this.focusedNodeId ? this.nodes.get(this.focusedNodeId) : null;
            prevEl?.blur?.();
            if (typeof document !== "undefined" && document.activeElement && (typeof this.root.contains !== "function" || this.root.contains(document.activeElement))) {
              document.activeElement.blur?.();
            }
            this.focusedNodeId = 0;
          } else {
            const el = this.nodes.get(nodeId);
            this.focusedNodeId = nodeId;
            if (el && (typeof document === "undefined" || document.activeElement !== el)) {
              el.focus?.({ preventScroll: false });
            }
          }
        } finally {
          this._applyingFocus = false;
        }
        break;
      }
      case OP_SET_RECT: {
        const el = this.nodes.get(nodeId);
        if (el) {
          el.setAttribute("data-rect", `${rect[0].toFixed(1)},${rect[1].toFixed(1)},${rect[2].toFixed(1)},${rect[3].toFixed(1)}`);
          if (el.style && rect[2] > 0 && rect[3] > 0 && this._shouldApplyInlineBoxSize(el)) {
            el.style.boxSizing = "border-box";
            el.style.width = `${rect[2]}px`;
            el.style.height = `${rect[3]}px`;
          }
        }
        break;
      }
      case OP_SET_HREF: {
        const el = this.nodes.get(nodeId);
        if (el && isSafeHref(text)) {
          el.setAttribute("href", text);
        }
        break;
      }
      case OP_PUSH_ROUTE: {
        if (!opts.suppressRouteHistory && typeof window !== "undefined" && isSafeHref(text) && text.startsWith("/")) {
          const cur = `${window.location.pathname || "/"}${window.location.search || ""}${window.location.hash || ""}`;
          if (cur !== text) {
            try {
              window.history.pushState({ burin: true, route: text }, "", text);
            } catch (_) {}
          }
        }
        break;
      }
      case OP_REPLACE_ROUTE: {
        if (!opts.suppressRouteHistory && typeof window !== "undefined" && isSafeHref(text) && text.startsWith("/")) {
          const cur = `${window.location.pathname || "/"}${window.location.search || ""}${window.location.hash || ""}`;
          if (cur !== text) {
            try {
              window.history.replaceState({ burin: true, route: text }, "", text);
            } catch (_) {}
          }
        }
        break;
      }
      case OP_MOUNT_ISLAND: {
        const el = this.nodes.get(nodeId);
        if (el && el.tagName === "CANVAS") this._registerIsland(nodeId, el);
        break;
      }
      case OP_RESYNC: {
        this.callbacks.onResync?.();
        break;
      }
      case OP_REMOVE_SURFACE: {
        let sec = typeof this.root.querySelector === "function"
          ? this.root.querySelector(`[data-surface-id="${surfaceId}"]`)
          : null;
        if (!sec && this.root.children) {
          for (const c of Array.from(this.root.children)) {
            if (c.getAttribute?.("data-surface-id") === String(surfaceId)) {
              sec = c;
              break;
            }
            if (c.tagName === "MAIN" && c.children) {
              const found = Array.from(c.children).find((mc) => mc.getAttribute?.("data-surface-id") === String(surfaceId));
              if (found) {
                sec = found;
                break;
              }
            }
          }
        }
        if (sec) {
          this._cleanupSubtree(0, sec);
          sec.remove();
        }
        if (nodeId > 0 && this.nodes.has(nodeId)) {
          const rootEl = this.nodes.get(nodeId);
          this._cleanupSubtree(nodeId, rootEl);
          rootEl?.remove?.();
        }
        break;
      }
    }
  }

  destroy() {
    this.root.removeEventListener("click", this._onClick);
    this.root.removeEventListener("input", this._onInput);
    this.root.removeEventListener("keydown", this._onKeyDown);
    this.root.removeEventListener("focusin", this._onFocusIn);
    if (typeof window !== "undefined") {
      window.removeEventListener("popstate", this._onPopState);
    }
    for (const id of this.islands.keys()) {
      this.callbacks.onUnmountIsland?.(id);
    }
    this.resizeObserver?.disconnect();
    this.islands.clear();
    this.nodes.clear();
  }
}

export const GLB_MAGIC = 0x46546C67; // "glTF"
export const GLB_VERSION_2 = 2;
export const GLB_CHUNK_JSON = 0x4E4F534A; // "JSON"
export const GLB_CHUNK_BIN = 0x004E4942; // "BIN\0"

export const DEFAULT_GLB_LIMITS = Object.freeze({
  maxBytes: 64 * 1024 * 1024,
  maxVertices: 2000000,
  maxJsonBytes: 4 * 1024 * 1024,
  maxChunks: 64,
  maxJsonDepth: 32,
  maxJsonNodes: 65536,
  maxBuffers: 64,
  maxBufferViews: 1024,
  maxAccessors: 4096,
  maxMeshes: 1024,
  maxPrimitives: 4096,
  maxNodes: 4096,
  maxMaterials: 1024,
  maxAnimations: 512,
});

export function normalizeGlbLimits(overrides = {}) {
  const src = overrides && typeof overrides === "object" ? overrides : {};
  const pickPosInt = (key) => {
    const v = src[key];
    return Number.isInteger(v) && v > 0 ? v : DEFAULT_GLB_LIMITS[key];
  };
  const pickPosNum = (key) => {
    const v = src[key];
    return Number.isFinite(v) && v > 0 ? v : DEFAULT_GLB_LIMITS[key];
  };
  return Object.freeze({
    maxBytes: pickPosNum("maxBytes"),
    maxVertices: pickPosNum("maxVertices"),
    maxJsonBytes: pickPosInt("maxJsonBytes"),
    maxChunks: pickPosInt("maxChunks"),
    maxJsonDepth: pickPosInt("maxJsonDepth"),
    maxJsonNodes: pickPosInt("maxJsonNodes"),
    maxBuffers: pickPosInt("maxBuffers"),
    maxBufferViews: pickPosInt("maxBufferViews"),
    maxAccessors: pickPosInt("maxAccessors"),
    maxMeshes: pickPosInt("maxMeshes"),
    maxPrimitives: pickPosInt("maxPrimitives"),
    maxNodes: pickPosInt("maxNodes"),
    maxMaterials: pickPosInt("maxMaterials"),
    maxAnimations: pickPosInt("maxAnimations"),
  });
}

function validateGlbJsonComplexity(root, maxDepth, maxNodes) {
  const stack = [{ value: root, depth: 1 }];
  let visited = 0;
  while (stack.length > 0) {
    const { value, depth } = stack.pop();
    if (depth > maxDepth) {
      throw new Error("ERR_GLB_METADATA_DEPTH_EXCEEDED");
    }
    visited += 1;
    if (visited > maxNodes) {
      throw new Error("ERR_GLB_METADATA_COMPLEXITY_EXCEEDED");
    }
    if (Array.isArray(value)) {
      if (visited + stack.length + value.length > maxNodes) {
        throw new Error("ERR_GLB_METADATA_COMPLEXITY_EXCEEDED");
      }
      for (let i = 0; i < value.length; i++) {
        const child = value[i];
        if (child !== null && typeof child === "object") {
          stack.push({ value: child, depth: depth + 1 });
        } else {
          visited += 1;
          if (visited > maxNodes) {
            throw new Error("ERR_GLB_METADATA_COMPLEXITY_EXCEEDED");
          }
        }
      }
    } else if (value !== null && typeof value === "object") {
      const keys = Object.keys(value);
      if (visited + stack.length + keys.length > maxNodes) {
        throw new Error("ERR_GLB_METADATA_COMPLEXITY_EXCEEDED");
      }
      for (let i = 0; i < keys.length; i++) {
        const child = value[keys[i]];
        if (child !== null && typeof child === "object") {
          stack.push({ value: child, depth: depth + 1 });
        } else {
          visited += 1;
          if (visited > maxNodes) {
            throw new Error("ERR_GLB_METADATA_COMPLEXITY_EXCEEDED");
          }
        }
      }
    }
  }
}

const GLB_COMPONENT_BYTES = Object.assign(Object.create(null), {
  5120: 1, // BYTE
  5121: 1, // UNSIGNED_BYTE
  5122: 2, // SHORT
  5123: 2, // UNSIGNED_SHORT
  5125: 4, // UNSIGNED_INT
  5126: 4, // FLOAT
});

const GLB_TYPE_COMPONENTS = Object.assign(Object.create(null), {
  SCALAR: 1,
  VEC2: 2,
  VEC3: 3,
  VEC4: 4,
  MAT2: 4,
  MAT3: 9,
  MAT4: 16,
});

/**
 * Validates and parses a binary glTF 2.0 (`.glb`) container without `eval` or unbounded allocations.
 * Enforces header magic (`0x46546C67`), version (`2`), chunk alignment, optional extension chunks,
 * `bufferView` / `accessor` byte bounds, mesh primitive references, and maximum vertex/byte budgets.
 */
export function parseGlbContainer(input, options = {}) {
  const limits = normalizeGlbLimits(options);
  const maxBytes = limits.maxBytes;
  const maxVertices = limits.maxVertices;

  let bytes = null;
  if (input instanceof Uint8Array) {
    bytes = input;
  } else if (input instanceof ArrayBuffer) {
    bytes = new Uint8Array(input);
  } else if (ArrayBuffer.isView(input)) {
    bytes = new Uint8Array(input.buffer, input.byteOffset, input.byteLength);
  } else {
    throw new Error("ERR_GLB_INVALID_INPUT");
  }

  if (bytes.byteLength < 20) {
    throw new Error("ERR_GLB_TOO_SHORT");
  }
  if (bytes.byteLength > maxBytes) {
    throw new Error("ERR_GLB_SIZE_LIMIT_EXCEEDED");
  }

  const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const magic = dv.getUint32(0, true);
  if (magic !== GLB_MAGIC) {
    throw new Error("ERR_GLB_BAD_MAGIC");
  }
  const version = dv.getUint32(4, true);
  if (version !== GLB_VERSION_2) {
    throw new Error("ERR_GLB_UNSUPPORTED_VERSION");
  }
  const totalLength = dv.getUint32(8, true);
  if (totalLength !== bytes.byteLength) {
    throw new Error("ERR_GLB_LENGTH_MISMATCH");
  }

  // Chunk 0 must be JSON
  const c0Len = dv.getUint32(12, true);
  const c0Type = dv.getUint32(16, true);
  if (c0Type !== GLB_CHUNK_JSON || (c0Len & 3) !== 0 || 20 + c0Len > totalLength) {
    throw new Error("ERR_GLB_INVALID_JSON_CHUNK");
  }
  if (c0Len > limits.maxJsonBytes) {
    throw new Error("ERR_GLB_JSON_TOO_LARGE");
  }
  const jsonBytes = bytes.subarray(20, 20 + c0Len);
  let json = null;
  try {
    const jsonText = new TextDecoder("utf-8", { fatal: true }).decode(jsonBytes);
    json = JSON.parse(jsonText);
  } catch (_) {
    throw new Error("ERR_GLB_MALFORMED_JSON");
  }
  if (!json || typeof json !== "object" || Array.isArray(json) || !json.asset || json.asset.version !== "2.0") {
    throw new Error("ERR_GLB_INVALID_ASSET_HEADER");
  }
  validateGlbJsonComplexity(json, limits.maxJsonDepth, limits.maxJsonNodes);

  // Remaining chunks: optional BIN chunk (must be chunk 1 if present per glTF 2.0) + skip unknown extension chunks.
  let binChunk = new Uint8Array(0);
  let hasBinChunk = false;
  let offset = 20 + c0Len;
  let chunkIndex = 1;
  while (offset < totalLength) {
    if (chunkIndex >= limits.maxChunks) {
      throw new Error("ERR_GLB_CHUNK_LIMIT_EXCEEDED");
    }
    if (offset + 8 > totalLength) {
      throw new Error("ERR_GLB_TRUNCATED_CHUNK_HEADER");
    }
    const cLen = dv.getUint32(offset, true);
    const cType = dv.getUint32(offset + 4, true);
    if ((cLen & 3) !== 0 || offset + 8 + cLen > totalLength) {
      throw new Error("ERR_GLB_INVALID_CHUNK_BOUNDS");
    }
    if (cType === GLB_CHUNK_BIN) {
      if (chunkIndex !== 1 || hasBinChunk) {
        throw new Error("ERR_GLB_INVALID_BIN_CHUNK");
      }
      binChunk = bytes.subarray(offset + 8, offset + 8 + cLen);
      hasBinChunk = true;
    }
    offset += 8 + cLen;
    chunkIndex += 1;
  }

  const buffers = Array.isArray(json.buffers) ? json.buffers : [];
  if (json.buffers !== undefined && !Array.isArray(json.buffers)) {
    throw new Error("ERR_GLB_INVALID_BUFFERS");
  }
  if (buffers.length > limits.maxBuffers) {
    throw new Error("ERR_GLB_METADATA_LIMIT_EXCEEDED");
  }
  for (let i = 0; i < buffers.length; i++) {
    const buf = buffers[i];
    if (!buf || typeof buf !== "object" || !Number.isInteger(buf.byteLength) || buf.byteLength < 0) {
      throw new Error("ERR_GLB_INVALID_BUFFER");
    }
    if (buf.uri !== undefined) {
      if (typeof buf.uri !== "string" || buf.uri.length === 0) {
        throw new Error("ERR_GLB_INVALID_BUFFER");
      }
    } else {
      if (i !== 0) {
        throw new Error("ERR_GLB_INVALID_BUFFER");
      }
      if (buf.byteLength > binChunk.byteLength) {
        throw new Error("ERR_GLB_BUFFER_OUT_OF_BOUNDS");
      }
    }
  }

  const bufferViews = Array.isArray(json.bufferViews) ? json.bufferViews : [];
  if (json.bufferViews !== undefined && !Array.isArray(json.bufferViews)) {
    throw new Error("ERR_GLB_INVALID_BUFFERVIEW");
  }
  if (bufferViews.length > limits.maxBufferViews) {
    throw new Error("ERR_GLB_METADATA_LIMIT_EXCEEDED");
  }
  for (let i = 0; i < bufferViews.length; i++) {
    const bv = bufferViews[i];
    if (!bv || typeof bv !== "object") throw new Error("ERR_GLB_INVALID_BUFFERVIEW");
    if (!Number.isInteger(bv.buffer) || bv.buffer < 0 || bv.buffer >= buffers.length) {
      throw new Error("ERR_GLB_INVALID_BUFFER_INDEX");
    }
    let byteOffset = 0;
    if (bv.byteOffset !== undefined) {
      if (!Number.isInteger(bv.byteOffset) || bv.byteOffset < 0) {
        throw new Error("ERR_GLB_INVALID_BUFFERVIEW_OFFSET");
      }
      byteOffset = bv.byteOffset;
    }
    if (!Number.isInteger(bv.byteLength) || bv.byteLength < 0) {
      throw new Error("ERR_GLB_INVALID_BUFFERVIEW");
    }
    if (bv.byteStride !== undefined) {
      if (!Number.isInteger(bv.byteStride) || bv.byteStride < 4 || bv.byteStride > 252 || (bv.byteStride & 3) !== 0) {
        throw new Error("ERR_GLB_INVALID_BYTESTRIDE");
      }
    }
    const bufIdx = bv.buffer;
    const backingLen = bufIdx === 0 && buffers[0].uri === undefined
      ? Math.min(buffers[0].byteLength, binChunk.byteLength)
      : buffers[bufIdx].byteLength;
    if (byteOffset + bv.byteLength > backingLen) {
      throw new Error("ERR_GLB_BUFFERVIEW_OUT_OF_BOUNDS");
    }
  }

  const glbElementLayout = (accType, compSize) => {
    if (accType === "MAT2") {
      const colStride = (2 * compSize + 3) & ~3;
      return { elemStride: 2 * colStride, elemSpan: colStride + 2 * compSize };
    }
    if (accType === "MAT3") {
      const colStride = (3 * compSize + 3) & ~3;
      return { elemStride: 3 * colStride, elemSpan: 2 * colStride + 3 * compSize };
    }
    const numComps = GLB_TYPE_COMPONENTS[accType] || 0;
    const size = numComps * compSize;
    return { elemStride: size, elemSpan: size };
  };
  const SPARSE_INDEX_COMPONENT_BYTES = Object.assign(Object.create(null), { 5121: 1, 5123: 2, 5125: 4 });

  const accessors = Array.isArray(json.accessors) ? json.accessors : [];
  if (json.accessors !== undefined && !Array.isArray(json.accessors)) {
    throw new Error("ERR_GLB_INVALID_ACCESSOR");
  }
  if (accessors.length > limits.maxAccessors) {
    throw new Error("ERR_GLB_METADATA_LIMIT_EXCEEDED");
  }
  let totalAccessorCount = 0;
  for (let i = 0; i < accessors.length; i++) {
    const acc = accessors[i];
    if (!acc || typeof acc !== "object") throw new Error("ERR_GLB_INVALID_ACCESSOR");
    const count = Number.isInteger(acc.count) && acc.count >= 0 ? acc.count : -1;
    if (count < 0 || count > maxVertices) {
      throw new Error("ERR_GLB_ACCESSOR_COUNT_EXCEEDED");
    }
    let accByteOffset = 0;
    if (acc.byteOffset !== undefined) {
      if (!Number.isInteger(acc.byteOffset) || acc.byteOffset < 0) {
        throw new Error("ERR_GLB_INVALID_ACCESSOR_OFFSET");
      }
      accByteOffset = acc.byteOffset;
    }
    const accType = acc.type !== undefined ? acc.type : "SCALAR";
    const compSize = Number.isInteger(acc.componentType) ? (GLB_COMPONENT_BYTES[acc.componentType] || 0) : 0;
    const isMatrixType = accType === "MAT2" || accType === "MAT3" || accType === "MAT4";
    const { elemStride, elemSpan } = (typeof accType === "string" && compSize > 0)
      ? glbElementLayout(accType, compSize)
      : { elemStride: 0, elemSpan: 0 };
    if (compSize === 0 || elemStride === 0) {
      throw new Error("ERR_GLB_INVALID_ACCESSOR_TYPE");
    }
    if (acc.bufferView !== undefined) {
      if (!Number.isInteger(acc.bufferView) || acc.bufferView < 0 || acc.bufferView >= bufferViews.length) {
        throw new Error("ERR_GLB_ACCESSOR_BUFFERVIEW_INDEX");
      }
      const bv = bufferViews[acc.bufferView];
      if (compSize === 0 || elemStride === 0) {
        throw new Error("ERR_GLB_INVALID_ACCESSOR_TYPE");
      }
      const bvOff = bv.byteOffset === undefined ? 0 : bv.byteOffset;
      if (isMatrixType && ((bvOff + accByteOffset) % 4) !== 0) {
        throw new Error("ERR_GLB_INVALID_ACCESSOR_OFFSET");
      }
      const stride = bv.byteStride !== undefined ? bv.byteStride : elemStride;
      if (stride < elemStride) {
        throw new Error("ERR_GLB_INVALID_BYTESTRIDE");
      }
      const span = count > 0 ? ((count - 1) * stride + elemSpan) : 0;
      if (accByteOffset + span > bv.byteLength) {
        throw new Error("ERR_GLB_ACCESSOR_OUT_OF_BOUNDS");
      }
    }
    if (acc.sparse !== undefined) {
      const sp = acc.sparse;
      if (!sp || typeof sp !== "object") {
        throw new Error("ERR_GLB_INVALID_ACCESSOR");
      }
      if (!Number.isInteger(sp.count) || sp.count < 1 || sp.count > count) {
        throw new Error("ERR_GLB_ACCESSOR_COUNT_EXCEEDED");
      }
      if (compSize === 0 || elemStride === 0) {
        throw new Error("ERR_GLB_INVALID_ACCESSOR_TYPE");
      }
      const spIdx = sp.indices;
      const spVal = sp.values;
      if (!spIdx || typeof spIdx !== "object" || !spVal || typeof spVal !== "object") {
        throw new Error("ERR_GLB_INVALID_ACCESSOR");
      }
      if (!Number.isInteger(spIdx.bufferView) || spIdx.bufferView < 0 || spIdx.bufferView >= bufferViews.length) {
        throw new Error("ERR_GLB_ACCESSOR_BUFFERVIEW_INDEX");
      }
      const idxOff = spIdx.byteOffset === undefined ? 0 : spIdx.byteOffset;
      if (!Number.isInteger(idxOff) || idxOff < 0) {
        throw new Error("ERR_GLB_INVALID_ACCESSOR_OFFSET");
      }
      const idxCompSize = Number.isInteger(spIdx.componentType) ? (SPARSE_INDEX_COMPONENT_BYTES[spIdx.componentType] || 0) : 0;
      if (idxCompSize === 0) {
        throw new Error("ERR_GLB_INVALID_ACCESSOR_TYPE");
      }
      const idxBv = bufferViews[spIdx.bufferView];
      if (idxOff + sp.count * idxCompSize > idxBv.byteLength) {
        throw new Error("ERR_GLB_ACCESSOR_OUT_OF_BOUNDS");
      }
      if (!Number.isInteger(spVal.bufferView) || spVal.bufferView < 0 || spVal.bufferView >= bufferViews.length) {
        throw new Error("ERR_GLB_ACCESSOR_BUFFERVIEW_INDEX");
      }
      const valOff = spVal.byteOffset === undefined ? 0 : spVal.byteOffset;
      if (!Number.isInteger(valOff) || valOff < 0) {
        throw new Error("ERR_GLB_INVALID_ACCESSOR_OFFSET");
      }
      const valBv = bufferViews[spVal.bufferView];
      const valBvOff = valBv.byteOffset === undefined ? 0 : valBv.byteOffset;
      if (isMatrixType && ((valBvOff + valOff) % 4) !== 0) {
        throw new Error("ERR_GLB_INVALID_ACCESSOR_OFFSET");
      }
      const valSpan = (sp.count - 1) * elemStride + elemSpan;
      if (valOff + valSpan > valBv.byteLength) {
        throw new Error("ERR_GLB_ACCESSOR_OUT_OF_BOUNDS");
      }
    }
    totalAccessorCount += count;
    if (totalAccessorCount > maxVertices * 4) {
      throw new Error("ERR_GLB_ACCESSOR_COUNT_EXCEEDED");
    }
  }

  const meshes = Array.isArray(json.meshes) ? json.meshes : [];
  if (json.meshes !== undefined && !Array.isArray(json.meshes)) {
    throw new Error("ERR_GLB_INVALID_MESHES");
  }
  if (meshes.length > limits.maxMeshes) {
    throw new Error("ERR_GLB_METADATA_LIMIT_EXCEEDED");
  }
  let totalPrimitives = 0;
  for (const m of meshes) {
    if (!m || typeof m !== "object") throw new Error("ERR_GLB_INVALID_MESH");
    if (m.primitives !== undefined) {
      if (!Array.isArray(m.primitives)) throw new Error("ERR_GLB_INVALID_PRIMITIVES");
      for (const prim of m.primitives) {
        if (!prim || typeof prim !== "object") throw new Error("ERR_GLB_INVALID_PRIMITIVE");
        if (prim.indices !== undefined) {
          if (!Number.isInteger(prim.indices) || prim.indices < 0 || prim.indices >= accessors.length) {
            throw new Error("ERR_GLB_INVALID_PRIMITIVE_INDICES");
          }
        }
        if (prim.attributes !== undefined) {
          if (!prim.attributes || typeof prim.attributes !== "object" || Array.isArray(prim.attributes)) {
            throw new Error("ERR_GLB_INVALID_PRIMITIVE_ATTRIBUTES");
          }
          for (const accIdx of Object.values(prim.attributes)) {
            if (!Number.isInteger(accIdx) || accIdx < 0 || accIdx >= accessors.length) {
              throw new Error("ERR_GLB_INVALID_PRIMITIVE_ATTRIBUTE");
            }
          }
        }
        totalPrimitives += 1;
        if (totalPrimitives > limits.maxPrimitives) {
          throw new Error("ERR_GLB_METADATA_LIMIT_EXCEEDED");
        }
      }
    }
  }

  const nodeCount = Array.isArray(json.nodes) ? json.nodes.length : 0;
  const materialCount = Array.isArray(json.materials) ? json.materials.length : 0;
  const animationCount = Array.isArray(json.animations) ? json.animations.length : 0;
  if (
    nodeCount > limits.maxNodes ||
    materialCount > limits.maxMaterials ||
    animationCount > limits.maxAnimations
  ) {
    throw new Error("ERR_GLB_METADATA_LIMIT_EXCEEDED");
  }

  const summary = {
    meshCount: meshes.length,
    nodeCount,
    materialCount,
    animationCount,
    accessorCount: accessors.length,
    bufferViewCount: bufferViews.length,
    totalPrimitives,
    bufferByteLength: binChunk.byteLength,
  };

  return {
    version: 2,
    byteLength: totalLength,
    json,
    binChunk,
    summary,
  };
}

/**
 * Builds a valid binary glTF 2.0 (`.glb`) container from a JSON descriptor and optional binary payload,
 * padding the JSON chunk with ASCII spaces (`0x20`) and the BIN chunk with zeroes (`0x00`) to 4-byte boundaries.
 */
export function buildGlbContainer(jsonObj, binBytes = new Uint8Array(0)) {
  const rawJson = new TextEncoder().encode(JSON.stringify(jsonObj));
  const jsonPad = (4 - (rawJson.byteLength & 3)) & 3;
  const jsonChunkLen = rawJson.byteLength + jsonPad;

  let rawBin = new Uint8Array(0);
  if (binBytes === undefined || binBytes === null) {
    rawBin = new Uint8Array(0);
  } else if (binBytes instanceof Uint8Array) {
    rawBin = binBytes;
  } else if (binBytes instanceof ArrayBuffer) {
    rawBin = new Uint8Array(binBytes);
  } else if (ArrayBuffer.isView(binBytes)) {
    rawBin = new Uint8Array(binBytes.buffer, binBytes.byteOffset, binBytes.byteLength);
  } else {
    throw new Error("ERR_GLB_INVALID_BIN_INPUT");
  }

  const hasBin = rawBin.byteLength > 0;
  const binPad = (4 - (rawBin.byteLength & 3)) & 3;
  const binChunkLen = hasBin ? (rawBin.byteLength + binPad) : 0;

  const totalLen = 12 + 8 + jsonChunkLen + (hasBin ? (8 + binChunkLen) : 0);
  const out = new Uint8Array(totalLen);
  const dv = new DataView(out.buffer);

  dv.setUint32(0, GLB_MAGIC, true);
  dv.setUint32(4, GLB_VERSION_2, true);
  dv.setUint32(8, totalLen, true);

  dv.setUint32(12, jsonChunkLen, true);
  dv.setUint32(16, GLB_CHUNK_JSON, true);
  out.set(rawJson, 20);
  for (let i = 0; i < jsonPad; i++) {
    out[20 + rawJson.byteLength + i] = 0x20;
  }

  if (hasBin) {
    const binOff = 20 + jsonChunkLen;
    dv.setUint32(binOff, binChunkLen, true);
    dv.setUint32(binOff + 4, GLB_CHUNK_BIN, true);
    out.set(rawBin, binOff + 8);
  }
  return out;
}

/**
 * Capability-leased binary asset broker, `.glb` rig validator, and WebGL2 surface lifecycle manager
 * for sandboxed (`sandbox="allow-scripts"`) surfaces.
 */
export class BurinSurfaceAssetLeaseHost {
  constructor(options = {}) {
    this.maxActiveWebGL2Contexts = Number.isInteger(options.maxActiveWebGL2Contexts) && options.maxActiveWebGL2Contexts > 0
      ? options.maxActiveWebGL2Contexts
      : 2;
    this.maxLeasesPerSurface = Number.isInteger(options.maxLeasesPerSurface) && options.maxLeasesPerSurface > 0
      ? options.maxLeasesPerSurface
      : 64;
    this.maxSingleAssetBytes = Number.isFinite(options.maxSingleAssetBytes) && options.maxSingleAssetBytes > 0
      ? options.maxSingleAssetBytes
      : 64 * 1024 * 1024;
    this.maxTotalAssetBytes = Number.isFinite(options.maxTotalAssetBytes) && options.maxTotalAssetBytes > 0
      ? options.maxTotalAssetBytes
      : 256 * 1024 * 1024;
    this.maxDeliveredBytesPerSurface = Number.isFinite(options.maxDeliveredBytesPerSurface) && options.maxDeliveredBytesPerSurface > 0
      ? options.maxDeliveredBytesPerSurface
      : 128 * 1024 * 1024;
    this.maxTotalDeliveredBytes = Number.isFinite(options.maxTotalDeliveredBytes) && options.maxTotalDeliveredBytes > 0
      ? options.maxTotalDeliveredBytes
      : 256 * 1024 * 1024;
    this.maxAssetDeliveriesPerSurface = Number.isInteger(options.maxAssetDeliveriesPerSurface) && options.maxAssetDeliveriesPerSurface > 0
      ? options.maxAssetDeliveriesPerSurface
      : 256;
    this.maxTotalAssetDeliveries = Number.isInteger(options.maxTotalAssetDeliveries) && options.maxTotalAssetDeliveries > 0
      ? options.maxTotalAssetDeliveries
      : 1024;
    this.glbLimits = normalizeGlbLimits(options.glbLimits);
    this.evictionTimeoutMs = Number.isFinite(options.evictionTimeoutMs) && options.evictionTimeoutMs >= 0
      ? options.evictionTimeoutMs
      : 250;
    this.onScenePose = typeof options.onScenePose === "function" ? options.onScenePose : null;
    this.onEvictSurface = typeof options.onEvictSurface === "function" ? options.onEvictSurface : null;
    this.onLifecycleChange = typeof options.onLifecycleChange === "function" ? options.onLifecycleChange : null;

    this.assets = new Map();
    this.surfaces = new Map();
    this.leases = new Map();
    this.totalAssetBytes = 0;
    this.totalDeliveredBytes = 0;
    this.totalDeliveredCount = 0;
    this._leaseSeq = 1;
    this._touchSeq = 1;
    this._suspendSeq = 1;
  }

  registerAsset(assetId, spec = {}) {
    if (typeof assetId !== "string" || assetId.length === 0 || assetId.length > 256) {
      throw new Error("ERR_INVALID_ASSET_ID");
    }
    const raw = spec.bytes;
    let srcByteLength = -1;
    if (raw instanceof Uint8Array || raw instanceof ArrayBuffer || ArrayBuffer.isView(raw)) {
      srcByteLength = raw.byteLength;
    } else {
      throw new Error("ERR_INVALID_ASSET_BYTES");
    }

    if (srcByteLength > this.maxSingleAssetBytes) {
      throw new Error("ERR_ASSET_TOO_LARGE");
    }
    const prev = this.assets.get(assetId);
    const prevBytes = prev ? prev.bytes.byteLength : 0;
    if (this.totalAssetBytes - prevBytes + srcByteLength > this.maxTotalAssetBytes) {
      throw new Error("ERR_ASSET_BUDGET_EXCEEDED");
    }

    let view = null;
    if (raw instanceof ArrayBuffer) {
      view = new Uint8Array(raw.slice(0));
    } else {
      view = new Uint8Array(raw.byteLength);
      view.set(new Uint8Array(raw.buffer, raw.byteOffset, raw.byteLength));
    }

    const mimeType = typeof spec.mimeType === "string" && spec.mimeType.length > 0
      ? spec.mimeType
      : (assetId.endsWith(".glb") ? "model/gltf-binary" : "application/octet-stream");
    const isGlb = Boolean(spec.parseGlb) || mimeType === "model/gltf-binary" || assetId.endsWith(".glb");
    let glbSummary = null;
    if (isGlb) {
      const glbOpts = Object.assign({}, this.glbLimits);
      if (spec.glbLimits && typeof spec.glbLimits === "object") {
        for (const key of Object.keys(this.glbLimits)) {
          const val = spec.glbLimits[key];
          if (Number.isFinite(val) && val > 0) {
            glbOpts[key] = Math.min(this.glbLimits[key], Math.floor(val));
          }
        }
      }
      glbOpts.maxBytes = Math.min(this.maxSingleAssetBytes, glbOpts.maxBytes);
      if (Number.isFinite(spec.maxVertices) && spec.maxVertices > 0) {
        glbOpts.maxVertices = Math.min(glbOpts.maxVertices, Math.floor(spec.maxVertices));
      }
      const parsed = parseGlbContainer(view, glbOpts);
      glbSummary = parsed.summary;
    }

    this.totalAssetBytes = this.totalAssetBytes - prevBytes + view.byteLength;
    const entry = {
      assetId,
      bytes: view,
      mimeType,
      kind: spec.kind || (isGlb ? "glb" : "binary"),
      glbSummary,
      oneShot: Boolean(spec.oneShot),
    };
    this.assets.set(assetId, entry);
    return {
      assetId,
      byteLength: view.byteLength,
      mimeType,
      glbSummary,
    };
  }

  unregisterAsset(assetId) {
    const entry = this.assets.get(assetId);
    if (!entry) return false;
    this.totalAssetBytes = Math.max(0, this.totalAssetBytes - entry.bytes.byteLength);
    this.assets.delete(assetId);
    for (const [leaseId, lease] of this.leases.entries()) {
      if (lease.assetId === assetId) {
        this.leases.delete(leaseId);
      }
    }
    return true;
  }

  attachSurface(surfaceId, config = {}) {
    if (
      (typeof surfaceId !== "number" && typeof surfaceId !== "string") ||
      (typeof surfaceId === "number" && !Number.isFinite(surfaceId)) ||
      String(surfaceId).length === 0
    ) {
      throw new Error("ERR_INVALID_SURFACE_ID");
    }
    if (this.surfaces.has(surfaceId)) {
      this.detachSurface(surfaceId);
    }

    const allowedAssets = new Set(Array.isArray(config.allowedAssets) ? config.allowedAssets : []);
    const target = config.target || null;
    const usesWebGL2 = config.usesWebGL2 !== undefined ? Boolean(config.usesWebGL2) : true;
    const island = config.island || null;
    const enforceSuspendAck = Boolean(config.enforceSuspendAck);

    const record = {
      surfaceId,
      target,
      allowedAssets,
      usesWebGL2,
      island,
      enforceSuspendAck,
      suspended: Boolean(config.initiallySuspended),
      evicted: false,
      lastActiveTick: this._touchSeq++,
      releaseContextOnSuspend: Boolean(config.releaseContextOnSuspend),
      maxDeliveredBytes: Number.isFinite(config.maxDeliveredBytes) && config.maxDeliveredBytes > 0
        ? Math.min(config.maxDeliveredBytes, this.maxDeliveredBytesPerSurface)
        : this.maxDeliveredBytesPerSurface,
      maxAssetDeliveries: Number.isInteger(config.maxAssetDeliveries) && config.maxAssetDeliveries > 0
        ? Math.min(config.maxAssetDeliveries, this.maxAssetDeliveriesPerSurface)
        : this.maxAssetDeliveriesPerSurface,
      deliveredBytes: 0,
      deliveredCount: 0,
      suspendId: 0,
      _evictTimer: null,
      _onMessage: null,
    };

    if (record.suspended && record.island && typeof record.island.suspend === "function") {
      record.island.suspend({ releaseContext: record.releaseContextOnSuspend });
    }

    if (target && typeof target.addEventListener === "function") {
      record._onMessage = (ev) => {
        if (this.surfaces.get(surfaceId) !== record) return;
        const msg = ev && ev.data !== undefined ? ev.data : ev;
        this.handleSurfaceMessage(surfaceId, msg);
      };
      target.addEventListener("message", record._onMessage);
      if (typeof target.start === "function") {
        target.start();
      }
    }

    this.surfaces.set(surfaceId, record);
    if (usesWebGL2 && !record.suspended) {
      this._enforceContextBudget(surfaceId);
    }
    return record;
  }

  detachSurface(surfaceId) {
    const rec = this.surfaces.get(surfaceId);
    if (!rec) return false;
    if (rec._evictTimer) {
      clearTimeout(rec._evictTimer);
      rec._evictTimer = null;
    }
    if (rec.target && rec._onMessage && typeof rec.target.removeEventListener === "function") {
      rec.target.removeEventListener("message", rec._onMessage);
    }
    for (const [leaseId, lease] of this.leases.entries()) {
      if (lease.surfaceId === surfaceId) {
        this.leases.delete(leaseId);
      }
    }
    this.totalDeliveredBytes = Math.max(0, this.totalDeliveredBytes - rec.deliveredBytes);
    this.totalDeliveredCount = Math.max(0, this.totalDeliveredCount - rec.deliveredCount);
    rec.deliveredBytes = 0;
    rec.deliveredCount = 0;
    this.surfaces.delete(surfaceId);
    return true;
  }

  activeWebGL2ContextCount() {
    let count = 0;
    for (const rec of this.surfaces.values()) {
      if (rec.usesWebGL2 && !rec.suspended && !rec.evicted) {
        count += 1;
      }
    }
    return count;
  }

  _postToSurface(rec, payload, transferList = []) {
    if (!rec || !rec.target || typeof rec.target.postMessage !== "function") return false;
    if (transferList.length > 0) {
      rec.target.postMessage(payload, transferList);
    } else {
      rec.target.postMessage(payload);
    }
    return true;
  }

  _enforceContextBudget(protectedSurfaceId = null) {
    while (this.activeWebGL2ContextCount() > this.maxActiveWebGL2Contexts) {
      let victim = null;
      for (const rec of this.surfaces.values()) {
        if (!rec.usesWebGL2 || rec.suspended || rec.evicted || rec.surfaceId === protectedSurfaceId) {
          continue;
        }
        if (!victim || rec.lastActiveTick < victim.lastActiveTick) {
          victim = rec;
        }
      }
      if (!victim) break;
      this.suspendSurface(victim.surfaceId, "context_budget");
    }
  }

  suspendSurface(surfaceId, reason = "host_request") {
    const rec = this.surfaces.get(surfaceId);
    if (!rec || rec.evicted) return false;
    if (rec.suspended) return true;

    const suspendId = this._suspendSeq++;
    rec.suspendId = suspendId;
    rec.suspended = true;
    if (rec.island && typeof rec.island.suspend === "function") {
      rec.island.suspend({ releaseContext: rec.releaseContextOnSuspend });
    }
    if (rec.enforceSuspendAck && this.evictionTimeoutMs >= 0) {
      if (rec._evictTimer) clearTimeout(rec._evictTimer);
      rec._evictTimer = setTimeout(() => {
        rec._evictTimer = null;
        if (this.surfaces.get(rec.surfaceId) === rec && rec.suspended && !rec.evicted && rec.suspendId === suspendId) {
          rec.evicted = true;
          this.detachSurface(rec.surfaceId);
          this.onEvictSurface?.(rec.surfaceId, "suspend_ack_timeout");
        }
      }, this.evictionTimeoutMs);
    }
    const activeContexts = this.activeWebGL2ContextCount();
    const msg = {
      type: "host:suspend",
      surfaceId: rec.surfaceId,
      suspendId,
      reason,
      activeContexts,
      maxContexts: this.maxActiveWebGL2Contexts,
    };
    this._postToSurface(rec, msg);
    this.onLifecycleChange?.(rec.surfaceId, "suspended", reason, activeContexts);
    return true;
  }

  resumeSurface(surfaceId) {
    const rec = this.surfaces.get(surfaceId);
    if (!rec || rec.evicted) return false;
    if (rec.island && (rec.island.destroyed || !rec.island.gl)) {
      return false;
    }
    rec.lastActiveTick = this._touchSeq++;
    const wasSuspended = rec.suspended;
    rec.suspended = false;
    let islandResumed = true;
    if (rec.island && typeof rec.island.resume === "function") {
      try {
        islandResumed = Boolean(rec.island.resume());
      } catch (_) {
        rec.suspended = wasSuspended;
        return false;
      }
    }
    if (rec._evictTimer) {
      clearTimeout(rec._evictTimer);
      rec._evictTimer = null;
    }
    if (rec.usesWebGL2) {
      this._enforceContextBudget(rec.surfaceId);
    }
    if (this.surfaces.get(surfaceId) !== rec || rec.suspended || rec.evicted) {
      return false;
    }
    if (wasSuspended) {
      const activeContexts = this.activeWebGL2ContextCount();
      const msg = {
        type: "host:resume",
        surfaceId: rec.surfaceId,
        activeContexts,
        maxContexts: this.maxActiveWebGL2Contexts,
        contextPendingRestore: !islandResumed,
      };
      this._postToSurface(rec, msg);
      this.onLifecycleChange?.(rec.surfaceId, "resumed", "activate", activeContexts);
    }
    return true;
  }

  activateSurface(surfaceId) {
    return this.resumeSurface(surfaceId);
  }

  _countSurfaceLeases(surfaceId) {
    let count = 0;
    for (const lease of this.leases.values()) {
      if (lease.surfaceId === surfaceId) count += 1;
    }
    return count;
  }

  _findSurfaceLease(surfaceId, assetId) {
    for (const lease of this.leases.values()) {
      if (lease.surfaceId === surfaceId && lease.assetId === assetId) return lease;
    }
    return null;
  }

  handleSurfaceMessage(boundSurfaceId, msg) {
    const rec = this.surfaces.get(boundSurfaceId);
    if (!rec || rec.evicted || !msg || typeof msg !== "object") return null;

    const replyTypeFor = Object.assign(Object.create(null), {
      "surface:lease_req": "host:lease_res",
      "surface:lease_release": "host:lease_released",
      "surface:scene_pose": "host:frame_ack",
      "surface:asset_req": "host:asset_res",
      "surface:suspend_ack": "host:suspend_ack_ok",
    });
    const knownReplyType = typeof msg.type === "string" ? replyTypeFor[msg.type] : undefined;
    if (typeof knownReplyType !== "string") return null;

    const safeId = (v) => (typeof v === "string" || (typeof v === "number" && Number.isFinite(v))) ? v : null;
    const safeReqId = safeId(msg.reqId);

    if (msg.surfaceId !== undefined && msg.surfaceId !== boundSurfaceId) {
      const errMsg = {
        type: knownReplyType,
        reqId: safeReqId,
        surfaceId: boundSurfaceId,
        assetId: safeId(msg.assetId),
        ok: false,
        error: "ERR_SURFACE_MISMATCH",
      };
      this._postToSurface(rec, errMsg);
      return errMsg;
    }

    switch (msg.type) {
      case "surface:suspend_ack": {
        const ackMatches = rec.suspended && msg.suspendId !== undefined && msg.suspendId === rec.suspendId;
        if (ackMatches && rec._evictTimer) {
          clearTimeout(rec._evictTimer);
          rec._evictTimer = null;
        }
        const res = {
          type: "host:suspend_ack_ok",
          surfaceId: boundSurfaceId,
          suspendId: rec.suspendId,
          reqId: safeReqId,
          ok: ackMatches,
        };
        this._postToSurface(rec, res);
        return res;
      }

      case "surface:lease_req": {
        const assetId = typeof msg.assetId === "string" ? msg.assetId : "";
        if (rec.suspended) {
          const res = {
            type: "host:lease_res",
            reqId: safeReqId,
            surfaceId: boundSurfaceId,
            assetId,
            ok: false,
            error: "ERR_SURFACE_SUSPENDED",
          };
          this._postToSurface(rec, res);
          return res;
        }
        if (!rec.allowedAssets.has(assetId)) {
          const res = {
            type: "host:lease_res",
            reqId: safeReqId,
            surfaceId: boundSurfaceId,
            assetId,
            ok: false,
            error: "ERR_ASSET_FORBIDDEN",
          };
          this._postToSurface(rec, res);
          return res;
        }
        const asset = this.assets.get(assetId);
        if (!asset) {
          const res = {
            type: "host:lease_res",
            reqId: safeReqId,
            surfaceId: boundSurfaceId,
            assetId,
            ok: false,
            error: "ERR_ASSET_NOT_FOUND",
          };
          this._postToSurface(rec, res);
          return res;
        }
        const existing = this._findSurfaceLease(boundSurfaceId, assetId);
        let leaseId = existing ? existing.leaseId : 0;
        if (!existing) {
          if (this._countSurfaceLeases(boundSurfaceId) >= this.maxLeasesPerSurface) {
            const res = {
              type: "host:lease_res",
              reqId: safeReqId,
              surfaceId: boundSurfaceId,
              assetId,
              ok: false,
              error: "ERR_LEASE_LIMIT_EXCEEDED",
            };
            this._postToSurface(rec, res);
            return res;
          }
          leaseId = this._leaseSeq++;
          this.leases.set(leaseId, {
            leaseId,
            surfaceId: boundSurfaceId,
            assetId,
          });
        }
        const res = {
          type: "host:lease_res",
          reqId: safeReqId,
          surfaceId: boundSurfaceId,
          assetId,
          ok: true,
          leaseId,
          mimeType: asset.mimeType,
          byteLength: asset.bytes.byteLength,
          glbSummary: asset.glbSummary,
        };
        this._postToSurface(rec, res);
        return res;
      }

      case "surface:lease_release": {
        const lease = this.leases.get(msg.leaseId);
        if (!lease || lease.surfaceId !== boundSurfaceId) {
          const res = {
            type: "host:lease_released",
            reqId: safeReqId,
            surfaceId: boundSurfaceId,
            leaseId: safeId(msg.leaseId),
            ok: false,
            error: "ERR_INVALID_LEASE",
          };
          this._postToSurface(rec, res);
          return res;
        }
        this.leases.delete(lease.leaseId);
        const res = {
          type: "host:lease_released",
          reqId: safeReqId,
          surfaceId: boundSurfaceId,
          leaseId: lease.leaseId,
          ok: true,
        };
        this._postToSurface(rec, res);
        return res;
      }

      case "surface:scene_pose": {
        if (rec.suspended) {
          const res = {
            type: "host:frame_ack",
            reqId: safeReqId,
            surfaceId: boundSurfaceId,
            ok: false,
            error: "ERR_SURFACE_SUSPENDED",
          };
          this._postToSurface(rec, res);
          return res;
        }
        const lease = this.leases.get(msg.leaseId);
        if (!lease || lease.surfaceId !== boundSurfaceId) {
          const res = {
            type: "host:frame_ack",
            reqId: safeReqId,
            surfaceId: boundSurfaceId,
            ok: false,
            error: "ERR_INVALID_LEASE",
          };
          this._postToSurface(rec, res);
          return res;
        }
        const asset = this.assets.get(lease.assetId) || null;
        const safeCamera = (msg.camera !== null && typeof msg.camera === "object" && !Array.isArray(msg.camera))
          ? msg.camera
          : null;
        this.onScenePose?.({
          surfaceId: boundSurfaceId,
          leaseId: lease.leaseId,
          assetId: lease.assetId,
          glbSummary: asset ? asset.glbSummary : null,
          camera: safeCamera,
          animationTime: Number.isFinite(msg.animationTime) ? msg.animationTime : 0,
        });
        const res = {
          type: "host:frame_ack",
          reqId: safeReqId,
          surfaceId: boundSurfaceId,
          leaseId: lease.leaseId,
          ok: true,
        };
        this._postToSurface(rec, res);
        return res;
      }

      case "surface:asset_req": {
        const assetId = typeof msg.assetId === "string" ? msg.assetId : "";
        if (rec.suspended) {
          const res = {
            type: "host:asset_res",
            reqId: safeReqId,
            surfaceId: boundSurfaceId,
            assetId,
            ok: false,
            error: "ERR_SURFACE_SUSPENDED",
          };
          this._postToSurface(rec, res);
          return res;
        }
        if (!rec.allowedAssets.has(assetId)) {
          const res = {
            type: "host:asset_res",
            reqId: safeReqId,
            surfaceId: boundSurfaceId,
            assetId,
            ok: false,
            error: "ERR_ASSET_FORBIDDEN",
          };
          this._postToSurface(rec, res);
          return res;
        }
        const asset = this.assets.get(assetId);
        if (!asset || asset._consuming) {
          const res = {
            type: "host:asset_res",
            reqId: safeReqId,
            surfaceId: boundSurfaceId,
            assetId,
            ok: false,
            error: "ERR_ASSET_NOT_FOUND",
          };
          this._postToSurface(rec, res);
          return res;
        }
        const copyBytes = asset.bytes.byteLength;
        if (
          rec.deliveredCount + 1 > rec.maxAssetDeliveries ||
          this.totalDeliveredCount + 1 > this.maxTotalAssetDeliveries
        ) {
          const res = {
            type: "host:asset_res",
            reqId: safeReqId,
            surfaceId: boundSurfaceId,
            assetId,
            ok: false,
            error: "ERR_ASSET_DELIVERY_LIMIT_EXCEEDED",
          };
          this._postToSurface(rec, res);
          return res;
        }
        if (
          rec.deliveredBytes + copyBytes > rec.maxDeliveredBytes ||
          this.totalDeliveredBytes + copyBytes > this.maxTotalDeliveredBytes
        ) {
          const res = {
            type: "host:asset_res",
            reqId: safeReqId,
            surfaceId: boundSurfaceId,
            assetId,
            ok: false,
            error: "ERR_ASSET_DELIVERY_BUDGET_EXCEEDED",
          };
          this._postToSurface(rec, res);
          return res;
        }
        const transferredBuffer = asset.bytes.buffer.slice(
          asset.bytes.byteOffset,
          asset.bytes.byteOffset + copyBytes,
        );
        const res = {
          type: "host:asset_res",
          reqId: safeReqId,
          surfaceId: boundSurfaceId,
          assetId,
          ok: true,
          mimeType: asset.mimeType,
          byteLength: transferredBuffer.byteLength,
          buffer: transferredBuffer,
          glbSummary: asset.glbSummary,
        };
        rec.deliveredBytes += copyBytes;
        rec.deliveredCount += 1;
        this.totalDeliveredBytes += copyBytes;
        this.totalDeliveredCount += 1;
        if (asset.oneShot) {
          asset._consuming = true;
        }
        try {
          this._postToSurface(rec, res, [transferredBuffer]);
        } catch (err) {
          if (asset.oneShot) {
            asset._consuming = false;
          }
          if (this.surfaces.get(boundSurfaceId) === rec) {
            rec.deliveredBytes = Math.max(0, rec.deliveredBytes - copyBytes);
            rec.deliveredCount = Math.max(0, rec.deliveredCount - 1);
            this.totalDeliveredBytes = Math.max(0, this.totalDeliveredBytes - copyBytes);
            this.totalDeliveredCount = Math.max(0, this.totalDeliveredCount - 1);
          }
          throw err;
        }
        if (asset.oneShot && this.assets.get(assetId) === asset) {
          this.unregisterAsset(assetId);
        }
        return res;
      }

      default:
        return null;
    }
  }

  destroy() {
    for (const surfaceId of Array.from(this.surfaces.keys())) {
      this.detachSurface(surfaceId);
    }
    this.leases.clear();
    this.assets.clear();
    this.totalAssetBytes = 0;
    this.totalDeliveredBytes = 0;
    this.totalDeliveredCount = 0;
  }
}
