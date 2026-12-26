// Browser runtime for pages written by src/web_app.zig, which documents every Wasm export and
// both record layouts. This file moves bytes and performs browser effects. Decisions stay in Wasm.

export const OVERLAY_RECT_SIZE = 36;
export const EFFECT_COMMAND_SIZE = 48;
export const MAX_FIELD_SLOTS = 32;
export const MAX_URL_LEN = 2048;
export const MAX_EFFECTS = 16;
export const MAX_RANDOM_BYTES = 65536;
export const COMPANION_CALL_PREFIX = "burin_companion_call_";

export const OVERLAY_FOCUS = 1 << 0;
export const OVERLAY_DISABLED = 1 << 1;
export const OVERLAY_CLEAR = 1 << 2;

export const EFFECT_CROSS_ORIGIN = 1 << 0;
export const EFFECT_TO_COMPANION = 1 << 1;
export const EFFECT_WIPE_BODY = 1 << 2;
export const EFFECT_LOCK_ON_BLUR = 1 << 3;

export const EffectOp = Object.freeze({
  none: 0,
  http_fetch: 1,
  random_bytes: 2,
  sha256_digest: 3,
  file_download: 4,
  open_file_picker: 5,
  clipboard_write: 6,
  idle_timer_config: 7,
  companion_call: 8,
});
export const HttpMethod = Object.freeze({ get: 0, post: 1, put: 2, patch: 3, delete: 4, head: 5 });
export const EffectOutcome = Object.freeze({ ok: 0, rejected: 1, failed: 2, too_large: 3, cancelled: 4 });
export const LockReason = Object.freeze({ explicit: 0, pagehide: 1, blur: 2, idle: 3, dispose: 4 });

const METHOD_NAMES = Object.keys(HttpMethod).map((name) => name.toUpperCase());
const CURSORS = ["default", "pointer", "text", "ew-resize", "ns-resize", "grab", "grabbing", "crosshair", "not-allowed"];
const COMPANION_BYTES_OPS = new Set([
  EffectOp.http_fetch, EffectOp.random_bytes, EffectOp.sha256_digest, EffectOp.open_file_picker,
]);
const MAX_META_LEN = 16384;
const MAX_HEADERS = 64;
const MAX_COORDINATE = 1e6;
const MAX_TIMEOUT_MS = 0x7fffffff;
const MAX_FRAME_MS = 250;
const DOWNLOAD_URL_MS = 10000;
const DESCRIPTOR_SIZE = 24;
const INSTANCE_SIZE = 128;
const CLEAR_RGBA = [0, 0, 0, 0];

const encoder = new TextEncoder();
const strictDecoder = new TextDecoder("utf-8", { fatal: true });

class EffectError extends Error {
  constructor(outcome, message) {
    super(message);
    this.outcome = outcome;
  }
}
const reject = (message) => { throw new EffectError(EffectOutcome.rejected, message); };
const tooLarge = (message) => { throw new EffectError(EffectOutcome.too_large, message); };

