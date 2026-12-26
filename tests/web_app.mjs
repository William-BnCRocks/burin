import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { getEventListeners } from "node:events";
import { readFileSync } from "node:fs";
import * as host from "../hosts/web/burin_app.mjs";

const { BurinAppHost, EffectOp, EffectOutcome, HttpMethod, LockReason, resolveUrl } = host;
const ok = EffectOutcome.ok;
const zig = readFileSync(new URL("../src/web_app.zig", import.meta.url), "utf8");
const shim = readFileSync(new URL("../hosts/web/burin_app.mjs", import.meta.url), "utf8");
/** Digests and file reads finish on other threads, so wait for the result and never for a tick. */
async function until(check) {
  const deadline = performance.now() + 10000;
  while (!check()) {
    assert(performance.now() < deadline, `timed out: ${check}`);
    await new Promise((resolve) => setImmediate(resolve));
  }
}
const doneCount = (app) => app.log.filter(([kind]) => kind === "done").length;

// --- Browser fakes -----------------------------------------------------------------------------

const fakeGl = new Proxy({}, {
  get: (_, name) => {
    if (name === "isContextLost") return () => false;
    if (name === "clientWaitSync") return () => 1;
    if (name === "ALREADY_SIGNALED") return 1;
    if (typeof name === "string" && /^[A-Z0-9_]+$/.test(name)) return name.length;
    return () => ({});
  },
});

class FakeElement extends EventTarget {
  constructor(attributes = {}, type = "") {
    super();
    Object.assign(this, { attributes, type, tagName: "INPUT", style: {}, hidden: true, disabled: false, checked: false, value: "" });
    Object.assign(this, { focused: 0, clicked: 0, clientWidth: 800, clientHeight: 600, width: 0, height: 0, children: [] });
  }
  getAttribute(name) { return this.attributes[name] ?? null; }
  hasAttribute(name) { return name in this.attributes; }
  querySelectorAll(selector) { return selector === "[data-burin-slot]" ? this.children : []; }
  querySelector() { return null; }
  contains(other) { return other === this || this.children.includes(other); }
  getContext() { return fakeGl; }
  focus() { this.focused += 1; }
  click() { this.clicked += 1; }
}

const slotSpecs = [["text"], ["password", true], ["file"], ["checkbox"], ["file", true]];
const APP_SLICES = 4096;
const INPUT = 1024;
const INPUT_CAP = 512;
const OUTPUT = 2048;
const EFFECTS = 8192;
const OVERLAYS = 12288;

function fakeModule() {
  return { memory: new WebAssembly.Memory({ initial: 1 }), log: [] };
}
const at = (wasm, ptr, len) => new Uint8Array(wasm.memory.buffer, ptr, len);
const text = (bytes) => new TextDecoder().decode(bytes);
const isZero = (bytes) => bytes.every((byte) => byte === 0);

const live = new Set();

function makeHost({ companion: hasCompanion = true, app: extra = {}, companionExtra = {} } = {}) {
  const app = fakeModule();
  const received = (kind, args, len) => app.log.push([kind, ...args, text(at(app, INPUT, len))]);
  Object.assign(app, {
    queue: 0,
    overlays: 0,
    burin_app_input_ptr: () => INPUT,
    burin_app_input_cap: () => INPUT_CAP,
    burin_app_effects_ptr: () => EFFECTS,
    burin_app_effects_count: () => app.queue,
    burin_app_effects_ack: (count) => { app.queue -= count; },
    burin_app_effect_done: (id, outcome, value, len) => {
      app.last = { id, outcome, value, bytes: at(app, INPUT, len).slice() };
      app.log.push(["done", id, outcome, value, len]);
    },
    burin_app_field_input: (slot, len) => received("field", [slot], len),
    burin_app_lock: (reason) => app.log.push(["lock", reason]),
    burin_app_overlay_ptr: () => OVERLAYS,
    burin_app_overlay_count: () => app.overlays,
  }, extra);
  const companion = hasCompanion ? fakeModule() : null;
  if (companion) {
    Object.assign(companion, {
      burin_companion_input_ptr: () => INPUT,
      burin_companion_input_cap: () => INPUT_CAP,
      burin_companion_output_ptr: () => OUTPUT,
      burin_companion_output_cap: () => 256,
      burin_companion_receive: (op, slot, len) => companion.log.push(["receive", op, slot, text(at(companion, INPUT, len))]),
      burin_companion_wipe: () => companion.log.push(["wipe"]),
      burin_companion_call_upper: (len) => {
        const upper = new TextEncoder().encode(text(at(companion, INPUT, len)).toUpperCase());
        at(companion, OUTPUT, upper.length).set(upper);
        return upper.length;
      },
      burin_companion_call_refuse: () => -7,
      burin_companion_call_trap: () => { throw new WebAssembly.RuntimeError("unreachable"); },
      burin_companion_call_long: () => 257,
    }, companionExtra);
  }
  const canvas = new FakeElement();
  const fields = new FakeElement();
  fields.children = slotSpecs.filter(([, secret]) => hasCompanion || !secret).map(([type, secret], i) =>
    new FakeElement({ "data-burin-slot": String(i), ...(secret ? { "data-burin-companion": "" } : {}) }, type));
  const errors = [];
  const page = new BurinAppHost({ app, companion, dom, canvas, mirror: new FakeElement(), fields, onError: (error) => errors.push(error) });
  live.add(page);
  return { page, app, companion, canvas, fields, slots: page.slots, errors };
}

