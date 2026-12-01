export const DOM_PATCH_MAGIC = 0xB0D7;
export const PATCH_SIZE = 128;
export const PATCH_FLAG_CHECKED = 1 << 0;
export const PATCH_FLAG_FOCUSABLE = 1 << 1;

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

export function decodePatchBuffer(bytes) {
  if (!bytes || bytes.byteLength === 0) return [];
  if (bytes.byteLength % PATCH_SIZE !== 0) {
    return [makeResyncPatch()];
  }
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const count = bytes.byteLength / PATCH_SIZE;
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

const DEFAULT_VERT_GLSL = `#version 300 es
precision highp float;
precision highp int;
layout(location = 0) in vec4 a_rect;
layout(location = 1) in vec4 a_radii;
layout(location = 2) in vec4 a_fill_rgba;
layout(location = 3) in vec4 a_border_rgba;
layout(location = 4) in vec4 a_shadow_rgba;
layout(location = 5) in vec4 a_clip_rect;
layout(location = 6) in vec4 a_params;
layout(location = 7) in uvec4 a_meta;
uniform vec2 u_viewport;
out vec2 v_logical_pos;
flat out vec4 v_rect;
flat out vec4 v_radii;
flat out vec4 v_fill_rgba;
flat out vec4 v_border_rgba;
flat out vec4 v_shadow_rgba;
flat out vec4 v_clip_rect;
flat out vec4 v_params;
flat out uint v_kind;
flat out uint v_flags;
void main() {
  vec2 corners[6] = vec2[6](
    vec2(0.0, 0.0), vec2(1.0, 0.0), vec2(0.0, 1.0),
    vec2(0.0, 1.0), vec2(1.0, 0.0), vec2(1.0, 1.0)
  );
  vec2 uv = corners[gl_VertexID];
  uint kind = a_meta.x;
  vec2 box_min;
  vec2 box_max;
  if (kind == 4u) {
    float r = max(0.5, a_params.x * 0.5) + a_params.y + 2.0;
    box_min = min(a_rect.xy, a_rect.zw) - vec2(r);
    box_max = max(a_rect.xy, a_rect.zw) + vec2(r);
  } else if (kind == 5u) {
    float pad = a_rect.z + max(1.0, a_rect.w) * 0.5 + a_radii.z + 2.0;
    box_min = a_rect.xy - vec2(pad);
    box_max = a_rect.xy + vec2(pad);
  } else {
    float has_grad = (a_meta.y & 2u) != 0u ? 1.0 : 0.0;
    float has_spec = (a_meta.y & 4u) != 0u ? 1.0 : 0.0;
    float sox = has_grad > 0.5 ? 0.0 : abs(a_params.z);
    float soy = has_spec > 0.5 ? 0.0 : abs(a_params.w);
    float pad = a_params.y * 2.5 + max(sox, soy) + 2.0;
    box_min = a_rect.xy - vec2(pad);
    box_max = a_rect.xy + a_rect.zw + vec2(pad);
  }
  vec2 pos = mix(box_min, box_max, uv);
  vec2 ndc = vec2(
    (pos.x / max(u_viewport.x, 1.0)) * 2.0 - 1.0,
    1.0 - (pos.y / max(u_viewport.y, 1.0)) * 2.0
  );
  gl_Position = vec4(ndc, 0.0, 1.0);
  v_logical_pos = pos;
  v_rect = a_rect;
  v_radii = a_radii;
  v_fill_rgba = a_fill_rgba;
  v_border_rgba = a_border_rgba;
  v_shadow_rgba = a_shadow_rgba;
  v_clip_rect = a_clip_rect;
  v_params = a_params;
  v_kind = kind;
  v_flags = a_meta.y;
}`;

const DEFAULT_FRAG_GLSL = `#version 300 es
precision highp float;
precision highp int;
in vec2 v_logical_pos;
flat in vec4 v_rect;
flat in vec4 v_radii;
flat in vec4 v_fill_rgba;
flat in vec4 v_border_rgba;
flat in vec4 v_shadow_rgba;
flat in vec4 v_clip_rect;
flat in vec4 v_params;
flat in uint v_kind;
flat in uint v_flags;
uniform sampler2D u_glyph_atlas;
uniform sampler2D u_image_atlas;
uniform vec2 u_glyph_atlas_size;
uniform vec2 u_image_atlas_size;
out vec4 fragColor;
float selectCornerRadius(vec2 p, vec4 radii) {
  if (p.x >= 0.0) {
    return (p.y >= 0.0) ? radii.z : radii.y;
  } else {
    return (p.y >= 0.0) ? radii.w : radii.x;
  }
}
float sdRoundedBox4(vec2 p, vec2 b, vec4 radii) {
  float r = min(selectCornerRadius(p, radii), min(b.x, b.y));
  vec2 q = abs(p) - b + r;
  return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}
float sdSegment(vec2 p, vec2 a, vec2 b) {
  vec2 pa = p - a, ba = b - a;
  float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-6), 0.0, 1.0);
  return length(pa - ba * h);
}
void main() {
  if ((v_flags & 1u) != 0u) {
    if (v_logical_pos.x < v_clip_rect.x || v_logical_pos.y < v_clip_rect.y ||
        v_logical_pos.x > v_clip_rect.x + v_clip_rect.z || v_logical_pos.y > v_clip_rect.y + v_clip_rect.w) {
      discard;
    }
  }
  if (v_kind == 1u) {
    vec2 t = (v_logical_pos - v_rect.xy) / max(v_rect.zw, vec2(1e-4));
    if (t.x < 0.0 || t.y < 0.0 || t.x > 1.0 || t.y > 1.0) discard;
    vec2 uv = mix(v_radii.xy, v_radii.zw, t) / max(u_glyph_atlas_size, vec2(1.0));
    float cov = texture(u_glyph_atlas, uv).r;
    fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * cov);
  } else if (v_kind == 2u) {
    vec2 half_ext = v_rect.zw * 0.5;
    vec2 center = v_rect.xy + half_ext;
    float sd = sdRoundedBox4(v_logical_pos - center, half_ext, v_radii);
    float cov = clamp(0.5 - sd, 0.0, 1.0);
    if (cov <= 0.001) discard;
    float ty = clamp((v_logical_pos.y - v_rect.y) / max(v_rect.w, 1.0), 0.0, 1.0);
    vec4 col = mix(v_fill_rgba, vec4(v_fill_rgba.rgb * 0.92 + v_shadow_rgba.rgb * 0.08, v_fill_rgba.a), ty);
    if (v_params.x > 0.01 && v_border_rgba.a > 0.01) {
      float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
      float ring = max(0.0, cov - inner) / max(cov, 1e-4);
      col = mix(col, v_border_rgba, ring);
    }
    fragColor = vec4(col.rgb, col.a * cov);
  } else if (v_kind == 3u) {
    vec2 half_ext = max(v_rect.zw * 0.5, vec2(1.0));
    vec2 center = v_rect.xy + half_ext;
    float d = length((v_logical_pos - center) / half_ext);
    float t = clamp(1.0 - d, 0.0, 1.0);
    float falloff = t * t * (3.0 - 2.0 * t);
    if (falloff <= 0.001) discard;
    fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * falloff);
  } else if (v_kind == 4u) {
    float r = max(0.5, v_params.x * 0.5);
    float d = sdSegment(v_logical_pos, v_rect.xy, v_rect.zw);
    float cov = clamp(0.5 + (r - d), 0.0, 1.0);
    if (cov <= 0.001) discard;
    fragColor = vec4(v_fill_rgba.rgb, v_fill_rgba.a * cov);
  } else if (v_kind == 5u) {
    float sweep = clamp(v_radii.y, 0.0, 6.2831853);
    if (v_rect.z <= 0.5 || sweep <= 1e-4) discard;
    vec2 d = v_logical_pos - v_rect.xy;
    float radius = v_rect.z;
    float half_t = max(0.5, v_rect.w * 0.5);
    float rel = mod(atan(d.y, d.x) - v_radii.x, 6.2831853);
    float arc_d = abs(length(d) - radius);
    if (rel > sweep) {
      vec2 c0 = vec2(cos(v_radii.x), sin(v_radii.x)) * radius;
      float end_a = v_radii.x + sweep;
      vec2 c1 = vec2(cos(end_a), sin(end_a)) * radius;
      arc_d = min(length(d - c0), length(d - c1));
    }
    float cov = clamp(0.5 - (arc_d - half_t), 0.0, 1.0);
    float glow = v_radii.z;
    float glow_a = 0.0;
    if (glow > 0.1 && v_shadow_rgba.a > 0.001 && arc_d < half_t + glow) {
      float gt = clamp(1.0 - (arc_d - half_t) / glow, 0.0, 1.0);
      glow_a = v_shadow_rgba.a * gt * gt;
    }
    float stroke_a = v_fill_rgba.a * cov;
    float out_a = clamp(stroke_a + glow_a * (1.0 - stroke_a), 0.0, 1.0);
    if (out_a <= 0.001) discard;
    vec3 out_rgb = (v_fill_rgba.rgb * stroke_a + v_shadow_rgba.rgb * glow_a * (1.0 - stroke_a)) / max(out_a, 1e-4);
    fragColor = vec4(out_rgb, out_a);
  } else if (v_kind == 6u) {
    vec2 half_ext = v_rect.zw * 0.5;
    vec2 center = v_rect.xy + half_ext;
    float r = clamp(v_params.z, 0.0, min(half_ext.x, half_ext.y));
    float sd = sdRoundedBox4(v_logical_pos - center, half_ext, vec4(r));
    float cov = clamp(0.5 - sd, 0.0, 1.0);
    if (cov <= 0.001) discard;
    vec2 t = clamp((v_logical_pos - v_rect.xy) / max(v_rect.zw, vec2(1e-4)), 0.0, 1.0);
    vec2 uv = mix(v_radii.xy, v_radii.zw, t) / max(u_image_atlas_size, vec2(1.0));
    vec4 tex = texture(u_image_atlas, uv) * v_fill_rgba;
    if (v_params.x > 0.01 && v_border_rgba.a > 0.01) {
      float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
      float ring = max(0.0, cov - inner) / max(cov, 1e-4);
      tex = mix(tex, v_border_rgba, ring);
    }
    fragColor = vec4(tex.rgb, tex.a * cov);
  } else {
    vec2 half_ext = v_rect.zw * 0.5;
    vec2 center = v_rect.xy + half_ext;
    float sd = sdRoundedBox4(v_logical_pos - center, half_ext, v_radii);
    float cov = clamp(0.5 - sd, 0.0, 1.0);
    if (cov <= 0.001) discard;
    bool has_grad = (v_flags & 2u) != 0u;
    vec4 col = v_fill_rgba;
    if (has_grad) {
      float nx = (v_logical_pos.x - v_rect.x) / max(v_rect.z, 1.0);
      float ny = (v_logical_pos.y - v_rect.y) / max(v_rect.w, 1.0);
      float gt = clamp((nx - 0.5) * cos(v_params.z) + (ny - 0.5) * sin(v_params.z) + 0.5, 0.0, 1.0);
      col = mix(v_fill_rgba, v_border_rgba, gt);
    } else if (v_params.x > 0.01 && v_border_rgba.a > 0.01) {
      float inner = clamp(0.5 - (sd + v_params.x), 0.0, 1.0);
      float ring = max(0.0, cov - inner) / max(cov, 1e-4);
      col = mix(col, v_border_rgba, ring);
    }
    fragColor = vec4(col.rgb, col.a * cov);
  }
}`;

export class BurinWebGL2Island {
  constructor(canvas, vertexGlsl = DEFAULT_VERT_GLSL, fragmentGlsl = DEFAULT_FRAG_GLSL) {
    const gl = canvas.getContext("webgl2", { alpha: true, antialias: false, premultipliedAlpha: false });
    if (!gl) throw new Error("WebGL2 unavailable");
    this.canvas = canvas;
    this.gl = gl;
    this.vertexGlsl = vertexGlsl;
    this.fragmentGlsl = fragmentGlsl;
    this.contextLost = false;
    this.glyphSize = [1024, 1024];
    this.imageSize = [512, 512];
    this._lastGlyphBytes = null;
    this._lastImageBytes = null;
    this._initGlResources();

    this._onContextLost = (ev) => {
      ev.preventDefault?.();
      this.contextLost = true;
    };
    this._onContextRestored = () => {
      this.contextLost = false;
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
    this._lastGlyphBytes = r8Bytes;
    if (this.contextLost) return;
    const gl = this.gl;
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, this.glyphTex);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.R8, width, height, 0, gl.RED, gl.UNSIGNED_BYTE, r8Bytes);
  }

  uploadImageAtlasRgba(width, height, rgbaBytes) {
    this.imageSize = [width, height];
    this._lastImageBytes = rgbaBytes;
    if (this.contextLost) return;
    const gl = this.gl;
    gl.activeTexture(gl.TEXTURE1);
    gl.bindTexture(gl.TEXTURE_2D, this.imageTex);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 4);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, width, height, 0, gl.RGBA, gl.UNSIGNED_BYTE, rgbaBytes);
  }

  drawInstances(logicalW, logicalH, instanceBytes, clearRgba = [0.07, 0.08, 0.09, 1.0]) {
    if (this.contextLost) return;
    const gl = this.gl;
    if (typeof gl.isContextLost === "function" && gl.isContextLost()) return;
    const count = Math.floor(instanceBytes.byteLength / 128);
    gl.viewport(0, 0, this.canvas.width, this.canvas.height);
    gl.clearColor(clearRgba[0], clearRgba[1], clearRgba[2], clearRgba[3]);
    gl.clear(gl.COLOR_BUFFER_BIT);
    if (count === 0) return;

    gl.enable(gl.BLEND);
    if (typeof gl.blendFuncSeparate === "function") {
      gl.blendFuncSeparate(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
    } else {
      gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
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
    gl.drawArraysInstanced(gl.TRIANGLES, 0, 6, count);
    gl.bindVertexArray(null);
  }

  destroy() {
    if (typeof this.canvas?.removeEventListener === "function") {
      this.canvas.removeEventListener("webglcontextlost", this._onContextLost);
      this.canvas.removeEventListener("webglcontextrestored", this._onContextRestored);
    }
    const gl = this.gl;
    if (!this.contextLost) {
      gl.deleteTexture(this.glyphTex);
      gl.deleteTexture(this.imageTex);
      gl.deleteBuffer(this.instanceBuf);
      gl.deleteVertexArray(this.vao);
      gl.deleteProgram(this.program);
    }
  }
}

export class BurinDomHost {
  constructor({ root, externalRoots = [], callbacks = {} }) {
    this.root = root;
    this.externalRoots = Array.isArray(externalRoots) ? externalRoots : [];
    this.callbacks = callbacks;
    this.nodes = new Map();
    this.islands = new Map();
    this.resizeObserver = null;
    this.focusedNodeId = 0;
    this._applyingFocus = false;
    this._indexExistingDom();
    this._bindEvents();
  }

  _allRoots() {
    return [this.root, ...this.externalRoots].filter(Boolean);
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
          const dataRole = el.getAttribute?.("data-role");
          if (rectAttr && el.style && dataRole !== "panel" && dataRole !== "canvas_island") {
            const parts = rectAttr.split(",").map(Number);
            if (parts.length === 4 && parts[2] > 0 && parts[3] > 0) {
              el.style.boxSizing = "border-box";
              el.style.width = `${parts[2]}px`;
              el.style.height = `${parts[3]}px`;
            }
          }
          if (el.tagName === "CANVAS" || el.hasAttribute("data-burin-island-id")) {
            this._registerIsland(id, el);
          }
        }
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

  _cleanupSubtree(rootId, el) {
    if (typeof el.querySelectorAll === "function") {
      for (const desc of el.querySelectorAll("[data-node-id]")) {
        const did = Number(desc.getAttribute("data-node-id"));
        if (Number.isFinite(did) && did > 0) {
          if (this.islands.has(did)) {
            this.resizeObserver?.unobserve(desc);
            this.islands.delete(did);
            this.callbacks.onUnmountIsland?.(did);
          }
          this.nodes.delete(did);
        }
      }
    }
    if (this.islands.has(rootId)) {
      this.resizeObserver?.unobserve(el);
      this.islands.delete(rootId);
      this.callbacks.onUnmountIsland?.(rootId);
    }
    this.nodes.delete(rootId);
  }

  _configureElementForRole(el, nodeId, role) {
    el.setAttribute("data-node-id", String(nodeId));
    if (ROLE_NAME[role]) el.setAttribute("data-role", ROLE_NAME[role]);
    if (role === 2) el.setAttribute("role", "switch");
    else if (typeof el.removeAttribute === "function") el.removeAttribute("role");
    if (role === 8) {
      if (!el.hasAttribute("href")) el.setAttribute("href", "#");
    } else if (typeof el.removeAttribute === "function") {
      el.removeAttribute("href");
    }
    if (role === 9) el.setAttribute("type", "text");
    else if (typeof el.removeAttribute === "function") el.removeAttribute("type");
    if (role === 10) el.setAttribute("data-burin-island-id", String(nodeId));
    else if (typeof el.removeAttribute === "function") el.removeAttribute("data-burin-island-id");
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

  applyPatchBuffer(bytes, opts = {}) {
    const patches = decodePatchBuffer(bytes);
    let applied = 0;
    let resynced = false;
    for (const p of patches) {
      applied += 1;
      if (p.op === OP_RESYNC) {
        resynced = true;
        this.callbacks.onResync?.();
        continue;
      }
      if (resynced && p.op !== OP_PUSH_ROUTE && p.op !== OP_REPLACE_ROUTE) {
        continue;
      }
      this._applyOne(p, opts);
    }
    return applied;
  }

  _applyOne({ op, role, nodeId, parentId, surfaceId, rect, flags, text }, opts = {}) {
    switch (op) {
      case OP_INSERT_NODE: {
        let el = this.nodes.get(nodeId);
        const targetParent =
          (parentId > 0 ? this.nodes.get(parentId) : null) ||
          (surfaceId > 0 ? this._findOrCreateSurfaceSection(surfaceId, parentId === 0 ? nodeId : 0) : null) ||
          (typeof this.root.querySelector === "function" ? this.root.querySelector("main") : null) ||
          this.root;
        const desiredTag = (ROLE_TAG[role] || "div").toUpperCase();
        if (el && (el.tagName !== desiredTag || el.getAttribute("data-role") !== (ROLE_NAME[role] || null))) {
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
              const cid = Number(child?.getAttribute?.("data-node-id"));
              if (Number.isFinite(cid) && cid > 0) this._cleanupSubtree(cid, child);
            }
          }
          const parent = el.parent || el.parentNode || targetParent;
          if (typeof el.replaceWith === "function") {
            el.replaceWith(replacement);
          } else if (parent) {
            if (typeof parent.insertBefore === "function") parent.insertBefore(replacement, el);
            el.remove?.();
          }
          if (parentId > 0 && this.nodes.has(parentId) && (replacement.parent || replacement.parentNode) !== targetParent) {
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
          const curParent = el.parent || el.parentNode;
          if (curParent && curParent !== targetParent && ((parentId > 0 && this.nodes.has(parentId)) || (parentId === 0 && surfaceId > 0))) {
            targetParent.appendChild(el);
          }
        }
        if (role === 9) {
          if (el.value !== text) el.value = text;
        } else if (role !== 10) {
          this._setNodeText(el, text);
        }
        if (role === 2) {
          el.setAttribute("aria-checked", (flags & PATCH_FLAG_CHECKED) ? "true" : "false");
        } else if (typeof el.removeAttribute === "function") {
          el.removeAttribute("aria-checked");
        }
        if (rect[2] > 0 && rect[3] > 0) {
          el.setAttribute("data-rect", `${rect[0].toFixed(1)},${rect[1].toFixed(1)},${rect[2].toFixed(1)},${rect[3].toFixed(1)}`);
          if (el.style && role !== 0 && role !== 10) {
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
          if (el.tagName === "INPUT") { if (el.value !== text) el.value = text; }
          else this._setNodeText(el, text);
        }
        break;
      }
      case OP_SET_CHECKED: {
        const el = this.nodes.get(nodeId);
        if (el) el.setAttribute("aria-checked", (flags & PATCH_FLAG_CHECKED) ? "true" : "false");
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
          if (el.style && rect[2] > 0 && rect[3] > 0) {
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
        if (el) this._registerIsland(nodeId, el);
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