/** Resolves an http(s) URL, on the origin of `base` unless `crossOrigin` is set. */
export function resolveUrl(raw, base, crossOrigin = false) {
  if (typeof raw !== "string" || raw.length === 0 || raw.length > MAX_URL_LEN || /[^!-~]|["'<>\\`]/.test(raw)) {
    throw new TypeError("Unsafe URL");
  }
  const url = new URL(raw, base);
  if ((url.protocol !== "https:" && url.protocol !== "http:") || url.username || url.password) throw new TypeError("Unsafe URL");
  if (!crossOrigin && url.origin !== new URL(base).origin) throw new TypeError("Cross-origin URL");
  return url.href;
}

/** A view of Wasm memory, or null when the range is not inside it. Growth detaches the view. */
function bytesAt(wasm, ptr, len) {
  const size = wasm.memory.buffer.byteLength;
  return len <= size && ptr <= size - len ? new Uint8Array(wasm.memory.buffer, ptr, len) : null;
}

function requireBytes(wasm, ptr, len) {
  const bytes = bytesAt(wasm, ptr, len);
  if (!bytes) throw new RangeError("Wasm range is outside its memory");
  return bytes;
}

/** The fixed buffer behind `<name>_ptr` and `<name>_cap`, or null unless the module exports both. */
function bufferOf(wasm, name) {
  const ptrFn = wasm[`${name}_ptr`];
  const capFn = wasm[`${name}_cap`];
  if (typeof ptrFn !== "function" || typeof capFn !== "function") return null;
  return requireBytes(wasm, ptrFn() >>> 0, capFn() >>> 0);
}

/** The buffer that the host fills. Empty when the module has none. */
const inputOf = (wasm, isCompanion) =>
  bufferOf(wasm, isCompanion ? "burin_companion_input" : "burin_app_input") ?? new Uint8Array(0);

export function decodeOverlayRect(view, offset) {
  return {
    slotIndex: view.getUint16(offset, true),
    visible: view.getUint8(offset + 2) !== 0,
    flags: view.getUint8(offset + 3),
    x: view.getFloat32(offset + 4, true),
    y: view.getFloat32(offset + 8, true),
    w: view.getFloat32(offset + 12, true),
    h: view.getFloat32(offset + 16, true),
    fontSize: view.getFloat32(offset + 20, true),
  };
}

export function decodeEffectCommand(view, offset) {
  const slice = (at) => ({ ptr: view.getUint32(offset + at, true), len: view.getUint32(offset + at + 4, true) });
  return {
    op: view.getUint8(offset),
    flags: view.getUint8(offset + 1),
    method: view.getUint8(offset + 2),
    requestId: view.getUint32(offset + 4, true),
    slotIndex: view.getUint16(offset + 8, true),
    value: view.getUint32(offset + 12, true),
    target: slice(16),
    meta: slice(24),
    body: slice(32),
  };
}

function parseHeaders(text) {
  const headers = new Headers();
  const lines = text.split("\n").filter((line) => line.length > 0);
  if (lines.length > MAX_HEADERS) reject("Too many headers");
  for (const line of lines) {
    const colon = line.indexOf(":");
    if (colon <= 0) reject("Malformed header");
    try {
      headers.append(line.slice(0, colon), line.slice(colon + 1).trim());
    } catch {
      reject("Malformed header");
    }
  }
  return headers;
}

/** Reads at most `limit` bytes and cancels a longer response. */
async function readBounded(response, limit) {
  if (!response.body) return new Uint8Array(0);
  const reader = response.body.getReader();
  const out = new Uint8Array(limit);
  let length = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read();
      if (done) return out.subarray(0, length);
      if (value.length > limit - length) tooLarge("Response exceeds its limit");
      out.set(value, length);
      length += value.length;
      value.fill(0);
    }
  } catch (error) {
    out.fill(0);
    reader.cancel().catch(() => {});
    throw error;
  }
}

function collectSlots(fields) {
  const slots = Array.from(fields.querySelectorAll("[data-burin-slot]"));
  if (slots.length > MAX_FIELD_SLOTS) throw new RangeError("Too many field slots");
  slots.forEach((el, i) => {
    if (el.getAttribute("data-burin-slot") !== String(i)) throw new RangeError("Field slots are out of order");
  });
  return slots;
}

const isCompanionSlot = (el) => el.hasAttribute("data-burin-companion");
const canReceive = (companion) => typeof companion?.burin_companion_receive === "function";

function clearSlotElement(el) {
  if (el.type === "checkbox") el.checked = false;
  else el.value = "";
}

export class BurinAppHost {
  #abort = new AbortController();
  #resize = null;
  #raf = 0;
  #lastFrame = null;
  #scale = 0;
  #width = 0;
  #height = 0;
  #atlasGenerations = [-1, -1];
  #overlays = [];
  // Work that started before a lock must not hand its bytes to the companion after it.
  #epoch = 0;
  #pick = null;
  #downloads = new Map();
  #idleMs = 0;
  #idleTimer = null;
  #lastInput = 0;
  #lockOnBlur = false;
  #trapped = false;

  /** `app` and `companion` are Wasm instance exports. `dom` is the burin_dom.mjs module. */
  constructor({ app, companion = null, dom, canvas, mirror, fields, onError = (error) => console.error(error) }) {
    if (companion && companion.memory.buffer === app.memory.buffer) throw new TypeError("The companion must have its own memory");
    this.app = app;
    this.companion = companion;
    this.canvas = canvas;
    this.onError = onError;
    this.disposed = false;
    this.slots = collectSlots(fields);
    this.island = new dom.BurinWebGL2Island(canvas, app);
    this.dom = new dom.BurinDomHost({
      root: mirror,
      callbacks: {
        onClick: (id) => this.#guard(() => app.burin_wasm_etch_invoke_node?.(id)),
        onFocus: (id) => this.#guard(() => app.burin_wasm_etch_focus_node?.(id)),
        onInput: (id, value) => this.#guard(() => this.#sendText(value, (ptr, len) => app.burin_wasm_etch_set_value?.(id, ptr, len))),
        onRouteChange: (route) => this.#guard(() => this.#sendText(route, (ptr, len) => app.burin_wasm_etch_navigate?.(ptr, len))),
        onPatchError: (error) => this.onError(error),
      },
    });
    this.#listen(mirror, fields);
  }