/** Queues commands the way a Zig app does, then waits for all but the `pending` ones. */
async function effects(rig, ...commands) {
  const { app, page } = rig;
  const view = new DataView(app.memory.buffer);
  let free = APP_SLICES;
  commands.forEach((command, i) => {
    const base = EFFECTS + i * host.EFFECT_COMMAND_SIZE;
    at(app, base, host.EFFECT_COMMAND_SIZE).fill(0);
    view.setUint8(base, command.op);
    view.setUint8(base + 1, command.flags ?? 0);
    view.setUint8(base + 2, command.method ?? 0);
    view.setUint32(base + 4, command.id ?? i + 1, true);
    view.setUint16(base + 8, command.slot ?? 0, true);
    view.setUint32(base + 12, command.value ?? 0, true);
    for (const [offset, name] of [[16, "target"], [24, "meta"], [32, "body"]]) {
      const bytes = typeof command[name] === "string" ? new TextEncoder().encode(command[name]) : command[name] ?? new Uint8Array(0);
      at(app, free, bytes.length).set(bytes);
      view.setUint32(base + offset, command[`${name}Ptr`] ?? free, true);
      view.setUint32(base + offset + 4, command[`${name}Len`] ?? bytes.length, true);
      free += bytes.length;
    }
  });
  const expected = doneCount(app) + commands.filter(({ pending }) => !pending).length;
  app.queue = commands.length;
  page.pumpEffects();
  assert.equal(app.queue, 0, "every command is acknowledged");
  await until(() => doneCount(app) >= expected);
  return app.last;
}

/** Writes overlay record `i` the way a Zig app does. */
function putOverlay(app, i, slot, visible, flags, rect) {
  const view = new DataView(app.memory.buffer);
  const offset = OVERLAYS + i * host.OVERLAY_RECT_SIZE;
  view.setUint16(offset, slot, true);
  view.setUint8(offset + 2, visible);
  view.setUint8(offset + 3, flags);
  rect.forEach((n, k) => view.setFloat32(offset + 4 + k * 4, n, true));
}

const fire = (target, type, props = {}) => target.dispatchEvent(Object.assign(new Event(type, { cancelable: true }), props));

const windowFake = new EventTarget();
globalThis.window = windowFake;
const dom = await import("../hosts/web/burin_dom.mjs");
globalThis.location = { href: "https://app.example/notes", pathname: "/notes", search: "", hash: "" };
windowFake.location = globalThis.location;
let frames = [];
globalThis.requestAnimationFrame = (run) => frames.push(run);
globalThis.cancelAnimationFrame = () => { frames = []; };
let observers = 0;
globalThis.ResizeObserver = class { observe() { observers += 1; } disconnect() { observers -= 1; } };

const originalFetch = globalThis.fetch;
const requests = [];
let respond = () => new Response("");
globalThis.fetch = async (url, options) => {
  // `fetch` copies the body before it returns.
  requests.push({ url, ...options, body: options.body?.slice() });
  return respond(url, options);
};

// --- Contract with src/web_app.zig -------------------------------------------------------------

function zigEnum(name) {
  const body = zig.match(new RegExp(`pub const ${name} = enum\\(u8\\) \\{([\\s\\S]*?)\\n\\};`))[1];
  return Object.fromEntries([...body.matchAll(/^\s+(\w+) = (\d+),/gm)].map(([, key, value]) => [key, Number(value)]));
}
for (const name of ["EffectOp", "HttpMethod", "EffectOutcome", "LockReason"]) {
  assert.deepEqual({ ...host[name] }, zigEnum(name), `${name} matches Zig`);
}
const zigNumber = (name) => {
  const [, value, shift] = zig.match(new RegExp(`pub const ${name}: \\w+ = (\\d+)(?: << (\\d+))?;`));
  return Number(value) << Number(shift ?? 0);
};
for (const name of ["max_field_slots", "max_url_len", "max_effects", "max_random_bytes", "overlay_focus", "overlay_disabled",
  "overlay_clear", "effect_cross_origin", "effect_to_companion", "effect_wipe_body", "effect_lock_on_blur"]) {
  assert.equal(host[name.toUpperCase()], zigNumber(name), `${name} matches Zig`);
}
assert.equal(host.COMPANION_CALL_PREFIX, zig.match(/companion_call_prefix = "(\w+)"/)[1]);

