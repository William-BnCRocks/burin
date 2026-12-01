export const DOM_PATCH_MAGIC = 0xB0D7;
export const PATCH_SIZE = 128;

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

const ROLE_TAG = {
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

const ROLE_NAME = {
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

export function decodePatchBuffer(bytes) {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const count = Math.floor(bytes.byteLength / PATCH_SIZE);
  const out = [];
  for (let i = 0; i < count; i++) {
    const base = i * PATCH_SIZE;
    const magic = view.getUint16(base + 0, true);
    if (magic !== DOM_PATCH_MAGIC) continue;
    const op = view.getUint8(base + 2);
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
    const textLen = Math.min(92, view.getUint8(base + 33));
    const text = textLen > 0 ? decoder.decode(bytes.subarray(base + 36, base + 36 + textLen)) : "";
    out.push({ op, role, nodeId, parentId, surfaceId, rect, flags, text });
  }
  return out;
}

const DEFAULT_VERT_GLSL = `#version 300 es
precision highp float;
layout(location = 0) in vec4 a_rect;
layout(location = 1) in vec4 a_radii;
layout(location = 2) in vec4 a_fill;
layout(location = 3) in vec4 a_border;
layout(location = 4) in vec4 a_shadow;
layout(location = 5) in vec4 a_clip;
layout(location = 6) in vec4 a_params;
layout(location = 7) in uvec4 a_meta;
uniform vec2 u_viewport;
out vec2 v_local;
out vec2 v_size;
out vec4 v_radii;
out vec4 v_fill;
out vec4 v_border;
out float v_border_w;
void main() {
  vec2 corners[6] = vec2[6](
    vec2(0.0, 0.0), vec2(1.0, 0.0), vec2(1.0, 1.0),
    vec2(0.0, 0.0), vec2(1.0, 1.0), vec2(0.0, 1.0)
  );
  vec2 uv = corners[gl_VertexID];
  vec2 pos = a_rect.xy + uv * a_rect.zw;
  vec2 ndc = (pos / u_viewport) * 2.0 - 1.0;
  gl_Position = vec4(ndc.x, -ndc.y, 0.0, 1.0);
  v_local = uv * a_rect.zw;
  v_size = a_rect.zw;
  v_radii = a_radii;
  v_fill = a_fill;
  v_border = a_border;
  v_border_w = a_params.x;
}`;

const DEFAULT_FRAG_GLSL = `#version 300 es
precision highp float;
in vec2 v_local;
in vec2 v_size;
in vec4 v_radii;
in vec4 v_fill;
in vec4 v_border;
in float v_border_w;
out vec4 out_color;
void main() {
  vec2 half_sz = v_size * 0.5;
  vec2 p = v_local - half_sz;
  float r = min(v_radii.x, min(half_sz.x, half_sz.y));
  vec2 q = abs(p) - (half_sz - vec2(r));
  float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
  float aa = max(fwidth(d), 0.75);
  float fill_a = 1.0 - smoothstep(-aa, aa, d);
  if (fill_a <= 0.001) discard;
  float border_t = v_border_w > 0.0 ? smoothstep(-v_border_w - aa, -v_border_w + aa, d) : 0.0;
  vec4 col = mix(v_fill, v_border, border_t * v_border.a);
  out_color = vec4(col.rgb, col.a * fill_a);
}`;

export class BurinWebGL2Island {
  constructor(canvas, vertexGlsl = DEFAULT_VERT_GLSL, fragmentGlsl = DEFAULT_FRAG_GLSL) {
    const gl = canvas.getContext("webgl2", { alpha: true, antialias: false, premultipliedAlpha: false });
    if (!gl) throw new Error("WebGL2 unavailable");
    this.canvas = canvas;
    this.gl = gl;
    this.program = this._compileProgram(gl, vertexGlsl, fragmentGlsl);
    this.vao = gl.createVertexArray();
    this.instanceBuf = gl.createBuffer();
    this.glyphTex = this._createTexture(gl, gl.TEXTURE0, false);
    this.imageTex = this._createTexture(gl, gl.TEXTURE1, true);
    this.glyphSize = [1024, 1024];
    this.imageSize = [1024, 1024];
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
    const gl = this.gl;
    this.glyphSize = [width, height];
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, this.glyphTex);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.R8, width, height, 0, gl.RED, gl.UNSIGNED_BYTE, r8Bytes);
  }

  uploadImageAtlasRgba(width, height, rgbaBytes) {
    const gl = this.gl;
    this.imageSize = [width, height];
    gl.activeTexture(gl.TEXTURE1);
    gl.bindTexture(gl.TEXTURE_2D, this.imageTex);
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 4);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, width, height, 0, gl.RGBA, gl.UNSIGNED_BYTE, rgbaBytes);
  }

  drawInstances(logicalW, logicalH, instanceBytes, clearRgba = [0.07, 0.08, 0.09, 1.0]) {
    const gl = this.gl;
    const count = Math.floor(instanceBytes.byteLength / 128);
    gl.viewport(0, 0, this.canvas.width, this.canvas.height);
    gl.clearColor(clearRgba[0], clearRgba[1], clearRgba[2], clearRgba[3]);
    gl.clear(gl.COLOR_BUFFER_BIT);
    if (count === 0) return;

    gl.enable(gl.BLEND);
    gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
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
    const gl = this.gl;
    gl.deleteTexture(this.glyphTex);
    gl.deleteTexture(this.imageTex);
    gl.deleteBuffer(this.instanceBuf);
    gl.deleteVertexArray(this.vao);
    gl.deleteProgram(this.program);
  }
}