  /** Throws after a complete `dispose` when the app module refuses to start. */
  start() {
    try {
      this.#measure();
      if ((this.app.burin_wasm_init?.(Math.round(this.#width), Math.round(this.#height)) ?? 0) !== 0) {
        throw new Error("The app module refused to start");
      }
      this.app.burin_app_resize?.(this.#width, this.#height, this.#scale);
    } catch (error) {
      this.#trapped = true;
      this.dispose();
      throw error;
    }
    this.#resize = new ResizeObserver(() => this.#guard(() => this.#fit()));
    this.#resize.observe(this.canvas);
    this.#raf = requestAnimationFrame(this.#tick);
  }

  /** Runs one frame. `start` calls it on every animation frame. */
  frame(now) {
    if (this.disposed) return;
    const { app } = this;
    if (globalThis.devicePixelRatio !== undefined && this.#clampedScale() !== this.#scale) this.#fit();
    const elapsedMs = Math.min(MAX_FRAME_MS, Math.max(0, now - (this.#lastFrame ?? now)));
    this.#lastFrame = now;
    const count = app.burin_wasm_etch_island_step?.(this.#width, this.#height, BigInt(Math.round(elapsedMs * 1e6))) >>> 0;
    this.#uploadAtlas(0, "burin_app_glyph_atlas_ptr", 1);
    this.#uploadAtlas(1, "burin_app_image_atlas_ptr", 4);
    if (app.burin_wasm_etch_island_instances_ptr) {
      const instances = requireBytes(app, app.burin_wasm_etch_island_instances_ptr() >>> 0, count * INSTANCE_SIZE);
      this.island.tryDrawInstances(this.#width, this.#height, instances, CLEAR_RGBA);
    }
    const patchLen = app.burin_wasm_etch_drain_dom_patches?.() >>> 0;
    if (patchLen > 0) this.dom.applyPatchBuffer(requireBytes(app, app.burin_wasm_dom_patch_buf_ptr() >>> 0, patchLen));
    if (app.burin_wasm_cursor_kind) this.canvas.style.cursor = CURSORS[app.burin_wasm_cursor_kind()] ?? "default";
    this.placeOverlays();
    this.pumpEffects();
  }

  /** Applies the app's `OverlayRect` table. Records for undeclared slots are ignored. */
  placeOverlays() {
    const { app, slots } = this;
    if (!app.burin_app_overlay_ptr || !app.burin_app_overlay_count) return;
    const count = Math.min(app.burin_app_overlay_count() >>> 0, MAX_FIELD_SLOTS);
    const table = requireBytes(app, app.burin_app_overlay_ptr() >>> 0, count * OVERLAY_RECT_SIZE);
    const view = new DataView(table.buffer, table.byteOffset, table.byteLength);
    const next = new Array(slots.length).fill(null);
    for (let i = 0; i < count; i++) {
      const rect = decodeOverlayRect(view, i * OVERLAY_RECT_SIZE);
      const numbers = [rect.x, rect.y, rect.w, rect.h, rect.fontSize];
      if (rect.slotIndex >= slots.length || !numbers.every((n) => Math.abs(n) <= MAX_COORDINATE)) continue;
      if (rect.w < 0 || rect.h < 0 || rect.fontSize <= 0) continue;
      next[rect.slotIndex] = rect;
    }
    slots.forEach((el, i) => this.#placeOverlay(el, next[i], i));
  }

  /** Copies and acknowledges every queued `EffectCommand`, then performs them. */
  pumpEffects() {
    const { app } = this;
    const count = app.burin_app_effects_count?.() >>> 0;
    if (count === 0) return;
    if (count > MAX_EFFECTS) throw new RangeError("Too many effects");
    const table = requireBytes(app, app.burin_app_effects_ptr() >>> 0, count * EFFECT_COMMAND_SIZE);
    const view = new DataView(table.buffer, table.byteOffset, table.byteLength);
    const commands = Array.from({ length: count }, (_, i) => this.#copyCommand(decodeEffectCommand(view, i * EFFECT_COMMAND_SIZE)));
    for (const { source, wipe } of commands) if (wipe) source?.fill(0);
    app.burin_app_effects_ack?.(count);
    for (const { command } of commands) this.#perform(command);
  }

  /** Clears secret fields, wipes the companion, and tells the app why. */
  lock(reason = LockReason.explicit) {
    if (this.disposed) return;
    this.#epoch += 1;
    for (const el of this.slots) if (isCompanionSlot(el) || el.type === "password") clearSlotElement(el);
    try {
      this.companion?.burin_companion_wipe?.();
    } finally {
      try {
        if (this.companion) this.#wipeCompanionBuffers();
        inputOf(this.app, false).fill(0);
      } finally {
        if (!this.#trapped) this.app.burin_app_lock?.(reason);
      }
    }
  }

  dispose() {
    if (this.disposed) return;
    try {
      this.lock(LockReason.dispose);
    } catch (error) {
      this.onError(error);
    }
    // Nothing calls the companion again, so its whole memory can go.
    if (this.companion) new Uint8Array(this.companion.memory.buffer).fill(0);
    this.disposed = true;
    cancelAnimationFrame(this.#raf);
    clearTimeout(this.#idleTimer);
    this.#idleTimer = null;
    this.#resize?.disconnect();
    this.#abort.abort();
    this.#settlePick(null);
    for (const [url, timer] of this.#downloads) {
      clearTimeout(timer);
      URL.revokeObjectURL(url);
    }
    this.#downloads.clear();
    this.island.destroy();
    this.dom.destroy();
  }

  // A trap leaves the app's state unknown, so the host stops and does not call the app again.
  #guard(run) {
    if (this.disposed) return undefined;
    try {
      return run();
    } catch (error) {
      this.#fail(error);
      return undefined;
    }
  }

  #fail(error) {
    this.#trapped = true;
    this.onError(error);
    this.dispose();
  }

  #tick = (now) => {
    this.#guard(() => this.frame(now));
    if (!this.disposed) this.#raf = requestAnimationFrame(this.#tick);
  };

  #clampedScale() {
    return Math.max(1, Math.min(4, globalThis.devicePixelRatio || 1));
  }

  #measure() {
    this.#scale = this.#clampedScale();
    this.#width = Math.max(1, this.canvas.clientWidth);
    this.#height = Math.max(1, this.canvas.clientHeight);
    const width = Math.round(this.#width * this.#scale);
    const height = Math.round(this.#height * this.#scale);
    if (this.canvas.width !== width) this.canvas.width = width;
    if (this.canvas.height !== height) this.canvas.height = height;
  }

  #fit() {
    this.#measure();
    this.app.burin_app_resize?.(this.#width, this.#height, this.#scale);
  }

  #uploadAtlas(index, name, channels) {
    const { app, island } = this;
    if (!app[name]) return;
    const raw = requireBytes(app, app[name]() >>> 0, DESCRIPTOR_SIZE);
    const view = new DataView(raw.buffer, raw.byteOffset, raw.byteLength);
    const [ptr, byteLen, width, height, depth, generation] = Array.from({ length: 6 }, (_, i) => view.getUint32(i * 4, true));
    if (generation === this.#atlasGenerations[index]) return;
    if (depth !== channels || byteLen !== width * height * channels) throw new RangeError("Malformed atlas descriptor");
    const pixels = requireBytes(app, ptr, byteLen);
    if (channels === 1) island.uploadGlyphAtlasR8(width, height, pixels);
    else island.uploadImageAtlasRgba(width, height, pixels);
    this.#atlasGenerations[index] = generation;
  }

  #placeOverlay(el, rect, index) {
    const last = this.#overlays[index];
    this.#overlays[index] = rect;
    const visible = Boolean(rect?.visible);
    if (el.hidden === visible) el.hidden = !visible;
    if (!rect) return;
    // A hidden record is remembered but never styled, so becoming visible always applies it.
    if (visible && (!last?.visible || ["x", "y", "w", "h", "fontSize"].some((key) => rect[key] !== last[key]))) {
      el.style.transform = `translate(${rect.x}px,${rect.y}px)`;
      el.style.width = `${rect.w}px`;
      el.style.height = `${rect.h}px`;
      el.style.fontSize = `${rect.fontSize}px`;
    }
    const disabled = (rect.flags & OVERLAY_DISABLED) !== 0;
    if (el.disabled !== disabled) el.disabled = disabled;
    const rising = rect.flags & ~(last?.flags ?? 0);
    if ((rising & OVERLAY_CLEAR) !== 0) clearSlotElement(el);
    if ((rising & OVERLAY_FOCUS) !== 0) el.focus();
  }

  #listen(mirror, fields) {
    const { app, canvas } = this;
    const { signal } = this.#abort;
    const on = (target, type, run, options = {}) =>
      target.addEventListener(type, (ev) => this.#guard(() => run(ev)), { signal, ...options });
    // Effects that need a user gesture must start inside its event.
    const input = (target, type, run, options) => on(target, type, (ev) => { run(ev); this.pumpEffects(); }, options);

    for (const type of ["pointerdown", "pointermove", "wheel", "keydown", "input"]) {
      on(window, type, () => this.#noteInput(), { capture: true, passive: true });
    }
    on(window, "pagehide", () => this.lock(LockReason.pagehide));
    on(window, "blur", () => {
      if (!this.#lockOnBlur) return;
      // Opening the file dialog takes the focus once by itself.
      if (this.#pick && !this.#pick.blurred) this.#pick.blurred = true;
      else this.lock(LockReason.blur);
    });

    input(canvas, "pointerdown", (ev) => {
      canvas.setPointerCapture?.(ev.pointerId);
      app.burin_wasm_pointer_down?.(ev.offsetX, ev.offsetY);
    });
    on(canvas, "pointermove", (ev) => app.burin_wasm_pointer_move?.(ev.offsetX, ev.offsetY));
    input(canvas, "pointerup", () => app.burin_wasm_pointer_up?.());
    on(canvas, "pointercancel", () => app.burin_wasm_pointer_up?.());
    on(canvas, "wheel", (ev) => {
      ev.preventDefault();
      const unit = ev.deltaMode === 1 ? 16 : ev.deltaMode === 2 ? this.#height : 1;
      app.burin_wasm_wheel?.(ev.deltaY * unit);
    }, { passive: false });
    input(window, "keydown", (ev) => this.#sendKey(ev, true, mirror, fields));
    input(window, "keyup", (ev) => this.#sendKey(ev, false, mirror, fields));
    input(mirror, "click", () => {});

    this.slots.forEach((el, index) => {
      if (el.type === "file") {
        on(el, "change", () => (this.#pick?.el === el ? this.#settlePick(el.files?.[0] ?? null) : this.#sendChosenFile(el, index)));
        on(el, "cancel", () => { if (this.#pick?.el === el) this.#settlePick(null); });
      } else {
        input(el, "input", () => this.#sendField(el, index));
      }
    });
  }

  #sendKey(ev, down, mirror, fields) {
    const { app } = this;
    if (ev.isComposing || mirror.contains(ev.target)) return;
    // A field keeps its own keys, except the two that forms and dialogs act on.
    if (fields.contains(ev.target)) {
      if (ev.key !== "Escape" && (ev.key !== "Enter" || ev.target.tagName === "TEXTAREA")) return;
    }
    const modifiers = (ev.shiftKey ? 1 : 0) | (ev.ctrlKey ? 2 : 0) | (ev.altKey ? 4 : 0) | (ev.metaKey ? 8 : 0);
    if (app.burin_app_key?.(ev.keyCode, down ? 1 : 0, modifiers)) {
      ev.preventDefault();
      return;
    }
    if (!down || (modifiers & ~1) !== 0) return;
    if (ev.key === "Enter") app.burin_wasm_key_enter?.();
    else if (ev.key === "Backspace") app.burin_wasm_key_backspace?.();
    else if (/^[ -~]$/.test(ev.key)) app.burin_wasm_key_char?.(ev.key.charCodeAt(0));
  }

  #sendText(text, call) {
    const buffer = inputOf(this.app, false);
    const { read, written } = encoder.encodeInto(text, buffer);
    if (read === text.length) call(buffer.byteOffset, written);
    else this.onError(new RangeError("Text exceeds the input buffer"));
    inputOf(this.app, false).fill(0, 0, written);
  }

  // Encodes straight into the receiving module, so no other copy of a secret is left to clear.
  #sendField(el, index) {
    const isCompanion = isCompanionSlot(el);
    const wasm = isCompanion ? this.companion : this.app;
    if (isCompanion && !canReceive(wasm)) throw new Error("A secret field needs a companion that receives it");
    const buffer = inputOf(wasm, isCompanion);
    let length = 0;
    if (el.type === "checkbox") {
      if (buffer.length > 0) buffer[0] = el.checked ? 1 : 0;
      length = Math.min(1, buffer.length);
    } else {
      const { read, written } = encoder.encodeInto(el.value, buffer);
      length = written;
      if (read !== el.value.length) {
        buffer.fill(0, 0, written);
        this.onError(new RangeError("Field text exceeds the input buffer"));
        return;
      }
    }
    this.#announce(wasm, isCompanion, EffectOp.none, index, length);
  }

  #announce(wasm, isCompanion, op, index, length) {
    try {
      if (isCompanion) wasm.burin_companion_receive(op, index, length);
      else wasm.burin_app_field_input?.(index, length);
    } finally {
      inputOf(wasm, isCompanion).fill(0, 0, length);
    }
  }

  async #sendChosenFile(el, index) {
    const isCompanion = isCompanionSlot(el);
    const wasm = isCompanion ? this.companion : this.app;
    const epoch = this.#epoch;
    let bytes = null;
    try {
      if (!el.files?.[0]) return;
      if (isCompanion && !canReceive(wasm)) throw new Error("A secret field needs a companion that receives it");
      bytes = await this.#readFile(el, el.files[0], inputOf(wasm, isCompanion).length);
      if (this.disposed || (isCompanion && epoch !== this.#epoch)) return;
      this.#guard(() => {
        inputOf(wasm, isCompanion).set(bytes);
        this.#announce(wasm, isCompanion, EffectOp.none, index, bytes.length);
      });
    } catch (error) {
      this.onError(error);
    } finally {
      bytes?.fill(0);
    }
  }

  async #readFile(el, file, capacity) {
    const declared = Number(el.getAttribute("data-burin-max-bytes") ?? capacity);
    if (file.size > Math.min(capacity, declared)) tooLarge("File exceeds its limit");
    const bytes = new Uint8Array(await file.arrayBuffer());
    // Choosing the same file again must raise another change event.
    el.value = "";
    return bytes;
  }

  #settlePick(file) {
    const pick = this.#pick;
    this.#pick = null;
    pick?.resolve(file);
  }

  // Undecodable text or a bad range rejects that command, never the whole queue.
  #copyCommand(raw) {
    const command = { ...raw, target: "", meta: "", body: new Uint8Array(0), error: null };
    let source = null;
    try {
      const { target, meta, body } = raw;
      // The body comes first, so a command with bad text still has its body wiped.
      source = requireBytes(this.app, body.ptr, body.len);
      if (target.len > MAX_URL_LEN || meta.len > MAX_META_LEN) tooLarge("Command text exceeds its limit");
      command.target = strictDecoder.decode(requireBytes(this.app, target.ptr, target.len));
      command.meta = strictDecoder.decode(requireBytes(this.app, meta.ptr, meta.len));
      command.body = source.slice();
    } catch (error) {
      command.error = error instanceof EffectError ? error : new EffectError(EffectOutcome.rejected, String(error));
    }
    return { command, source, wipe: (raw.flags & EFFECT_WIPE_BODY) !== 0 };
  }

  async #perform(command) {
    const epoch = this.#epoch;
    let outcome = EffectOutcome.ok;
    let result = {};
    try {
      if (command.error) throw command.error;
      if (this.#toCompanion(command) && (!canReceive(this.companion) || !COMPANION_BYTES_OPS.has(command.op))) reject("No companion for this effect");
      result = (await this.#run(command)) ?? {};
    } catch (error) {
      outcome = error instanceof EffectError ? error.outcome : EffectOutcome.failed;
    } finally {
      command.body.fill(0);
    }
    this.#guard(() => this.#complete(command, outcome, result, epoch));
    result.bytes?.fill(0);
  }

  // A secret slot keeps its files from the app, whatever the command says.
  #toCompanion(command) {
    if ((command.flags & EFFECT_TO_COMPANION) !== 0) return true;
    const slot = command.op === EffectOp.open_file_picker ? this.slots[command.slotIndex] : null;
    return Boolean(slot && isCompanionSlot(slot));
  }

  #complete(command, outcome, { value = 0, bytes = null }, epoch) {
    let length = 0;
    const isCompanion = this.#toCompanion(command);
    // Nothing goes to or comes from the companion across a lock.
    const usesCompanion = isCompanion || command.op === EffectOp.companion_call;
    if (outcome === EffectOutcome.ok && usesCompanion && epoch !== this.#epoch) outcome = EffectOutcome.cancelled;
    if (outcome === EffectOutcome.ok && bytes) {
      const wasm = isCompanion ? this.companion : this.app;
      const buffer = inputOf(wasm, isCompanion);
      if (bytes.length > buffer.length) outcome = EffectOutcome.too_large;
      else {
        buffer.set(bytes);
        if (isCompanion) this.#announce(wasm, true, command.op, command.slotIndex, bytes.length);
        else length = bytes.length;
      }
    }
    try {
      this.app.burin_app_effect_done?.(command.requestId, outcome, outcome === EffectOutcome.ok ? value : 0, length);
    } finally {
      inputOf(this.app, false).fill(0, 0, length);
    }
  }

  #capacity(command) {
    const isCompanion = this.#toCompanion(command);
    return inputOf(isCompanion ? this.companion : this.app, isCompanion).length;
  }

  #run(command) {
    switch (command.op) {
      case EffectOp.http_fetch: return this.#fetch(command);
      case EffectOp.random_bytes: return this.#random(command);
      case EffectOp.sha256_digest: return this.#digest(command);
      case EffectOp.file_download: return this.#download(command);
      case EffectOp.open_file_picker: return this.#pickFile(command);
      case EffectOp.clipboard_write: return this.#writeClipboard(command);
      case EffectOp.idle_timer_config: return this.#configureIdle(command);
      case EffectOp.companion_call: return this.#callCompanion(command);
      default: return reject("Unknown effect");
    }
  }

  async #fetch(command) {
    const crossOrigin = (command.flags & EFFECT_CROSS_ORIGIN) !== 0;
    const method = METHOD_NAMES[command.method] ?? reject("Unknown method");
    let url;
    try {
      url = resolveUrl(command.target, location.href, crossOrigin);
    } catch (error) {
      reject(error.message);
    }
    const hasBody = method !== "GET" && method !== "HEAD";
    if (!hasBody && command.body.length > 0) reject("This method has no body");
    const capacity = this.#capacity(command);
    const response = await fetch(url, {
      method,
      headers: parseHeaders(command.meta),
      body: hasBody ? command.body : undefined,
      // `same-origin` also refuses a redirect to another origin.
      mode: crossOrigin ? "cors" : "same-origin",
      credentials: crossOrigin ? "omit" : "same-origin",
      signal: this.#abort.signal,
    });
    return { value: response.status, bytes: await readBounded(response, Math.min(command.value || capacity, capacity)) };
  }

  #random(command) {
    if (command.value === 0 || command.value > MAX_RANDOM_BYTES) reject("Random byte count is out of range");
    if (command.value > this.#capacity(command)) tooLarge("Random bytes exceed the input buffer");
    return { value: command.value, bytes: crypto.getRandomValues(new Uint8Array(command.value)) };
  }

  async #digest(command) {
    return { value: 32, bytes: new Uint8Array(await crypto.subtle.digest("SHA-256", command.body)) };
  }

  #download(command) {
    if (command.target.length === 0 || /[\u0000-\u001f\u007f/\\]/.test(command.target)) reject("Unsafe file name");
    const url = URL.createObjectURL(new Blob([command.body], { type: command.meta || "application/octet-stream" }));
    this.#downloads.set(url, setTimeout(() => {
      this.#downloads.delete(url);
      URL.revokeObjectURL(url);
    }, DOWNLOAD_URL_MS));
    const link = document.createElement("a");
    link.href = url;
    link.download = command.target;
    link.click();
  }

  async #pickFile(command) {
    const el = this.slots[command.slotIndex];
    if (el?.type !== "file") reject("Not a file slot");
    // A click that the browser ignores raises no event, so it would leave the request pending.
    if (el.disabled) reject("The file slot is disabled");
    const hasShowPicker = typeof el.showPicker === "function";
    if (!hasShowPicker && globalThis.navigator?.userActivation?.isActive === false) reject("A file picker needs a user gesture");
    this.#settlePick(null);
    const file = await new Promise((resolve) => {
      this.#pick = { el, resolve, blurred: false };
      try {
        if (hasShowPicker) el.showPicker();
        else el.click();
      } catch {
        this.#pick = null;
        reject("The browser refused the file picker");
      }
    });
    if (!file) throw new EffectError(EffectOutcome.cancelled, "No file chosen");
    const bytes = await this.#readFile(el, file, this.#capacity(command));
    return { value: bytes.length, bytes };
  }

  async #writeClipboard(command) {
    let text;
    try {
      text = strictDecoder.decode(command.body);
    } catch {
      reject("Clipboard text is not UTF-8");
    }
    await navigator.clipboard.writeText(text);
  }

  #configureIdle(command) {
    if (command.value > MAX_TIMEOUT_MS) reject("Idle timeout is out of range");
    this.#idleMs = command.value;
    this.#lockOnBlur = (command.flags & EFFECT_LOCK_ON_BLUR) !== 0;
    clearTimeout(this.#idleTimer);
    this.#idleTimer = null;
    this.#lastInput = Date.now();
    if (this.#idleMs > 0) this.#armIdle(this.#idleMs);
  }

  #armIdle(delay) {
    this.#idleTimer = setTimeout(() => {
      this.#idleTimer = null;
      this.#guard(() => {
        if (this.#idleExpired()) this.lock(LockReason.idle);
        else this.#armIdle(this.#idleMs - (Date.now() - this.#lastInput));
      });
    }, delay);
  }

  // A clock that moved backwards counts as expired.
  #idleExpired() {
    const elapsed = Date.now() - this.#lastInput;
    return elapsed < 0 || elapsed >= this.#idleMs;
  }