function zigLayout(name) {
  const offsets = Object.fromEntries([...zig.matchAll(new RegExp(`@offsetOf\\(${name}, "(\\w+)"\\) == (\\d+)`, "g"))].map(([, key, value]) => [key, Number(value)]));
  return { size: Number(zig.match(new RegExp(`@sizeOf\\(${name}\\) == (\\d+)`))[1]), offsets };
}
{
  const { size, offsets } = zigLayout("OverlayRect");
  assert.equal(size, host.OVERLAY_RECT_SIZE);
  const view = new DataView(new ArrayBuffer(size + 4));
  view.setUint16(4 + offsets.slot_index, 0x0102, true);
  view.setUint8(4 + offsets.visible, 1);
  view.setUint8(4 + offsets.flags, 5);
  ["x", "y", "w", "h", "font_size"].forEach((key, i) => view.setFloat32(4 + offsets[key], i + 0.5, true));
  assert.deepEqual(host.decodeOverlayRect(view, 4), { slotIndex: 0x0102, visible: true, flags: 5, x: 0.5, y: 1.5, w: 2.5, h: 3.5, fontSize: 4.5 });
}
{
  const { size, offsets } = zigLayout("EffectCommand");
  assert.equal(size, host.EFFECT_COMMAND_SIZE);
  const view = new DataView(new ArrayBuffer(size + 4));
  view.setUint8(4 + offsets.op, 3);
  view.setUint8(4 + offsets.flags, 4);
  view.setUint8(4 + offsets.method, 5);
  view.setUint32(4 + offsets.request_id, 0xfffffffe, true);
  view.setUint16(4 + offsets.slot_index, 7, true);
  view.setUint32(4 + offsets.value, 8, true);
  ["target", "meta", "body"].forEach((key, i) => {
    view.setUint32(4 + offsets[key], 100 + i, true);
    view.setUint32(8 + offsets[key], 200 + i, true);
  });
  assert.deepEqual(host.decodeEffectCommand(view, 4), {
    op: 3, flags: 4, method: 5, requestId: 0xfffffffe, slotIndex: 7, value: 8,
    target: { ptr: 100, len: 200 }, meta: { ptr: 101, len: 201 }, body: { ptr: 102, len: 202 },
  });
}

// --- Source rules ------------------------------------------------------------------------------