export class BurinDomHost {
  constructor({ root, callbacks = {} }) {
    this.root = root;
    this.callbacks = callbacks;
    this.nodes = new Map();
    this.islands = new Map();
    this.resizeObserver = null;
    this._indexExistingDom();
    this._bindEvents();
  }

  _indexExistingDom() {
    const els = this.root.querySelectorAll("[data-node-id]");
    for (const el of els) {
      const id = Number(el.getAttribute("data-node-id"));
      if (Number.isFinite(id) && id > 0) {
        this.nodes.set(id, el);
        if (el.tagName === "CANVAS" || el.hasAttribute("data-burin-island-id")) {
          this._registerIsland(id, el);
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

    this._onPopState = () => {
      const fullPath = `${window.location.pathname || "/"}${window.location.search || ""}${window.location.hash || ""}`;
      this.callbacks.onRouteChange?.(fullPath, 0, true);
    };

    this.root.addEventListener("click", this._onClick);
    this.root.addEventListener("input", this._onInput);
    this.root.addEventListener("keydown", this._onKeyDown);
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

  applyPatchBuffer(bytes, opts = {}) {
    const patches = decodePatchBuffer(bytes);
    for (const p of patches) {
      this._applyOne(p, opts);
    }
    return patches.length;
  }

  _applyOne({ op, role, nodeId, parentId, surfaceId, rect, flags, text }, opts = {}) {
    switch (op) {
      case OP_INSERT_NODE: {
        let el = this.nodes.get(nodeId);
        const targetParent =
          this.nodes.get(parentId) ||
          (surfaceId > 0 && typeof this.root.querySelector === "function"
            ? this.root.querySelector(`section[data-surface-id="${surfaceId}"]`) || this.root.querySelector("main")
            : null) ||
          this.root;
        if (!el) {
          el = document.createElement(ROLE_TAG[role] || "div");
          el.setAttribute("data-node-id", String(nodeId));
          if (ROLE_NAME[role]) el.setAttribute("data-role", ROLE_NAME[role]);
          if (role === 2) el.setAttribute("role", "switch");
          if (role === 8) el.setAttribute("href", "#");
          if (role === 9) el.setAttribute("type", "text");
          if (role === 10) el.setAttribute("data-burin-island-id", String(nodeId));
          targetParent.appendChild(el);
          this.nodes.set(nodeId, el);
        } else if (el.parentNode && el.parentNode !== targetParent && parentId > 0 && this.nodes.has(parentId)) {
          targetParent.appendChild(el);
        }
        if (role === 9) {
          if (el.value !== text) el.value = text;
        } else if (role !== 10) {
          this._setNodeText(el, text);
        }
        if (role === 2) {
          el.setAttribute("aria-checked", (flags & 1) ? "true" : "false");
        }
        if (rect[2] > 0 && rect[3] > 0) {
          el.setAttribute("data-rect", `${rect[0].toFixed(1)},${rect[1].toFixed(1)},${rect[2].toFixed(1)},${rect[3].toFixed(1)}`);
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
        if (el) el.setAttribute("aria-checked", (flags & 1) ? "true" : "false");
        break;
      }
      case OP_SET_FOCUS: {
        const el = this.nodes.get(nodeId);
        if (el && typeof document !== "undefined" && document.activeElement !== el) {
          el.focus?.({ preventScroll: false });
        }
        break;
      }
      case OP_SET_RECT: {
        const el = this.nodes.get(nodeId);
        if (el) {
          el.setAttribute("data-rect", `${rect[0].toFixed(1)},${rect[1].toFixed(1)},${rect[2].toFixed(1)},${rect[3].toFixed(1)}`);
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
          if (cur !== text) window.history.pushState({ burin: true }, "", text);
        }
        break;
      }
      case OP_REPLACE_ROUTE: {
        if (!opts.suppressRouteHistory && typeof window !== "undefined" && isSafeHref(text) && text.startsWith("/")) {
          const cur = `${window.location.pathname || "/"}${window.location.search || ""}${window.location.hash || ""}`;
          if (cur !== text) window.history.replaceState({ burin: true }, "", text);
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
        if (!sec && Array.isArray(this.root.children)) {
          sec = this.root.children.find((c) => c.getAttribute?.("data-surface-id") === String(surfaceId)) || null;
        }
        if (sec) {
          this._cleanupSubtree(0, sec);
          sec.remove();
        }
        break;
      }
    }
  }

  destroy() {
    this.root.removeEventListener("click", this._onClick);
    this.root.removeEventListener("input", this._onInput);
    this.root.removeEventListener("keydown", this._onKeyDown);
    if (typeof window !== "undefined") {
      window.removeEventListener("popstate", this._onPopState);
    }
    this.resizeObserver?.disconnect();
    this.islands.clear();
    this.nodes.clear();
  }
}