  // Timers stop while a computer sleeps, so the first input afterwards also checks the clock.
  #noteInput() {
    if (this.#idleMs === 0) return;
    if (this.#idleTimer !== null && this.#idleExpired()) {
      clearTimeout(this.#idleTimer);
      this.#idleTimer = null;
      this.lock(LockReason.idle);
    }
    this.#lastInput = Date.now();
    if (this.#idleTimer === null) this.#armIdle(this.#idleMs);
  }

  #callCompanion(command) {
    const { companion } = this;
    const run = companion?.[command.target];
    if (!command.target.startsWith(COMPANION_CALL_PREFIX) || typeof run !== "function") reject("Unknown companion call");
    try {
      const input = inputOf(companion, true);
      if (command.body.length > input.length) tooLarge("Companion input exceeds its buffer");
      input.set(command.body);
      const status = run(command.body.length) | 0;
      if (status < 0) return { value: status };
      const output = bufferOf(companion, "burin_companion_output") ?? new Uint8Array(0);
      if (status > output.length || (command.value > 0 && status > command.value)) tooLarge("Companion output exceeds its limit");
      return { value: status, bytes: output.slice(0, status) };
    } finally {
      this.#wipeCompanionBuffers();
    }
  }

  #wipeCompanionBuffers() {
    inputOf(this.companion, true).fill(0);
    bufferOf(this.companion, "burin_companion_output")?.fill(0);
  }
}