assert.doesNotMatch(shim, /JSON\s*\.\s*parse|\.json\s*\(|\beval\s*\(|new Function|innerHTML|setAttribute\s*\(\s*["']style/);

// --- URLs --------------------------------------------------------------------------------------

const base = "https://app.example/notes";
assert.equal(resolveUrl("/api?q=1&r=2", base), "https://app.example/api?q=1&r=2");
assert.equal(resolveUrl("https://app.example/x", base), "https://app.example/x");
assert.equal(resolveUrl("https://other.example/x", base, true), "https://other.example/x");
for (const url of ["", "javascript:alert(1)", "data:text/plain,x", "blob:https://app.example/1", "file:///etc", "/a b", "/a\"", "/a'", "/<a>",
  "/a\\b", "/a`", "/a\n", "/a\u0000", "/é", "https://user:pass@app.example/", "/" + "a".repeat(2048), null]) {
  assert.throws(() => resolveUrl(url, base), TypeError, String(url));
  assert.throws(() => resolveUrl(url, base, true), TypeError, String(url));
}
for (const url of ["//other.example/x", "https://other.example/x", "http://app.example/x", "https://app.example:8443/x"]) {
  assert.throws(() => resolveUrl(url, base), TypeError, url);
}

// --- Overlays ----------------------------------------------------------------------------------

{
  const rig = makeHost();
  const { page, app, slots } = rig;
  const put = (...record) => putOverlay(app, ...record);
  slots[0].value = "draft";
  put(0, 0, 1, host.OVERLAY_FOCUS | host.OVERLAY_CLEAR, [10, 20, 200, 30, 16]);
  put(1, 5, 1, 0, [0, 0, 10, 10, 16]);
  put(2, 65535, 1, 0, [0, 0, 10, 10, 16]);
  put(3, 1, 1, 0, [NaN, 0, 10, 10, 16]);
  put(4, 2, 1, 0, [0, 0, -1, 10, 16]);
  put(5, 3, 1, 0, [0, Infinity, 10, 10, 16]);
  app.overlays = 6;
  page.placeOverlays();
  assert.deepEqual(slots.map((el) => el.hidden), [false, true, true, true, true], "only the valid record shows a field");
  assert.deepEqual(slots[0].style, { transform: "translate(10px,20px)", width: "200px", height: "30px", fontSize: "16px" });
  assert.equal(slots[0].value, "");
  slots[0].value = "kept";
  page.placeOverlays();
  assert.equal(slots[0].focused, 1, "focus and clear act once per rising edge");
  assert.equal(slots[0].value, "kept");
  put(0, 0, 1, host.OVERLAY_DISABLED, [10, 20, 200, 30, 16]);
  page.placeOverlays();
  assert.equal(slots[0].disabled, true);
  app.overlays = 0;
  page.placeOverlays();
  assert.equal(slots[0].hidden, true, "a slot without a record is hidden");
  app.overlays = 0xffffffff;
  page.placeOverlays();
  app.burin_app_overlay_ptr = () => 65536 - 4;
  assert.throws(() => page.placeOverlays(), RangeError);

  const fields = new FakeElement();
  const build = () => new BurinAppHost({ app, dom, canvas: new FakeElement(), mirror: new FakeElement(), fields });
  fields.children = Array.from({ length: 33 }, (_, i) => new FakeElement({ "data-burin-slot": String(i) }, "text"));
  assert.throws(build, /Too many field slots/);
  fields.children = [new FakeElement({ "data-burin-slot": "1" }, "text")];
  assert.throws(build, /out of order/);
}
{
  const { page, app, slots } = makeHost();
  app.overlays = 1;
  putOverlay(app, 0, 0, 0, 0, [10, 20, 200, 30, 16]);
  page.placeOverlays();
  assert.deepEqual([slots[0].hidden, slots[0].style], [true, {}]);
  putOverlay(app, 0, 0, 1, 0, [10, 20, 200, 30, 16]);
  page.placeOverlays();
  assert.equal(slots[0].hidden, false);
  assert.deepEqual(slots[0].style, { transform: "translate(10px,20px)", width: "200px", height: "30px", fontSize: "16px" },
    "showing a hidden record applies its unchanged geometry");
}

// --- Fields and secrets ------------------------------------------------------------------------

{
  const { app, companion, slots, errors, page } = makeHost();
  slots[0].value = "héllo";
  fire(slots[0], "input");
  assert.deepEqual(app.log, [["field", 0, "héllo"]]);
  assert(isZero(at(app, INPUT, INPUT_CAP)));

  slots[1].value = "hunter2";
  fire(slots[1], "input");
  assert.deepEqual(companion.log, [["receive", EffectOp.none, 1, "hunter2"]]);
  assert(isZero(at(companion, INPUT, INPUT_CAP)), "the companion input is wiped after delivery");
  assert.equal(app.log.length, 1);
  assert(!text(at(app, 0, 65536)).includes("hunter2"), "a secret never enters app memory");

  slots[3].checked = true;
  fire(slots[3], "input");
  assert.deepEqual(app.log.at(-1), ["field", 3, "\u0001"]);

  slots[1].value = "x".repeat(INPUT_CAP + 1);
  fire(slots[1], "input");
  assert.equal(companion.log.length, 1, "text that does not fit is not delivered in part");
  assert(isZero(at(companion, INPUT, INPUT_CAP)));
  assert.equal(errors.length, 1);

  slots[4].files = [new Blob(["key file"])];
  fire(slots[4], "change");
  await until(() => companion.log.length === 2);
  assert.deepEqual(companion.log.at(-1), ["receive", EffectOp.none, 4, "key file"]);
  assert.equal(page.disposed, false);
}
{
  const { app, slots, fields } = makeHost({ app: { burin_app_key: (code, down, mods) => { app.keys.push([code, down, mods]); return 1; }, keys: [] } });
  const key = (target, props) => windowFake.dispatchEvent(Object.defineProperty(Object.assign(new Event("keydown", { cancelable: true }), props), "target", { value: target }));
  key(windowFake, { key: "a", keyCode: 65, ctrlKey: true });
  key(slots[0], { key: "b", keyCode: 66 });
  key(slots[0], { key: "Enter", keyCode: 13 });
  assert.deepEqual(app.keys, [[65, 1, 2], [13, 1, 0]], "a field keeps what is typed into it");
  assert(fields.contains(slots[0]));
}
{
  // A companion that cannot receive bytes must not swallow them.
  const deaf = () => makeHost({ companionExtra: { burin_companion_receive: undefined } });
  const typed = deaf();
  typed.slots[1].value = "hunter2";
  fire(typed.slots[1], "input");
  assert.match(String(typed.errors), /needs a companion that receives it/);
  const chosen = deaf();
  chosen.slots[4].files = [new Blob(["key file"])];
  fire(chosen.slots[4], "change");
  await until(() => chosen.errors.length === 1);
  assert.match(String(chosen.errors), /needs a companion that receives it/);
}
for (const page of live) page.dispose();
live.clear();

// --- Locks and zeroization ---------------------------------------------------------------------

const dirty = ({ app, companion, slots }) => {
  at(app, INPUT, INPUT_CAP).fill(0xaa);
  at(companion, INPUT, INPUT_CAP).fill(0xaa);
  at(companion, OUTPUT, 256).fill(0xaa);
  slots[1].value = "hunter2";
  slots[0].value = "draft";
};
const assertWiped = ({ app, companion, slots }, reason, why) => {
  assert(isZero(at(app, INPUT, INPUT_CAP)), why);
  assert(isZero(at(companion, INPUT, INPUT_CAP)), why);
  assert(isZero(at(companion, OUTPUT, 256)), why);
  assert.equal(slots[1].value, "", why);
  assert.equal(slots[0].value, "draft", why);
  assert.deepEqual(companion.log.at(-1), ["wipe"], why);
  assert.deepEqual(app.log.at(-1), ["lock", reason], why);
};
{
  const rig = makeHost();
  dirty(rig);
  rig.page.lock();
  assertWiped(rig, LockReason.explicit, "lock()");

  dirty(rig);
  fire(windowFake, "blur");
  assert.equal(rig.slots[1].value, "hunter2", "blur locks only when configured");
  fire(windowFake, "pagehide");
  assertWiped(rig, LockReason.pagehide, "pagehide");

  assert.equal((await effects(rig, { op: EffectOp.idle_timer_config, value: 60000, flags: host.EFFECT_LOCK_ON_BLUR })).outcome, ok);
  dirty(rig);
  fire(windowFake, "blur");
  assertWiped(rig, LockReason.blur, "blur");
  await effects(rig, { op: EffectOp.idle_timer_config, value: 0 });

  // Idle expiry, driven by a fake clock.
  const realNow = Date.now;
  const realSetTimeout = globalThis.setTimeout;
  const realClearTimeout = globalThis.clearTimeout;
  let now = 1000;
  const timers = new Map();
  Date.now = () => now;
  globalThis.setTimeout = (run, delay) => { const id = {}; timers.set(id, { run, due: now + delay }); return id; };
  globalThis.clearTimeout = (id) => timers.delete(id);
  const advance = (ms) => {
    now += ms;
    for (const [id, { run, due }] of [...timers]) if (due <= now) { timers.delete(id); run(); }
  };
  await effects(rig, { op: EffectOp.idle_timer_config, value: 500 });
  const locks = () => rig.app.log.filter(([kind]) => kind === "lock").length;
  const before = locks();
  dirty(rig);
  advance(400);
  fire(windowFake, "pointermove");
  advance(400);
  assert.equal(locks(), before, "input restarts the timer");
  advance(100);
  assertWiped(rig, LockReason.idle, "idle expiry");
  assert.equal(timers.size, 0);
  fire(windowFake, "keydown", { key: "a", keyCode: 65 });
  assert.equal(timers.size, 1, "the next input arms the timer again");
  dirty(rig);
  now += 10000;
  fire(windowFake, "pointermove");
  assertWiped(rig, LockReason.idle, "a late timer cannot outlive a sleeping computer");
  await effects(rig, { op: EffectOp.idle_timer_config, value: 0 });
  assert.equal(timers.size, 0);
  assert.equal((await effects(rig, { op: EffectOp.idle_timer_config, value: 0x80000000 })).outcome, EffectOutcome.rejected);
  Date.now = realNow;
  globalThis.setTimeout = realSetTimeout;
  globalThis.clearTimeout = realClearTimeout;

  dirty(rig);
  at(rig.companion, 40000, 4).fill(0xaa);
  rig.page.dispose();
  assertWiped(rig, LockReason.dispose, "dispose()");
  assert(isZero(at(rig.companion, 0, 65536)), "dispose clears all companion memory");
  const { length } = rig.app.log;
  rig.page.dispose();
  rig.page.lock();
  fire(windowFake, "pagehide");
  fire(rig.slots[0], "input");
  assert.equal(rig.app.log.length, length, "a disposed host hears nothing");
  for (const type of ["pointerdown", "pointermove", "wheel", "keydown", "keyup", "input", "pagehide", "blur", "popstate"]) {
    assert.equal(getEventListeners(windowFake, type).length, 0, `dispose removes ${type}`);
    assert.equal(getEventListeners(rig.canvas, type).length, 0, `dispose removes ${type}`);
  }
}
{
  // Bytes requested before a lock must not reach the companion after it.
  const rig = makeHost();
  let release;
  respond = () => new Promise((resolve) => { release = () => resolve(new Response("late secret")); });
  await effects(rig, { op: EffectOp.http_fetch, target: "/key", flags: host.EFFECT_TO_COMPANION, pending: true });
  rig.page.lock();
  await until(() => release);
  release();
  await until(() => doneCount(rig.app) === 1);
  assert.equal(rig.app.last.outcome, EffectOutcome.cancelled);
  assert.equal(rig.companion.log.some(([kind]) => kind === "receive"), false);
  // Nor may bytes that the companion returned before a lock reach the app after it.
  for (const name of ["upper", "refuse"]) {
    const seen = [];
    const late = makeHost({ app: {
      burin_app_effect_done: (id, outcome, value, len) => seen.push([outcome, value, len, isZero(at(late.app, INPUT, INPUT_CAP))]),
    } });
    const pumped = effects(late, { op: EffectOp.companion_call, target: `burin_companion_call_${name}`, body: "seal", pending: true });
    late.page.lock();
    await pumped;
    await until(() => seen.length === 1);
    assert.deepEqual(seen, [[EffectOutcome.cancelled, 0, 0, true]], name);
    late.page.dispose();
  }
  // A companion that traps while it wipes still loses its buffers.
  rig.companion.burin_companion_wipe = () => { throw new WebAssembly.RuntimeError("unreachable"); };
  dirty(rig);
  fire(windowFake, "pagehide");
  assert(isZero(at(rig.companion, 0, 65536)));
  assert.equal(rig.page.disposed, true);
}

{
  const { page, companion, slots } = makeHost();
  slots[3].checked = true;
  slots[3].attributes["data-burin-companion"] = "";
  page.lock();
  assert.equal(slots[3].checked, false, "a lock clears a secret checkbox");
  assert.deepEqual(companion.log, [["wipe"]]);
  page.dispose();
}
{
  // A capacity without its pointer is no buffer, and never the bytes at address 0.
  const rig = makeHost({
    app: { burin_app_input_ptr: undefined, burin_app_input_cap: () => 32 },
    companionExtra: { burin_companion_output_ptr: undefined, burin_companion_output_cap: () => 32 },
  });
  at(rig.app, 0, 32).fill(0x5a);
  at(rig.companion, 0, 32).fill(0x5a);
  rig.page.lock();
  assert.equal((await effects(rig, { op: EffectOp.random_bytes, value: 16 })).outcome, EffectOutcome.too_large);
  assert.equal((await effects(rig, { op: EffectOp.companion_call, target: "burin_companion_call_upper", body: "seal" })).outcome, EffectOutcome.too_large);
  for (const wasm of [rig.app, rig.companion]) assert(at(wasm, 0, 32).every((byte) => byte === 0x5a));
  rig.page.dispose();
}

// --- Effects -----------------------------------------------------------------------------------

{
  const rig = makeHost();
  const { app, companion, slots } = rig;
  requests.length = 0;
  respond = () => new Response("{\"raw\": tru", { status: 418 });
  let last = await effects(rig, { op: EffectOp.http_fetch, id: 77, target: "/api", method: HttpMethod.post, meta: "Content-Type: text/plain\nX-A: b:c\n", body: "hi" });
  assert.deepEqual([last.id, last.outcome, last.value, text(last.bytes)], [77, ok, 418, "{\"raw\": tru"], "status and body arrive raw");
  assert(isZero(at(app, INPUT, INPUT_CAP)));
  assert.equal(requests[0].url, "https://app.example/api");
  assert.equal(requests[0].method, "POST");
  assert.equal(requests[0].mode, "same-origin");
  assert.equal(requests[0].credentials, "same-origin");
  assert.equal(text(requests[0].body), "hi");
  assert.equal(requests[0].headers.get("x-a"), "b:c");

  for (const command of [
    { target: "https://other.example/" }, { target: "//other.example/" }, { target: "javascript:alert(1)" }, { target: "" },
    { target: "/a", method: 6 }, { target: "/a", body: "no body on GET" }, { target: "/a", meta: "no colon" }, { target: "/a", meta: "bad name: x" },
    { target: new Uint8Array([0x2f, 0xff]) }, { targetPtr: 65535, targetLen: 2 }, { target: "/a", bodyPtr: 0xffffffff, bodyLen: 0xffffffff },
  ]) {
    last = await effects(rig, { op: EffectOp.http_fetch, ...command });
    assert.equal(last.outcome, EffectOutcome.rejected, JSON.stringify(command));
  }
  assert.equal(requests.length, 1, "refused commands never reach the network");

  await effects(rig, { op: EffectOp.http_fetch, target: "https://other.example/x", flags: host.EFFECT_CROSS_ORIGIN });
  assert.equal(requests[1].mode, "cors");
  assert.equal(requests[1].credentials, "omit");

  respond = () => new Response("x".repeat(INPUT_CAP + 1));
  assert.equal((await effects(rig, { op: EffectOp.http_fetch, target: "/big" })).outcome, EffectOutcome.too_large);
  respond = () => new Response("12345");
  assert.equal((await effects(rig, { op: EffectOp.http_fetch, target: "/big", value: 4 })).outcome, EffectOutcome.too_large);
  assert.equal((await effects(rig, { op: EffectOp.http_fetch, target: "/big", value: 5 })).outcome, ok);
  respond = () => { throw new TypeError("offline"); };
  assert.equal((await effects(rig, { op: EffectOp.http_fetch, target: "/x" })).outcome, EffectOutcome.failed);

  last = await effects(rig, { op: EffectOp.random_bytes, value: 32 });
  assert.equal(last.bytes.length, 32);
  assert(!isZero(last.bytes));
  await effects(rig, { op: EffectOp.random_bytes, value: 16, flags: host.EFFECT_TO_COMPANION, slot: 9 });
  assert.deepEqual([app.last.outcome, app.last.value, app.last.bytes.length], [ok, 16, 0]);
  assert.deepEqual(companion.log.at(-1).slice(0, 3), ["receive", EffectOp.random_bytes, 9]);
  assert(isZero(at(companion, INPUT, INPUT_CAP)));
  for (const [value, outcome] of [[0, EffectOutcome.rejected], [65537, EffectOutcome.rejected], [INPUT_CAP + 1, EffectOutcome.too_large]]) {
    assert.equal((await effects(rig, { op: EffectOp.random_bytes, value })).outcome, outcome);
  }

  last = await effects(rig, { op: EffectOp.sha256_digest, body: "abc", flags: host.EFFECT_WIPE_BODY });
  assert.deepEqual(Buffer.from(last.bytes), createHash("sha256").update("abc").digest());
  assert(isZero(at(app, APP_SLICES, 3)), "the source is wiped on request");
  await effects(rig, { op: EffectOp.sha256_digest, body: "abc" });
  assert.equal(text(at(app, APP_SLICES, 3)), "abc");
  for (const [bad, outcome] of [
    [{ meta: new Uint8Array([0xff]) }, EffectOutcome.rejected], [{ target: new Uint8Array([0xff]) }, EffectOutcome.rejected],
    [{ metaPtr: 65535, metaLen: 2 }, EffectOutcome.rejected], [{ targetLen: host.MAX_URL_LEN + 1 }, EffectOutcome.too_large],
  ]) {
    const start = APP_SLICES + (bad.meta ?? bad.target ?? []).length;
    at(app, start, 6).fill(0);
    last = await effects(rig, { op: EffectOp.sha256_digest, body: "secret", flags: host.EFFECT_WIPE_BODY, ...bad });
    assert.equal(last.outcome, outcome);
    assert(isZero(at(app, start, 6)), "bad text does not keep the body from being wiped");
  }

  const revoked = [];
  const links = [];
  let blob;
  URL.createObjectURL = (value) => { blob = value; return "blob:1"; };
  URL.revokeObjectURL = (url) => revoked.push(url);
  globalThis.document = { createElement: () => { const link = new FakeElement(); links.push(link); return link; } };
  last = await effects(rig, { op: EffectOp.file_download, target: "notes.txt", meta: "text/plain", body: "saved" });
  assert.equal(last.outcome, ok);
  assert.deepEqual([links[0].download, links[0].href, links[0].clicked, blob.type, await blob.text()], ["notes.txt", "blob:1", 1, "text/plain", "saved"]);
  assert.equal((await effects(rig, { op: EffectOp.file_download, target: "../x", body: "x" })).outcome, EffectOutcome.rejected);

  let picked = doneCount(app);
  const pickDone = () => { picked += 1; return until(() => doneCount(app) === picked); };
  await effects(rig, { op: EffectOp.open_file_picker, slot: 2, id: 5, pending: true });
  assert.equal(slots[2].clicked, 1);
  slots[2].files = [new Blob(["contents"])];
  fire(slots[2], "change");
  await pickDone();
  assert.deepEqual([app.last.id, app.last.outcome, app.last.value, text(app.last.bytes)], [5, ok, 8, "contents"]);
  await effects(rig, { op: EffectOp.open_file_picker, slot: 2, pending: true });
  fire(slots[2], "cancel");
  await pickDone();
  assert.equal(app.last.outcome, EffectOutcome.cancelled);
  await effects(rig, { op: EffectOp.open_file_picker, slot: 4, pending: true });
  slots[4].files = [new Blob(["key"])];
  fire(slots[4], "change");
  await pickDone();
  assert.deepEqual([app.last.outcome, app.last.value, app.last.bytes.length], [ok, 3, 0], "a secret slot keeps its file from the app");
  assert.deepEqual(companion.log.at(-1), ["receive", EffectOp.open_file_picker, 4, "key"]);
  for (const slot of [0, 5, 65535]) assert.equal((await effects(rig, { op: EffectOp.open_file_picker, slot })).outcome, EffectOutcome.rejected);

  let clipboard = null;
  Object.defineProperty(globalThis, "navigator", { configurable: true, value: { clipboard: { writeText: async (value) => { clipboard = value; } } } });
  assert.equal((await effects(rig, { op: EffectOp.clipboard_write, body: "cöpy" })).outcome, ok);
  assert.equal(clipboard, "cöpy");
  assert.equal((await effects(rig, { op: EffectOp.clipboard_write, body: new Uint8Array([0xff]) })).outcome, EffectOutcome.rejected);

  const call = (name, extra = {}) => effects(rig, { op: EffectOp.companion_call, target: name, body: "seal", ...extra });
  last = await call("burin_companion_call_upper", { flags: host.EFFECT_WIPE_BODY });
  assert.deepEqual([last.outcome, last.value, text(last.bytes)], [ok, 4, "SEAL"]);
  assert(isZero(at(companion, INPUT, INPUT_CAP)) && isZero(at(companion, OUTPUT, 256)), "scratch buffers are wiped");
  assert(!text(at(app, 0, 65536)).toLowerCase().includes("seal"), "nothing of the call remains in the app");
  assert.deepEqual([(await call("burin_companion_call_refuse")).value, app.last.outcome], [-7, ok]);
  assert.equal((await call("burin_companion_call_trap")).outcome, EffectOutcome.failed);
  assert(isZero(at(companion, INPUT, INPUT_CAP)));
  assert.equal((await call("burin_companion_call_long")).outcome, EffectOutcome.too_large);
  assert.equal((await call("burin_companion_call_upper", { value: 3 })).outcome, EffectOutcome.too_large);
  assert.equal((await call("burin_companion_call_upper", { body: "x".repeat(INPUT_CAP + 1) })).outcome, EffectOutcome.too_large);
  for (const name of ["burin_companion_wipe", "burin_companion_call_missing", "memory", "constructor", ""]) {
    assert.equal((await call(name)).outcome, EffectOutcome.rejected, name);
  }
  for (const command of [{ op: EffectOp.none }, { op: 9 }, { op: 255 }, { op: EffectOp.clipboard_write, flags: host.EFFECT_TO_COMPANION }]) {
    assert.equal((await effects(rig, command)).outcome, EffectOutcome.rejected);
  }

  app.queue = host.MAX_EFFECTS + 1;
  assert.throws(() => rig.page.pumpEffects(), RangeError);
  app.queue = 0;
  rig.page.dispose();
  assert.deepEqual(revoked, ["blob:1"], "dispose releases downloads");
  delete globalThis.document;
}
{
  // A picker that cannot open answers at once and leaves nothing pending.
  const rig = makeHost();
  const { app, page, slots } = rig;
  const el = slots[2];
  const pick = (extra) => effects(rig, { op: EffectOp.open_file_picker, slot: 2, ...extra });
  app.overlays = 1;
  putOverlay(app, 0, 2, 1, host.OVERLAY_DISABLED, [0, 0, 10, 10, 16]);
  page.placeOverlays();
  assert.equal((await pick()).outcome, EffectOutcome.rejected);
  assert.equal(el.clicked, 0);
  putOverlay(app, 0, 2, 1, 0, [0, 0, 10, 10, 16]);
  page.placeOverlays();

  const realNavigator = Object.getOwnPropertyDescriptor(globalThis, "navigator");
  const userActivation = { isActive: false };
  Object.defineProperty(globalThis, "navigator", { configurable: true, value: { userActivation } });
  assert.equal((await pick()).outcome, EffectOutcome.rejected);
  assert.equal(el.clicked, 0);
  userActivation.isActive = true;
  await pick({ pending: true });
  assert.equal(el.clicked, 1);
  let done = doneCount(app);
  fire(el, "cancel");
  await until(() => doneCount(app) === done + 1);
  Object.defineProperty(globalThis, "navigator", realNavigator);

  el.showPicker = () => { throw new DOMException("No user gesture", "NotAllowedError"); };
  assert.equal((await pick()).outcome, EffectOutcome.rejected);
  el.files = [new Blob(["later"])];
  fire(el, "change");
  await until(() => app.log.at(-1)[0] === "field");
  assert.deepEqual(app.log.at(-1), ["field", 2, "later"], "a refused picker does not claim the next file");
  let shown = 0;
  el.showPicker = () => { shown += 1; };
  await pick({ pending: true });
  done = doneCount(app);
  fire(el, "change");
  await until(() => doneCount(app) === done + 1);
  assert.deepEqual([shown, el.clicked, app.last.outcome, text(app.last.bytes)], [1, 1, ok, "later"]);
  page.dispose();
}
{
  const rig = makeHost({ companionExtra: { burin_companion_receive: undefined } });
  const last = await effects(rig, { op: EffectOp.random_bytes, value: 8, flags: host.EFFECT_TO_COMPANION });
  assert.deepEqual([last.outcome, last.value, last.bytes.length], [EffectOutcome.rejected, 0, 0]);
  rig.page.dispose();
}
{
  const rig = makeHost({ companion: false });
  assert.equal((await effects(rig, { op: EffectOp.companion_call, target: "burin_companion_call_upper" })).outcome, EffectOutcome.rejected);
  assert.equal((await effects(rig, { op: EffectOp.random_bytes, value: 8, flags: host.EFFECT_TO_COMPANION })).outcome, EffectOutcome.rejected);
  rig.page.lock();
  rig.page.dispose();
}

// --- Frames and boot ---------------------------------------------------------------------------

{
  const steps = [];
  const rig = makeHost({ app: {
    burin_wasm_etch_island_step: (w, h, dt) => { steps.push([w, h, dt]); return 2; },
    burin_wasm_etch_island_instances_ptr: () => 0,
    burin_app_resize: (...args) => steps.push(args),
  } });
  windowFake.devicePixelRatio = 2;
  globalThis.devicePixelRatio = 2;
  rig.page.start();
  assert.deepEqual([rig.canvas.width, rig.canvas.height], [1600, 1200]);
  frames.shift()(100);
  frames.shift()(116);
  frames.shift()(9999);
  assert.deepEqual(steps, [[800, 600, 2], [800, 600, 0n], [800, 600, 16000000n], [800, 600, 250000000n]]);
  rig.app.burin_wasm_etch_island_step = () => { throw new WebAssembly.RuntimeError("unreachable"); };
  frames.shift()(10015);
  assert.equal(rig.page.disposed, true, "a trap stops the page");
  assert.deepEqual([frames.length, observers, rig.errors.length], [0, 0, 1]);

  const refusing = makeHost({ app: { burin_wasm_init: () => -1 } });
  assert.throws(() => refusing.page.start(), /refused to start/);
  assert.equal(refusing.page.disposed, true);
  const app = fakeModule();
  assert.throws(() => new BurinAppHost({ app, companion: { memory: app.memory } }), /own memory/);
}
{
  // (module (memory (export "memory") 1))
  const wasm = Uint8Array.from([0, 0x61, 0x73, 0x6d, 1, 0, 0, 0, 5, 3, 1, 0, 1, 7, 10, 1, 6, ...new TextEncoder().encode("memory"), 2, 0]);
  const parts = { "[data-burin-canvas]": new FakeElement(), "[data-burin-mirror]": new FakeElement(), "[data-burin-fields]": new FakeElement() };
  globalThis.document = { querySelector: (selector) => parts[selector] ?? null };
  respond = () => new Response(wasm);
  requests.length = 0;
  const script = new FakeElement({ "data-burin-app-wasm": "/app.wasm", "data-burin-companion-wasm": "/vault.wasm" });
  const config = host.readBootConfig(script);
  assert.deepEqual(config, { appWasmUrl: "/app.wasm", companionWasmUrl: "/vault.wasm", domHostUrl: null });
  const page = await host.bootBurinApp(config);
  assert.deepEqual(requests.map(({ url, mode }) => [url, mode]), [["https://app.example/app.wasm", "same-origin"], ["https://app.example/vault.wasm", "same-origin"]]);
  assert.notEqual(page.app.memory.buffer, page.companion.memory.buffer);
  page.dispose();
  for (const bad of ["https://other.example/a", "javascript:1", null]) {
    await assert.rejects(host.bootBurinApp({ ...config, appWasmUrl: bad }), TypeError);
    if (bad) await assert.rejects(host.bootBurinApp({ ...config, companionWasmUrl: bad }), TypeError);
    if (bad) await assert.rejects(host.bootBurinApp({ ...config, domHostUrl: bad }), TypeError);
  }
  respond = () => new Response("", { status: 404 });
  await assert.rejects(host.bootBurinApp(config), /404/);
}

globalThis.fetch = originalFetch;
console.log("web_app: PASS (layouts, URLs, overlays, secrets, locks, effects and boot)");