async function instantiate(url) {
  const response = await fetch(url, { mode: "same-origin", credentials: "same-origin" });
  if (!response.ok) throw new Error(`Wasm request failed with status ${response.status}`);
  const { instance } = await WebAssembly.instantiate(await response.arrayBuffer(), {});
  if (!(instance.exports.memory instanceof WebAssembly.Memory)) throw new TypeError("The Wasm module exports no memory");
  return instance.exports;
}

function requireElement(selector) {
  const el = document.querySelector(selector);
  if (!el) throw new Error(`The page has no ${selector}`);
  return el;
}

export function readBootConfig(script) {
  return {
    appWasmUrl: script.getAttribute("data-burin-app-wasm"),
    companionWasmUrl: script.getAttribute("data-burin-companion-wasm"),
    domHostUrl: script.getAttribute("data-burin-dom-host"),
  };
}

/** Loads both modules, each with its own memory, and starts the page. */
export async function bootBurinApp({ appWasmUrl, companionWasmUrl = null, domHostUrl = null, onError }) {
  const [appUrl, companionUrl, domUrl] = [appWasmUrl, companionWasmUrl, domHostUrl].map((url, i) =>
    i > 0 && url === null ? null : resolveUrl(url, location.href));
  const [dom, app, companion] = await Promise.all([
    import(domUrl ?? "./burin_dom.mjs"),
    instantiate(appUrl),
    companionUrl ? instantiate(companionUrl) : null,
  ]);
  const host = new BurinAppHost({
    app,
    companion,
    dom,
    canvas: requireElement("[data-burin-canvas]"),
    mirror: requireElement("[data-burin-mirror]"),
    fields: requireElement("[data-burin-fields]"),
    onError,
  });
  host.start();
  return host;
}

if (typeof document !== "undefined") {
  const script = document.querySelector("script[type=module][data-burin-app-wasm]");
  if (script) bootBurinApp(readBootConfig(script)).catch((error) => console.error(error));
}
