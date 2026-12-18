#!/usr/bin/env node
// Cross-layer Zig <-> WASM <-> JS contract & parity test for Burin web hosts.
// Zero external dependencies; runs under Node.js 18+.

import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

import * as dom from "../hosts/web/burin_dom.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const repoRoot = path.resolve(__dirname, "..");

function checkWireContractParity() {
  const zigSrc = fs.readFileSync(path.join(repoRoot, "src/etch_dom_patch.zig"), "utf8");
  const layoutSrc = fs.readFileSync(path.join(repoRoot, "src/layout.zig"), "utf8");

  const magicMatch = zigSrc.match(/pub const DOM_PATCH_WIRE_MAGIC\s*:\s*u16\s*=\s*(0x[0-9A-Fa-f]+)/);
  assert.ok(magicMatch, "src/etch_dom_patch.zig must define pub const DOM_PATCH_WIRE_MAGIC: u16");
  assert.equal(
    dom.DOM_PATCH_MAGIC,
    Number(magicMatch[1]),
    `DOM_PATCH_MAGIC mismatch: JS=${dom.DOM_PATCH_MAGIC} Zig=${magicMatch[1]}`
  );

  const checkedFlagMatch = zigSrc.match(/pub const FLAG_CHECKED\s*:\s*u8\s*=\s*1\s*<<\s*(\d+)/);
  assert.ok(checkedFlagMatch, "src/etch_dom_patch.zig must define pub const FLAG_CHECKED: u8 = 1 << N");
  assert.equal(
    dom.PATCH_FLAG_CHECKED,
    1 << Number(checkedFlagMatch[1]),
    `PATCH_FLAG_CHECKED mismatch between etch_dom_patch.zig and burin_dom.mjs`
  );

  const resyncBeginMatch = zigSrc.match(/pub const FLAG_RESYNC_BEGIN\s*:\s*u8\s*=\s*1\s*<<\s*(\d+)/);
  assert.ok(resyncBeginMatch, "src/etch_dom_patch.zig must define pub const FLAG_RESYNC_BEGIN: u8 = 1 << N");
  assert.equal(
    dom.PATCH_FLAG_RESYNC_BEGIN,
    1 << Number(resyncBeginMatch[1]),
    `PATCH_FLAG_RESYNC_BEGIN mismatch between etch_dom_patch.zig and burin_dom.mjs`
  );

  const resyncEndMatch = zigSrc.match(/pub const FLAG_RESYNC_END\s*:\s*u8\s*=\s*1\s*<<\s*(\d+)/);
  assert.ok(resyncEndMatch, "src/etch_dom_patch.zig must define pub const FLAG_RESYNC_END: u8 = 1 << N");
  assert.equal(
    dom.PATCH_FLAG_RESYNC_END,
    1 << Number(resyncEndMatch[1]),
    `PATCH_FLAG_RESYNC_END mismatch between etch_dom_patch.zig and burin_dom.mjs`
  );

  const toggledFlagMatch = zigSrc.match(/pub const FLAG_TOGGLED\s*:\s*u8\s*=\s*1\s*<<\s*(\d+)/);
  assert.ok(toggledFlagMatch, "src/etch_dom_patch.zig must define pub const FLAG_TOGGLED: u8 = 1 << N");
  assert.equal(
    dom.PATCH_FLAG_TOGGLED,
    1 << Number(toggledFlagMatch[1]),
    `PATCH_FLAG_TOGGLED mismatch between etch_dom_patch.zig and burin_dom.mjs`
  );

  const enumBlock = zigSrc.match(/pub const PatchOp\s*=\s*enum\(u8\)\s*\{([\s\S]*?)\};/);
  assert.ok(enumBlock, "src/etch_dom_patch.zig must define pub const PatchOp = enum(u8)");
  const opRegex = /^\s*([a-z0-9_]+)\s*=\s*(\d+)\s*,/gm;
  let match;
  let opCount = 0;
  while ((match = opRegex.exec(enumBlock[1])) !== null) {
    const [, name, numStr] = match;
    if (name === "noop") continue;
    const jsConst = `OP_${name.toUpperCase()}`;
    const expected = Number(numStr);
    assert.equal(
      dom[jsConst],
      expected,
      `Wire opcode drift: Zig PatchOp.${name}=${expected} vs burin_dom.mjs ${jsConst}=${dom[jsConst]}`
    );
    opCount += 1;
  }
  assert.ok(opCount >= 11, `Expected at least 11 PatchOp opcodes, found ${opCount}`);

  // Parse layout.Role enum and assert 1:1 parity with ROLE_NAME and ROLE_TAG.
  const roleBlock = layoutSrc.match(/pub const Role\s*=\s*enum\(u8\)\s*\{([\s\S]*?)\n\s*pub fn name/);
  assert.ok(roleBlock, "src/layout.zig must define pub const Role = enum(u8)");
  const roleRegex = /^\s*([a-z0-9_]+)\s*=\s*(\d+)\s*,/gm;
  let roleMatch;
  const EXPECTED_ROLE_TAG = {
    container: "div",
    button: "button",
    switch_ctrl: "button",
    text: "p",
    badge: "span",
    panel: "div",
    heading: "h2",
    nav: "nav",
    link: "a",
    input: "input",
    canvas_island: "canvas",
    tablist: "div",
    tab: "button",
  };
  let roleCount = 0;
  while ((roleMatch = roleRegex.exec(roleBlock[1])) !== null) {
    const [, rName, rNumStr] = roleMatch;
    const rNum = Number(rNumStr);
    assert.equal(
      dom.ROLE_NAME[rNum],
      rName,
      `Role enum drift at ${rNum}: layout.zig Role.${rName} vs burin_dom.mjs ROLE_NAME[${rNum}]=${dom.ROLE_NAME[rNum]}`
    );
    assert.equal(
      dom.ROLE_TAG[rNum],
      EXPECTED_ROLE_TAG[rName],
      `ROLE_TAG[${rNum}] drift for Role.${rName}: expected ${EXPECTED_ROLE_TAG[rName]}, got ${dom.ROLE_TAG[rNum]}`
    );
    roleCount += 1;
  }
  assert.equal(roleCount, 13, `Expected 13 Role variants in src/layout.zig, found ${roleCount}`);

  for (const bad of ["javascript:alert(1)", "data:text/html,x", "//evil.example/x", "/\\evil.example", "/ok\nSet-Cookie:x", ""]) {
    assert.equal(dom.isSafeHref(bad), false, `isSafeHref must reject unsafe URL: ${JSON.stringify(bad)}`);
  }
  for (const good of ["/overview", "/settings?tab=1#top", "#section", "https://example.com/a"]) {
    assert.equal(dom.isSafeHref(good), true, `isSafeHref must allow safe URL: ${JSON.stringify(good)}`);
  }
}

function makeFakeDom() {
  class FakeNode {
    constructor(nodeType, tagName = "") {
      this.nodeType = nodeType;
      this.tagName = tagName.toUpperCase();
      this.attrs = new Map();
      this.children = [];
      this.style = {};
      this.parent = null;
      this.nodeValue = "";
      this.value = "";
      this.width = 0;
      this.height = 0;
    }
    focus() {
      if (globalThis.document) globalThis.document.activeElement = this;
    }
    blur() {
      if (globalThis.document && globalThis.document.activeElement === this) {
        globalThis.document.activeElement = null;
      }
    }
    get childElementCount() {
      return this.children.filter((c) => c.nodeType === 1).length;
    }
    get firstChild() {
      return this.children[0] || null;
    }
    set textContent(v) {
      this.children = [Object.assign(new FakeNode(3), { nodeValue: String(v), parent: this })];
    }
    get textContent() {
      return this.children.map((c) => (c.nodeType === 3 ? c.nodeValue : c.textContent)).join("");
    }
    setAttribute(k, v) { this.attrs.set(k, String(v)); }
    getAttribute(k) { return this.attrs.has(k) ? this.attrs.get(k) : null; }
    hasAttribute(k) { return this.attrs.has(k); }
    removeAttribute(k) { this.attrs.delete(k); }
    appendChild(child) {
      if (child.parent) child.remove();
      child.parent = this;
      this.children.push(child);
      return child;
    }
    insertBefore(child, ref) {
      if (child.parent) child.remove();
      child.parent = this;
      const idx = ref ? this.children.indexOf(ref) : -1;
      if (idx >= 0) this.children.splice(idx, 0, child);
      else this.children.push(child);
      return child;
    }
    replaceWith(replacement) {
      if (!this.parent) return;
      const p = this.parent;
      const idx = p.children.indexOf(this);
      if (idx >= 0) {
        if (replacement.parent) replacement.remove();
        replacement.parent = p;
        p.children[idx] = replacement;
      }
      this.parent = null;
    }
    remove() {
      if (!this.parent) return;
      const list = Array.isArray(this.parent.children) ? this.parent.children : this.parent._rawChildren;
      if (Array.isArray(list)) {
        const idx = list.indexOf(this);
        if (idx >= 0) list.splice(idx, 1);
      }
      this.parent = null;
    }
    querySelectorAll(sel) {
      const out = [];
      const walk = (n) => {
        for (const c of n.children) {
          if (c.nodeType === 1) {
            if (sel === "[data-node-id]" && c.hasAttribute("data-node-id")) out.push(c);
            walk(c);
          }
        }
      };
      walk(this);
      return out;
    }
    querySelector(sel) {
      const m = sel.match(/\[data-surface-id="(\d+)"\]/);
      if (m) {
        return this.children.find((c) => c.nodeType === 1 && c.getAttribute("data-surface-id") === m[1]) || null;
      }
      if (sel === "main") {
        return this.children.find((c) => c.nodeType === 1 && c.tagName === "MAIN") || null;
      }
      return null;
    }
    addEventListener() {}
    removeEventListener() {}
    contains() { return true; }
  }

  const root = new FakeNode(1, "div");
  globalThis.document = {
    createElement: (tag) => new FakeNode(1, tag),
    createTextNode: (txt) => Object.assign(new FakeNode(3), { nodeValue: String(txt) }),
    activeElement: null,
  };
  return root;
}

function encodePatch({ op, role = 0, nodeId = 0, parentId = 0, surfaceId = 0, rect = [0, 0, 0, 0], flags = 0, text = "" }) {
  const buf = new Uint8Array(dom.PATCH_SIZE);
  const view = new DataView(buf.buffer);
  const enc = new TextEncoder().encode(text).subarray(0, 92);
  view.setUint16(0, dom.DOM_PATCH_MAGIC, true);
  view.setUint8(2, op);
  view.setUint8(3, role);
  view.setUint32(4, nodeId, true);
  view.setUint32(8, parentId, true);
  view.setUint32(12, surfaceId, true);
  view.setFloat32(16, rect[0] || 0, true);
  view.setFloat32(20, rect[1] || 0, true);
  view.setFloat32(24, rect[2] || 0, true);
  view.setFloat32(28, rect[3] || 0, true);
  view.setUint8(32, flags);
  view.setUint8(33, enc.length);
  buf.set(enc, 36);
  return buf;
}

function checkEtchMetadataReplay(ex) {
  const host = new dom.BurinDomHost({ root: makeFakeDom() });
  const bytes = (ptr, len) => Buffer.from(ex.memory.buffer, ptr, len);
  const cmdPtr = ex.burin_wasm_cmd_ptr();
  let seq = 100;

  function dispatch(opcode, payload, expectedKind = 0) {
    const cmd = bytes(cmdPtr, 128).fill(0);
    cmd.writeUInt32LE(0x45544348, 0);
    cmd.writeUInt16LE(1, 4);
    cmd.writeUInt16LE(opcode, 6);
    cmd.writeUInt32LE(seq++, 8);
    payload(cmd.subarray(16));
    let checksum = 2166136261;
    for (let i = 0; i < cmd.length; i++) {
      if (i < 12 || i >= 16) checksum = Math.imul(checksum ^ cmd[i], 16777619);
    }
    cmd.writeUInt32LE(checksum >>> 0, 12);
    assert.equal(ex.burin_wasm_etch_dispatch(), 1);
    assert.equal(ex.burin_wasm_etch_pop_response(), 1);
    const response = bytes(ex.burin_wasm_resp_buf_ptr(), 128);
    assert.equal(response.readUInt16LE(6), expectedKind, "Unexpected Etch response kind");
    assert.equal(response.readUInt32LE(8), seq - 1);
    assert.equal(ex.burin_wasm_etch_pop_response(), 0);
  }

  function snapshot() {
    const len = ex.burin_wasm_etch_ssr_html();
    assert.ok(len > 0);
    const html = bytes(ex.burin_wasm_html_buf_ptr(), len).toString();
    const history = Number(html.match(/data-history-len="(\d+)"/)[1]);
    const focus = Number(html.match(/data-focused-node="(\d+)"/)[1]);
    const hash = ex.burin_wasm_etch_state_hash();
    assert.equal(html.match(/data-state-hash="([a-f0-9]+)"/)[1], BigInt.asUintN(64, hash).toString(16).padStart(16, "0"));
    return { history, focus, hash };
  }

  function apply(resync = false) {
    const len = resync ? ex.burin_wasm_etch_resync_dom() : ex.burin_wasm_etch_drain_dom_patches();
    assert.ok(len > 0 && len % dom.PATCH_SIZE === 0);
    const buf = bytes(ex.burin_wasm_dom_patch_buf_ptr(), len);
    host.applyPatchBuffer(buf);
    const patches = dom.decodePatchBuffer(buf);
    assert.equal(ex.burin_wasm_etch_drain_dom_patches(), 0, "Demo should fit in a single patch page");
    return patches;
  }

  function seek(saved) {
    dispatch(13, (p) => p.writeUInt32LE(saved.history)); // replay_seek
    const patches = apply();
    assert.equal(ex.burin_wasm_etch_state_hash(), saved.hash);
    assert.equal(host.focusedNodeId, saved.focus);
    assert.deepEqual(patches.filter((p) => p.op === dom.OP_SET_FOCUS).map((p) => p.nodeId), [saved.focus]);
    return patches;
  }

  assert.equal(ex.burin_wasm_etch_init_web_demo(), 0);
  apply();
  assert.equal(ex.burin_wasm_etch_focus_node(17), 0);
  apply();
  const focused = snapshot();
  assert.equal(focused.focus, 17);
  assert.equal(ex.burin_wasm_etch_focus_node(0), 0);
  assert.deepEqual(apply().map((p) => [p.op, p.nodeId, p.surfaceId]), [[dom.OP_SET_FOCUS, 0, 1]]);
  const cleared = snapshot();
  assert.equal(cleared.history, focused.history + 1);
  assert.equal(cleared.focus, 0);
  assert.notEqual(cleared.hash, focused.hash);
  seek(focused);
  assert.equal(document.activeElement, host.nodes.get(17));
  seek(cleared);
  assert.equal(document.activeElement, null);
  assert.equal(ex.burin_wasm_etch_focus_node(0), 0);
  assert.deepEqual(snapshot(), cleared, "Repeated clear must not consume a history entry");

  // Rewind into a different future, then branch by clearing focus.
  seek(focused);
  assert.equal(ex.burin_wasm_etch_focus_node(14), 0);
  assert.equal(ex.burin_wasm_etch_focus_node(15), 0);
  const discarded = snapshot();
  seek(focused);
  assert.equal(ex.burin_wasm_etch_focus_node(0), 0);
  assert.deepEqual(snapshot(), cleared);
  dispatch(13, (p) => p.writeUInt32LE(discarded.history), 1);
  seek(cleared);

  function upsertRole(role, expectedKind = 0) {
    dispatch(2, (p) => { // upsert_node
      p.writeUInt32LE(12, 0);
      p.writeUInt32LE(10, 4);
      p.writeFloatLE(280, 8);
      p.writeFloatLE(44, 12);
      p[99] = role;
    }, expectedKind);
  }
  function setHref(href) {
    const len = bytes(cmdPtr, 128).write(href);
    return ex.burin_wasm_etch_set_node_href(12, cmdPtr, len);
  }
  function checkHref(patches, destination, attribute = destination) {
    const hrefs = patches.filter((p) => p.op === dom.OP_SET_HREF && p.nodeId === 12);
    assert.deepEqual(hrefs.map((p) => p.text), destination ? [destination] : []);
    assert.equal(host.nodes.get(12).getAttribute("href"), attribute);
    assert.equal(host.nodes.get(13).getAttribute("href"), "/canvas");
  }

  upsertRole(8); // same role, keep the existing destination
  checkHref(apply(), null, "/overview");
  const original = snapshot();
  upsertRole(255, 1); // rejected by the kernel
  assert.deepEqual(snapshot(), original);
  upsertRole(2); // switch
  checkHref(apply(true), null);
  const switched = snapshot();
  assert.equal(setHref("/ignored"), -4);
  assert.deepEqual(snapshot(), switched);
  upsertRole(8); // link
  checkHref(apply(true), null, "#");
  const unbound = snapshot();
  assert.equal(setHref("javascript:alert(1)"), -2);
  assert.deepEqual(snapshot(), unbound);
  assert.equal(setHref("/fresh"), 0);
  checkHref(apply(), "/fresh");
  const fresh = snapshot();
  checkHref(seek(unbound), null, "#");
  checkHref(seek(original), "/overview");
  checkHref(seek(switched), null);
  assert.equal(setHref("/ignored"), -4);
  assert.equal(ex.burin_wasm_etch_drain_dom_patches(), 0);
  checkHref(seek(fresh), "/fresh");
  host.destroy();
}

async function checkWasmAndDomHostParity() {
  const wasmPath = process.argv[2] ? path.resolve(process.argv[2]) : path.join(repoRoot, "zig-out/bin/burin.wasm");
  assert.ok(fs.existsSync(wasmPath), `Missing ${wasmPath}; run 'zig build wasm' first.`);

  const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasmPath), {});
  const ex = instance.exports;
  const mem = () => new Uint8Array(ex.memory.buffer);

  for (const fnName of [
    "burin_wasm_init",
    "burin_wasm_etch_init_web_demo",
    "burin_wasm_etch_ssr_html",
    "burin_wasm_etch_ssr_html_chunk",
    "burin_wasm_html_buf_ptr",
    "burin_wasm_etch_drain_dom_patches",
    "burin_wasm_etch_resync_dom",
    "burin_wasm_dom_patch_buf_ptr",
    "burin_wasm_webgl2_vert_glsl_ptr",
    "burin_wasm_webgl2_vert_glsl_len",
    "burin_wasm_webgl2_frag_glsl_ptr",
    "burin_wasm_webgl2_frag_glsl_len",
    "burin_wasm_etch_navigate",
    "burin_wasm_etch_invoke_node",
    "burin_wasm_etch_set_value",
    "burin_wasm_etch_state_hash",
  ]) {
    assert.equal(typeof ex[fnName], "function", `Missing WASM export: ${fnName}`);
  }

  assert.equal(ex.burin_wasm_init(960, 540), 0);
  assert.equal(ex.burin_wasm_etch_init_web_demo(), 0);

  const htmlLen = ex.burin_wasm_etch_ssr_html();
  assert.ok(htmlLen > 0 && htmlLen !== 0xFFFFFFFF, `burin_wasm_etch_ssr_html returned ${htmlLen}`);
  const htmlPtr = ex.burin_wasm_html_buf_ptr();
  const ssrHtml = new TextDecoder().decode(mem().subarray(htmlPtr, htmlPtr + htmlLen));
  assert.ok(ssrHtml.includes("<!DOCTYPE html>"), "SSR HTML missing DOCTYPE");
  assert.ok(ssrHtml.includes("data-burin-island-id="), "SSR HTML missing canvas island");

  // Verify chunked SSR reader matches full single-shot SSR output byte-for-byte.
  const chunkLen = ex.burin_wasm_etch_ssr_html_chunk(0);
  assert.equal(chunkLen, htmlLen, "Chunked SSR reader at offset 0 must match full SSR length");
  const chunkHtml = new TextDecoder().decode(mem().subarray(htmlPtr, htmlPtr + chunkLen));
  assert.equal(chunkHtml, ssrHtml, "Chunked SSR HTML output must match single-shot SSR HTML");

  // Verify single-source WebGL2 GLSL shaders exported from WASM match burin_dom.mjs byte-for-byte.
  const wasmShaders = dom.readWasmWebGL2Shaders(ex);
  assert.equal(wasmShaders.vertexGlsl, dom.WEBGL2_UBER_VERTEX_GLSL, "WASM vertex GLSL must match burin_dom.mjs WEBGL2_UBER_VERTEX_GLSL");
  assert.equal(wasmShaders.fragmentGlsl, dom.WEBGL2_UBER_FRAGMENT_GLSL, "WASM fragment GLSL must match burin_dom.mjs WEBGL2_UBER_FRAGMENT_GLSL");
  assert.ok(wasmShaders.fragmentGlsl.includes("KIND_IMAGE = 6u"), "Canonical fragment GLSL must include KIND_IMAGE");

  // Verify hosts/web/index.html pre-rendered <main> inside #ssr-mount matches burin_wasm_etch_ssr_html() byte-for-byte.
  const indexHtmlBoot = fs.readFileSync(path.join(repoRoot, "hosts/web/index.html"), "utf8");
  const ssrMainMatch = ssrHtml.match(/<main\b[\s\S]*?<\/main>/);
  const ssrMountBlock = indexHtmlBoot.match(/<div\s+id="ssr-mount"[^>]*>\s*(<main\b[\s\S]*?<\/main>)\s*<\/div>/);
  assert.ok(ssrMountBlock, "hosts/web/index.html must contain #ssr-mount container");
  const indexMainMatch = ssrMountBlock[1].match(/<main\b[\s\S]*?<\/main>/);
  assert.ok(ssrMainMatch && indexMainMatch, "Both burin_wasm_etch_ssr_html() and #ssr-mount must contain <main>...</main>");
  assert.equal(indexMainMatch[0], ssrMainMatch[0], "hosts/web/index.html #ssr-mount <main> must match burin_wasm_etch_ssr_html() byte-for-byte");

  // Drain all initial patches and feed into BurinDomHost against fake DOM.
  const root = makeFakeDom();
  let resyncCount = 0;
  let unmountedIslands = [];
  const host = new dom.BurinDomHost({
    root,
    callbacks: {
      onResync: () => { resyncCount += 1; },
      onUnmountIsland: (id) => { unmountedIslands.push(id); },
    },
  });

  let totalDecoded = 0;
  for (let i = 0; i < 64; i++) {
    const nbytes = ex.burin_wasm_etch_drain_dom_patches();
    if (nbytes === 0) break;
    assert.equal(nbytes % dom.PATCH_SIZE, 0, `Unaligned patch byte length: ${nbytes}`);
    const ptr = ex.burin_wasm_dom_patch_buf_ptr();
    const slice = mem().subarray(ptr, ptr + nbytes);
    totalDecoded += host.applyPatchBuffer(slice);
  }
  assert.ok(totalDecoded > 0, "Expected non-zero initial DOM patches from WASM demo");
  assert.ok(host.nodes.size > 0, "BurinDomHost must index inserted nodes");
  assert.equal(host.nodes.get(14)?.getAttribute("aria-checked"), "true", "Switch node 14 must hydrate aria-checked=true");
  assert.equal(host.nodes.get(15)?.getAttribute("aria-checked"), "false", "Switch node 15 must hydrate aria-checked=false");
  assert.ok(host.nodes.get(11)?.getAttribute("data-rect"), "Inserted node 11 must carry layout data-rect");
  assert.equal(host.nodes.get(16)?.tagName, "CANVAS", "Real WASM patch stream island node 16 must have tagName CANVAS");
  assert.equal(host.nodes.get(17)?.getAttribute("aria-label"), "filter", "Filter input node 17 must have accessible aria-label");

  // Exercise real WASM toggle + text input -> binary patch -> BurinDomHost state update.
  assert.equal(ex.burin_wasm_etch_invoke_node(15), 0);
  const filterBytes = new TextEncoder().encode("shader-sdf");
  const cmdPtr = ex.burin_wasm_cmd_ptr();
  mem().set(filterBytes, cmdPtr);
  assert.equal(ex.burin_wasm_etch_set_value(17, cmdPtr, filterBytes.length), 0);
  for (let i = 0; i < 8; i++) {
    const nbytes = ex.burin_wasm_etch_drain_dom_patches();
    if (nbytes === 0) break;
    const ptr = ex.burin_wasm_dom_patch_buf_ptr();
    host.applyPatchBuffer(mem().subarray(ptr, ptr + nbytes));
  }
  assert.equal(host.nodes.get(15)?.getAttribute("aria-checked"), "true", "burin_wasm_etch_invoke_node must toggle aria-checked to true");
  assert.equal(host.nodes.get(17)?.value, "shader-sdf", "burin_wasm_etch_set_value must update input value");

  // Verify child-preserving text update, role-changing upsert, OP_SET_RECT, and recursive OP_REMOVE_NODE subtree cleanup.
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 9001, parentId: 0, text: "Parent" }));
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 10, nodeId: 9002, parentId: 9001 }));
  assert.ok(host.nodes.has(9001) && host.nodes.has(9002) && host.islands.has(9002));
  host.applyPatchBuffer(encodePatch({ op: dom.OP_SET_TEXT, nodeId: 9001, text: "Updated" }));
  assert.equal(host.nodes.get(9001).childElementCount, 1, "OP_SET_TEXT must not wipe child elements");
  host.applyPatchBuffer(encodePatch({ op: dom.OP_SET_RECT, nodeId: 9001, rect: [12, 24, 320, 180] }));
  assert.equal(host.nodes.get(9001).getAttribute("data-rect"), "12.0,24.0,320.0,180.0", "OP_SET_RECT must update data-rect");

  // Role-changing upsert replaces element tag/attributes cleanly.
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9003, parentId: 9001, text: "ClickMe" }));
  assert.equal(host.nodes.get(9003).tagName, "BUTTON");
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 8, nodeId: 9003, parentId: 9001, text: "LinkMe" }));
  assert.equal(host.nodes.get(9003).tagName, "A", "Role-changing upsert must replace DOM tag");
  assert.equal(host.nodes.get(9003).getAttribute("data-role"), "link");

  host.applyPatchBuffer(encodePatch({ op: dom.OP_REMOVE_NODE, nodeId: 9001 }));
  assert.equal(host.nodes.has(9001), false, "OP_REMOVE_NODE must remove root node");
  assert.equal(host.nodes.has(9002), false, "OP_REMOVE_NODE must recursively remove descendant node");
  assert.equal(host.islands.has(9002), false, "OP_REMOVE_NODE must recursively clean up descendant islands");

  // Verify container role-changing upsert preserves child elements even when el.children is a non-Array HTMLCollection.
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 9301, parentId: 0, text: "Box" }));
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9302, parentId: 9301, text: "Inner" }));
  const boxEl = host.nodes.get(9301);
  const rawChildren = boxEl.children;
  boxEl._rawChildren = rawChildren;
  Object.defineProperty(boxEl, "children", {
    get() {
      return {
        length: rawChildren.length,
        [Symbol.iterator]: function* () {
          for (const item of rawChildren) yield item;
        },
      };
    },
  });
  assert.equal(Array.isArray(boxEl.children), false, "Simulated HTMLCollection must not be an Array");
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 6, nodeId: 9301, parentId: 0, text: "HeadingBox" }));
  assert.equal(host.nodes.get(9301).tagName, "H2", "Container 9301 must become H2");
  assert.equal(host.nodes.get(9302).parent, host.nodes.get(9301), "Child 9302 must remain attached to replacement H2");

  // Verify OP_SET_RECT updates both data-rect and inline CSS width/height.
  host.applyPatchBuffer(encodePatch({ op: dom.OP_SET_RECT, nodeId: 14, rect: [0, 132, 73, 51] }));
  assert.equal(host.nodes.get(14).getAttribute("data-rect"), "0.0,132.0,73.0,51.0");
  assert.equal(host.nodes.get(14).style.width, "73px");
  assert.equal(host.nodes.get(14).style.height, "51px");

  // Verify OP_SET_FOCUS sets and clears focus (nodeId === 0).
  host.applyPatchBuffer(encodePatch({ op: dom.OP_SET_FOCUS, nodeId: 14, flags: 4 }));
  assert.equal(globalThis.document.activeElement, host.nodes.get(14), "OP_SET_FOCUS must focus node 14");
  host.applyPatchBuffer(encodePatch({ op: dom.OP_SET_FOCUS, nodeId: 0, flags: 0 }));
  assert.equal(globalThis.document.activeElement, null, "OP_SET_FOCUS with nodeId 0 must clear focus");

  // Verify deep-link query/hash routes in burin_wasm_etch_island_step select the matching view palette.
  const teleQuery = new TextEncoder().encode("/telemetry?tab=2#chart");
  mem().set(teleQuery, cmdPtr);
  assert.equal(ex.burin_wasm_etch_navigate(cmdPtr, teleQuery.length), 0);
  while (ex.burin_wasm_etch_drain_dom_patches() > 0) {}
  const instCount = ex.burin_wasm_etch_island_step(640, 360, 16_000_000n);
  assert.ok(instCount > 0);
  const instPtr = ex.burin_wasm_etch_island_instances_ptr();
  const firstFillR = new DataView(ex.memory.buffer, instPtr, 128).getFloat32(32, true);
  assert.ok(Math.abs(firstFillR - 0.98) < 0.02, `Expected telemetry fill R~0.98 for /telemetry?tab=2#chart, got ${firstFillR}`);

  // Verify hosts/web/index.html ships pre-rendered semantic [data-node-id] markup before JavaScript executes.
  const indexHtmlSrc = fs.readFileSync(path.join(repoRoot, "hosts/web/index.html"), "utf8");
  assert.ok(indexHtmlSrc.includes('data-node-id="10"') && indexHtmlSrc.includes('data-node-id="17"'), "hosts/web/index.html must ship pre-rendered semantic node IDs in #ssr-mount");

  // Verify OP_RESYNC stops applying stale trailing structural patches while preserving trailing route patches, and corrupt frames trigger OP_RESYNC.
  const batchWithResync = new Uint8Array(dom.PATCH_SIZE * 2);
  batchWithResync.set(encodePatch({ op: dom.OP_RESYNC }), 0);
  batchWithResync.set(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9999, parentId: 0, text: "StaleAfterResync" }), dom.PATCH_SIZE);
  host.applyPatchBuffer(batchWithResync);
  assert.equal(resyncCount, 1, "OP_RESYNC must invoke onResync callback");
  assert.equal(host.nodes.has(9999), false, "OP_RESYNC must stop applying trailing structural patches in the same batch");

  const corruptFrame = new Uint8Array(dom.PATCH_SIZE);
  corruptFrame[0] = 0xFF;
  host.applyPatchBuffer(corruptFrame);
  assert.equal(resyncCount, 2, "Corrupt patch frame must trigger OP_RESYNC");

  // Verify OP_INSERT_NODE for a new surface automatically creates section[data-surface-id] and OP_REMOVE_SURFACE removes it.
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9010, parentId: 0, surfaceId: 10, text: "SurfBtn" }));
  const autoSec10 = host.nodes.get(9010)?.parent;
  assert.ok(autoSec10 && autoSec10.getAttribute("data-surface-id") === "10", "OP_INSERT_NODE with surfaceId must auto-create surface section");
  host.applyPatchBuffer(encodePatch({ op: dom.OP_REMOVE_SURFACE, surfaceId: 10 }));
  assert.equal(root.children.includes(autoSec10), false, "OP_REMOVE_SURFACE must remove surface section");
  assert.equal(host.nodes.has(9010), false, "OP_REMOVE_SURFACE must unindex nodes inside removed surface");

  // Verify paginated binary resync (burin_wasm_etch_resync_dom) reconciles existing nodes and canvas islands in place
  // while sweeping stale nodes without DOMParser or reindex().
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 8765, parentId: 10, surfaceId: 1, text: "StaleGhost" }));
  assert.ok(host.nodes.has(8765), "Pre-resync stale node 8765 must exist");
  const prevIslandCanvas = host.islands.get(16);
  assert.ok(prevIslandCanvas, "Island 16 canvas must exist before binary resync");
  let binaryResyncNotified = false;
  const prevOnResync = host.callbacks.onResync;
  host.callbacks.onResync = (info) => {
    if (info && info.binary) binaryResyncNotified = true;
    prevOnResync?.(info);
  };
  let resyncBytes = ex.burin_wasm_etch_resync_dom();
  assert.ok(resyncBytes > 0, "burin_wasm_etch_resync_dom must emit binary resync stream");
  while (resyncBytes > 0) {
    const ptr = ex.burin_wasm_dom_patch_buf_ptr();
    host.applyPatchBuffer(mem().subarray(ptr, ptr + resyncBytes));
    resyncBytes = ex.burin_wasm_etch_drain_dom_patches();
  }
  assert.equal(binaryResyncNotified, true, "Binary resync must notify onResync({ binary: true }) on FLAG_RESYNC_END");
  assert.equal(host.nodes.has(8765), false, "Binary resync mark-and-sweep must remove stale node 8765");
  assert.equal(host.islands.get(16), prevIslandCanvas, "Binary resync must preserve live WebGL2 <canvas> element reference in place");
  assert.equal(host.nodes.get(15)?.getAttribute("aria-checked"), "true", "Binary resync must preserve toggled switch state");
  assert.equal(host.nodes.get(17)?.value, "shader-sdf", "Binary resync must preserve updated input value");

  // Verify binary resync sweeps stale surface sections and preserves promoted top-level nodes (parentId=0, surfaceId=0) when their unseen parent container is swept.
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9020, parentId: 0, surfaceId: 20, text: "StaleSurfBtn" }));
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 9400, parentId: 0, surfaceId: 0, text: "UnseenParent" }));
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9401, parentId: 9400, surfaceId: 0, text: "PromotedChild" }));
  const promotedBatch = new Uint8Array(dom.PATCH_SIZE * 4);
  promotedBatch.set(encodePatch({ op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_BEGIN, surfaceId: 1, text: "/overview" }), 0);
  promotedBatch.set(encodePatch({ op: dom.OP_INSERT_NODE, role: 5, nodeId: 10, parentId: 0, surfaceId: 1, text: "web" }), dom.PATCH_SIZE);
  promotedBatch.set(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9401, parentId: 0, surfaceId: 0, text: "PromotedChild" }), dom.PATCH_SIZE * 2);
  promotedBatch.set(encodePatch({ op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_END, surfaceId: 1, text: "/overview" }), dom.PATCH_SIZE * 3);
  host.applyPatchBuffer(promotedBatch);
  assert.equal(host.nodes.has(9400), false, "Unseen parent container 9400 must be swept");
  assert.equal(host.nodes.has(9401), true, "Promoted child 9401 with parentId=0, surfaceId=0 must remain indexed after RESYNC_END");
  assert.equal(host._collectSurfaceSections().some((s) => s.getAttribute("data-surface-id") === "20"), false, "Unseen surface section 20 must be swept on RESYNC_END");

  // Verify explicit burin_wasm_etch_resync_dom() preserves pending route operations before FLAG_RESYNC_BEGIN.
  resyncBytes = ex.burin_wasm_etch_resync_dom();
  while (resyncBytes > 0) {
    const ptr = ex.burin_wasm_dom_patch_buf_ptr();
    host.applyPatchBuffer(mem().subarray(ptr, ptr + resyncBytes));
    resyncBytes = ex.burin_wasm_etch_drain_dom_patches();
  }
  const navCanvas = new TextEncoder().encode("/canvas");
  mem().set(navCanvas, cmdPtr);
  assert.equal(ex.burin_wasm_etch_navigate(cmdPtr, navCanvas.length), 0);
  const explicitResyncBytes = ex.burin_wasm_etch_resync_dom();
  assert.ok(explicitResyncBytes >= dom.PATCH_SIZE * 2);
  const explicitPatches = dom.decodePatchBuffer(mem().subarray(ex.burin_wasm_dom_patch_buf_ptr(), ex.burin_wasm_dom_patch_buf_ptr() + explicitResyncBytes));
  assert.equal(explicitPatches[0].op, dom.OP_PUSH_ROUTE, "Explicit resync must emit pending OP_PUSH_ROUTE before FLAG_RESYNC_BEGIN");
  assert.equal(explicitPatches[0].text, "/canvas");
  assert.equal(explicitPatches[1].op, dom.OP_RESYNC);
  assert.ok((explicitPatches[1].flags & dom.PATCH_FLAG_RESYNC_BEGIN) !== 0);
  host.applyPatchBuffer(mem().subarray(ex.burin_wasm_dom_patch_buf_ptr(), ex.burin_wasm_dom_patch_buf_ptr() + explicitResyncBytes));
  while (ex.burin_wasm_etch_drain_dom_patches() > 0) {}

  // Verify button aria-pressed (including preserving aria-pressed=false on same-role upsert and fresh-host resync),
  // switch aria-checked, tablist role="tablist", and tab role="tab" + aria-selected semantics.
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9600, parentId: 0, flags: 0, text: "CommandBtn" }));
  assert.equal(host.nodes.get(9600)?.getAttribute("aria-pressed"), null, "Ordinary command button (role=1, flags=0) must omit aria-pressed");
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9601, parentId: 0, flags: dom.PATCH_FLAG_CHECKED, text: "ToggleBtn" }));
  assert.equal(host.nodes.get(9601)?.getAttribute("aria-pressed"), "true", "Checked button (role=1) must set aria-pressed=true");
  assert.equal(host.nodes.get(9601)?.getAttribute("aria-checked"), null, "Button (role=1) must not set aria-checked");
  host.applyPatchBuffer(encodePatch({ op: dom.OP_SET_CHECKED, role: 1, nodeId: 9601, flags: 0 }));
  assert.equal(host.nodes.get(9601)?.getAttribute("aria-pressed"), "false", "OP_SET_CHECKED on button (role=1) must update aria-pressed=false");
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9601, parentId: 0, flags: 0, text: "ToggleBtnRefreshed" }));
  assert.equal(host.nodes.get(9601)?.getAttribute("aria-pressed"), "false", "Same-role upsert on already identified toggle button must preserve aria-pressed=false");

  // Fresh host receiving a binary resync with an unchecked toggle button (PATCH_FLAG_TOGGLED) must emit aria-pressed="false".
  const freshRoot = makeFakeDom();
  const freshHost = new dom.BurinDomHost({ root: freshRoot });
  const freshResyncBatch = new Uint8Array(dom.PATCH_SIZE * 4);
  freshResyncBatch.set(encodePatch({ op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_BEGIN, surfaceId: 1, text: "/overview" }), 0);
  freshResyncBatch.set(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9701, parentId: 0, surfaceId: 1, flags: dom.PATCH_FLAG_TOGGLED, text: "UncheckedToggle" }), dom.PATCH_SIZE);
  freshResyncBatch.set(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9702, parentId: 0, surfaceId: 1, flags: 0, text: "CommandOnly" }), dom.PATCH_SIZE * 2);
  freshResyncBatch.set(encodePatch({ op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_END, surfaceId: 1, text: "/overview" }), dom.PATCH_SIZE * 3);
  freshHost.applyPatchBuffer(freshResyncBatch);
  assert.equal(freshHost.nodes.get(9701)?.getAttribute("aria-pressed"), "false", "Fresh host binary resync must set aria-pressed=false on unchecked toggle button");
  assert.equal(freshHost.nodes.get(9702)?.getAttribute("aria-pressed"), null, "Fresh host binary resync must omit aria-pressed on ordinary command button");
  // Resync snapshot without PATCH_FLAG_CHECKED or PATCH_FLAG_TOGGLED must clear stale aria-pressed.
  const clearResyncBatch = new Uint8Array(dom.PATCH_SIZE * 3);
  clearResyncBatch.set(encodePatch({ op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_BEGIN, surfaceId: 1, text: "/overview" }), 0);
  clearResyncBatch.set(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9701, parentId: 0, surfaceId: 1, flags: 0, text: "NowCommandOnly" }), dom.PATCH_SIZE);
  clearResyncBatch.set(encodePatch({ op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_END, surfaceId: 1, text: "/overview" }), dom.PATCH_SIZE * 2);
  freshHost.applyPatchBuffer(clearResyncBatch);
  assert.equal(freshHost.nodes.get(9701)?.getAttribute("aria-pressed"), null, "Binary resync with flags=0 must clear stale aria-pressed classification");
  freshHost.destroy();
  makeFakeDom();

  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 11, nodeId: 9602, parentId: 0, text: "Sections" }));
  assert.equal(host.nodes.get(9602)?.tagName, "DIV", "tablist (role=11) must create DIV");
  assert.equal(host.nodes.get(9602)?.getAttribute("role"), "tablist", "tablist (role=11) must set role=tablist");
  assert.equal(host.nodes.get(9602)?.getAttribute("aria-label"), "Sections", "tablist (role=11) must set aria-label");
  assert.equal(host.nodes.get(9602)?.textContent || "", "", "tablist (role=11) must not write label as child text");
  host.applyPatchBuffer(encodePatch({ op: dom.OP_SET_TEXT, role: 11, nodeId: 9602, text: "UpdatedSections" }));
  assert.equal(host.nodes.get(9602)?.getAttribute("aria-label"), "UpdatedSections", "OP_SET_TEXT on tablist must update aria-label");

  // OP_SET_CHECKED with role 0 (container) must not set aria-checked.
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 9609, parentId: 0, text: "" }));
  host.applyPatchBuffer(encodePatch({ op: dom.OP_SET_CHECKED, role: 0, nodeId: 9609, flags: dom.PATCH_FLAG_CHECKED }));
  assert.equal(host.nodes.get(9609)?.getAttribute("aria-checked"), null, "OP_SET_CHECKED on container (role=0) must not set aria-checked");

  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 12, nodeId: 9603, parentId: 9602, flags: dom.PATCH_FLAG_CHECKED, text: "Overview" }));
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 12, nodeId: 9604, parentId: 9602, flags: 0, text: "Metrics" }));
  assert.equal(host.nodes.get(9603)?.tagName, "BUTTON", "tab (role=12) must create BUTTON");
  assert.equal(host.nodes.get(9603)?.getAttribute("role"), "tab", "tab (role=12) must set role=tab");
  assert.equal(host.nodes.get(9603)?.getAttribute("aria-selected"), "true", "Checked tab (role=12) must set aria-selected=true");
  assert.equal(host.nodes.get(9604)?.getAttribute("aria-selected"), "false", "Unchecked tab (role=12) must set aria-selected=false");
  host.applyPatchBuffer(encodePatch({ op: dom.OP_SET_CHECKED, role: 12, nodeId: 9604, flags: dom.PATCH_FLAG_CHECKED }));
  assert.equal(host.nodes.get(9604)?.getAttribute("aria-selected"), "true", "OP_SET_CHECKED on tab (role=12) must update aria-selected=true");
  // Role change must clear inapplicable ARIA state attributes.
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 2, nodeId: 9604, parentId: 9602, flags: dom.PATCH_FLAG_CHECKED, text: "Switched" }));
  assert.equal(host.nodes.get(9604)?.getAttribute("role"), "switch");
  assert.equal(host.nodes.get(9604)?.getAttribute("aria-checked"), "true");
  assert.equal(host.nodes.get(9604)?.getAttribute("aria-selected"), null, "Role change from tab to switch must clear aria-selected");
  assert.equal(host.nodes.get(9604)?.getAttribute("aria-pressed"), null, "Role change from tab to switch must clear aria-pressed");

  // Verify WebGL2 uber fragment shader includes per-corner sdRoundedBox4 and straight-alpha output matching WGSL/Metal,
  // and BurinWebGL2Island configures gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA, gl.ONE, gl.ONE_MINUS_SRC_ALPHA by default
  // (or gl.ONE when premultipliedFragmentOutput: true is requested for premultiplied custom shaders).
  assert.ok(dom.WEBGL2_UBER_FRAGMENT_GLSL.includes("float sdRoundedBox4("), "WEBGL2_UBER_FRAGMENT_GLSL must define per-corner sdRoundedBox4");
  assert.ok(dom.WEBGL2_UBER_FRAGMENT_GLSL.includes("fragColor = out_col;"), "WEBGL2_UBER_FRAGMENT_GLSL must output straight-alpha out_col");
  const blendCalls = [];
  const clearColorCalls = [];
  const fakeGl = {
    VERTEX_SHADER: 1, FRAGMENT_SHADER: 2, COMPILE_STATUS: 3, LINK_STATUS: 4,
    TEXTURE0: 5, TEXTURE1: 6, TEXTURE_2D: 7, TEXTURE_MIN_FILTER: 8, TEXTURE_MAG_FILTER: 9,
    TEXTURE_WRAP_S: 10, TEXTURE_WRAP_T: 11, LINEAR: 12, CLAMP_TO_EDGE: 13,
    UNPACK_ALIGNMENT: 14, RGBA8: 15, RGBA: 16, R8: 17, RED: 18, UNSIGNED_BYTE: 19,
    ARRAY_BUFFER: 20, FLOAT: 21, UNSIGNED_INT: 22, COLOR_BUFFER_BIT: 23, BLEND: 24,
    ONE: 100, SRC_ALPHA: 101, ONE_MINUS_SRC_ALPHA: 102, STREAM_DRAW: 25, TRIANGLES: 26,
    createShader: () => ({}), shaderSource: () => {}, compileShader: () => {},
    getShaderParameter: () => true, deleteShader: () => {},
    createProgram: () => ({}), attachShader: () => {}, linkProgram: () => {},
    getProgramParameter: () => true, deleteProgram: () => {},
    createVertexArray: () => ({}), bindVertexArray: () => {}, deleteVertexArray: () => {},
    createBuffer: () => ({}), bindBuffer: () => {}, bufferData: () => {}, deleteBuffer: () => {},
    createTexture: () => ({}), activeTexture: () => {}, bindTexture: () => {},
    texParameteri: () => {}, pixelStorei: () => {}, texImage2D: () => {}, deleteTexture: () => {},
    getUniformLocation: () => ({}), enableVertexAttribArray: () => {},
    vertexAttribPointer: () => {}, vertexAttribIPointer: () => {}, vertexAttribDivisor: () => {},
    viewport: () => {}, clearColor: (...args) => { clearColorCalls.push(args); }, clear: () => {},
    enable: () => {}, blendFuncSeparate: (...args) => { blendCalls.push(args); },
    useProgram: () => {}, uniform2f: () => {}, uniform1i: () => {}, drawArraysInstanced: () => {},
  };
  const fakeCanvas = { width: 120, height: 80, getContext: () => fakeGl };
  const glIsland = new dom.BurinWebGL2Island(fakeCanvas, { wasmExports: ex });
  glIsland.drawInstances(120, 80, new Uint8Array(128), [0.2, 0.4, 0.8, 0.5]);
  assert.deepEqual(clearColorCalls[0], [0.1, 0.2, 0.4, 0.5], "drawInstances must premultiply clearColor by alpha");
  assert.deepEqual(blendCalls[0], [101, 102, 100, 102], "drawInstances must default to straight-alpha blendFuncSeparate(SRC_ALPHA, ONE_MINUS_SRC_ALPHA, ONE, ONE_MINUS_SRC_ALPHA)");
  glIsland.destroy();

  const premultIsland = new dom.BurinWebGL2Island(fakeCanvas, { wasmExports: ex, premultipliedFragmentOutput: true });
  premultIsland.drawInstances(120, 80, new Uint8Array(128), [0.2, 0.4, 0.8, 0.5]);
  assert.deepEqual(blendCalls[1], [100, 102, 100, 102], "premultipliedFragmentOutput: true must select premultiplied blendFuncSeparate(ONE, ONE_MINUS_SRC_ALPHA, ONE, ONE_MINUS_SRC_ALPHA)");
  premultIsland.destroy();

  // Verify two-pass multiply batching preserves normal -> multiply -> multiply -> normal order and restores normal state.
  assert.ok(dom.WEBGL2_UBER_FRAGMENT_GLSL.includes("const uint FLAG_BLEND_MULTIPLY = 32u;"), "WEBGL2_UBER_FRAGMENT_GLSL must define FLAG_BLEND_MULTIPLY");
  const mulOps = [];
  let curBaseOffset = 0;
  const mulGl = Object.assign({}, fakeGl, {
    ZERO: 103,
    DST_COLOR: 104,
    ONE_MINUS_DST_ALPHA: 105,
    vertexAttribPointer: (loc, _size, _type, _norm, _stride, offset) => {
      if (loc === 0) curBaseOffset = offset;
    },
    vertexAttribIPointer: () => {},
    blendFuncSeparate: (...args) => { mulOps.push({ op: "blend", args }); },
    drawArraysInstanced: (_mode, _first, _count, instCount) => {
      mulOps.push({ op: "draw", base: curBaseOffset, instCount });
    },
  });
  const mulIsland = new dom.BurinWebGL2Island({ width: 120, height: 80, getContext: () => mulGl }, { wasmExports: ex });
  // Normal frame on Uint8Array must keep single-draw fast path without allocating DataView.
  const normalInsts = new Uint8Array(3 * 128);
  const OrigDataView = globalThis.DataView;
  let dataViewAllocs = 0;
  globalThis.DataView = function CountingDataView(...args) {
    dataViewAllocs += 1;
    return new OrigDataView(...args);
  };
  try {
    mulIsland.drawInstances(120, 80, normalInsts, [0.2, 0.4, 0.8, 1.0]);
  } finally {
    globalThis.DataView = OrigDataView;
  }
  assert.equal(dataViewAllocs, 0, "Normal Uint8Array frame must not allocate DataView for multiply detection");
  assert.deepEqual(mulOps, [
    { op: "blend", args: [101, 102, 100, 102] },
    { op: "draw", base: 0, instCount: 3 },
  ], "Normal frame must remain a single instanced draw call");
  mulOps.length = 0;

  const mixedInsts = new Uint8Array(4 * 128);
  const mixedDv = new DataView(mixedInsts.buffer);
  mixedDv.setUint32(0 * 128 + 112, 0, true); // normal rect
  mixedDv.setUint32(1 * 128 + 112, 6, true); // multiply image #1
  mixedDv.setUint32(1 * 128 + 116, 32, true);
  mixedDv.setUint32(2 * 128 + 112, 6, true); // overlapping multiply image #2
  mixedDv.setUint32(2 * 128 + 116, 32, true);
  mixedDv.setUint32(3 * 128 + 112, 6, true); // trailing normal image
  mulIsland.drawInstances(120, 80, mixedInsts, [0.2, 0.4, 0.8, 1.0]);
  assert.deepEqual(mulOps, [
    { op: "blend", args: [101, 102, 100, 102] },
    { op: "draw", base: 0, instCount: 1 },
    { op: "blend", args: [104, 102, 103, 100] },
    { op: "draw", base: 128, instCount: 1 },
    { op: "blend", args: [105, 100, 100, 102] },
    { op: "draw", base: 128, instCount: 1 },
    { op: "blend", args: [101, 102, 100, 102] },
    { op: "blend", args: [104, 102, 103, 100] },
    { op: "draw", base: 256, instCount: 1 },
    { op: "blend", args: [105, 100, 100, 102] },
    { op: "draw", base: 256, instCount: 1 },
    { op: "blend", args: [101, 102, 100, 102] },
    { op: "draw", base: 384, instCount: 1 },
  ], "BurinWebGL2Island must run 2-pass multiply per multiply image and restore normal blend immediately");
  assert.equal(curBaseOffset, 0, "BurinWebGL2Island must restore VAO base attrib offset to 0 after multiply frame");
  mulIsland.destroy();

  unmountedIslands = [];
  assert.ok(host.islands.has(16), "Island 16 must remain mounted before destroy()");
  host.destroy();
  assert.ok(unmountedIslands.includes(16), "destroy() must invoke onUnmountIsland for mounted islands");

  checkEtchMetadataReplay(ex);
}


async function checkSurfaceAssetLeaseAndLifecycleParity() {
  // 1. Binary glTF 2.0 (.glb) container builder (including Float32Array views) & strict bounds parser
  const floatVerts = new Float32Array([0, 0, 0, 1, 0, 0, 0, 1, 0]);
  const validGlb = dom.buildGlbContainer(
    {
      asset: { version: "2.0", generator: "burin-test" },
      scenes: [{ nodes: [0] }],
      nodes: [{ name: "RootRig", mesh: 0 }],
      materials: [{ name: "Mat0" }],
      meshes: [{ primitives: [{ attributes: { POSITION: 0 } }] }],
      accessors: [{ bufferView: 0, componentType: 5126, count: 3, type: "VEC3" }],
      bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 36 }],
      buffers: [{ byteLength: 36 }],
    },
    floatVerts,
  );
  const parsed = dom.parseGlbContainer(validGlb);
  assert.equal(parsed.version, 2, "parseGlbContainer must report glTF version 2");
  assert.equal(parsed.summary.meshCount, 1, "parseGlbContainer must count meshes");
  assert.equal(parsed.summary.bufferByteLength, 36, "buildGlbContainer must accept Float32Array typed array views");

  // Valid GLB with an unknown trailing extension chunk must be accepted (unknown chunks skipped per glTF 2.0)
  const extChunk = new Uint8Array(12);
  const extDv = new DataView(extChunk.buffer);
  extDv.setUint32(0, 4, true);
  extDv.setUint32(4, 0x54534554, true); // "TEST"
  const glbWithExt = new Uint8Array(validGlb.byteLength + extChunk.byteLength);
  glbWithExt.set(validGlb, 0);
  glbWithExt.set(extChunk, validGlb.byteLength);
  new DataView(glbWithExt.buffer).setUint32(8, glbWithExt.byteLength, true);
  const parsedExt = dom.parseGlbContainer(glbWithExt);
  assert.equal(parsedExt.summary.meshCount, 1, "parseGlbContainer must skip unknown 4-byte-aligned extension chunks");

  // Reject malformed .glb inputs: bad magic, negative byteOffset, out-of-bounds accessor span, bad mesh primitive index, excessive vertices
  const badMagic = validGlb.slice();
  badMagic[0] = 0x00;
  assert.throws(() => dom.parseGlbContainer(badMagic), /ERR_GLB_BAD_MAGIC/, "Must reject invalid GLB magic");

  const negOffsetGlb = dom.buildGlbContainer(
    {
      asset: { version: "2.0" },
      bufferViews: [{ buffer: 0, byteOffset: -4, byteLength: 16 }],
      buffers: [{ byteLength: 36 }],
    },
    floatVerts,
  );
  assert.throws(() => dom.parseGlbContainer(negOffsetGlb), /ERR_GLB_INVALID_BUFFERVIEW_OFFSET/, "Must reject negative bufferView.byteOffset");

  const oobAccGlb = dom.buildGlbContainer(
    {
      asset: { version: "2.0" },
      bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 36 }],
      accessors: [{ bufferView: 0, byteOffset: 24, componentType: 5126, count: 3, type: "VEC3" }],
      buffers: [{ byteLength: 36 }],
    },
    floatVerts,
  );
  assert.throws(() => dom.parseGlbContainer(oobAccGlb), /ERR_GLB_ACCESSOR_OUT_OF_BOUNDS/, "Must reject accessor exceeding bufferView.byteLength");

  const badMeshRefGlb = dom.buildGlbContainer(
    {
      asset: { version: "2.0" },
      bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 36 }],
      accessors: [{ bufferView: 0, componentType: 5126, count: 3, type: "VEC3" }],
      meshes: [{ primitives: [{ attributes: { POSITION: 9 } }] }],
      buffers: [{ byteLength: 36 }],
    },
    floatVerts,
  );
  assert.throws(() => dom.parseGlbContainer(badMeshRefGlb), /ERR_GLB_INVALID_PRIMITIVE_ATTRIBUTE/, "Must reject out-of-range mesh attribute accessor index");

  // 2. Async WebGL2 context loss/restore, suspended restore atlas preservation, and destroyed island no-op
  const makeAsyncFakeCanvas = () => {
    let lost = false;
    let drawCalls = 0;
    let texUploads = 0;
    let loseCalls = 0;
    let restoreCalls = 0;
    const uploadedTextures = [];
    const listeners = { webglcontextlost: [], webglcontextrestored: [] };
    const dispatch = (type) => {
      for (const fn of (listeners[type] || []).slice()) {
        fn({ preventDefault() {} });
      }
    };
    const loseExt = {
      loseContext: () => {
        loseCalls += 1;
        lost = true;
        queueMicrotask(() => dispatch("webglcontextlost"));
      },
      restoreContext: () => {
        restoreCalls += 1;
        queueMicrotask(() => {
          lost = false;
          dispatch("webglcontextrestored");
        });
      },
    };
    const gl = {
      VERTEX_SHADER: 1, FRAGMENT_SHADER: 2, COMPILE_STATUS: 3, LINK_STATUS: 4,
      TEXTURE0: 5, TEXTURE1: 6, TEXTURE_2D: 7, TEXTURE_MIN_FILTER: 8, TEXTURE_MAG_FILTER: 9,
      TEXTURE_WRAP_S: 10, TEXTURE_WRAP_T: 11, LINEAR: 12, CLAMP_TO_EDGE: 13,
      UNPACK_ALIGNMENT: 14, RGBA8: 15, RGBA: 16, R8: 17, RED: 18, UNSIGNED_BYTE: 19,
      ARRAY_BUFFER: 20, FLOAT: 21, UNSIGNED_INT: 22, COLOR_BUFFER_BIT: 23, BLEND: 24,
      ONE: 100, SRC_ALPHA: 101, ONE_MINUS_SRC_ALPHA: 102, STREAM_DRAW: 25, TRIANGLES: 26,
      isContextLost: () => lost,
      createShader: () => (lost ? null : {}),
      shaderSource: (sh) => { if (!sh) throw new Error("shaderSource(null)"); },
      compileShader: (sh) => { if (!sh) throw new Error("compileShader(null)"); },
      getShaderParameter: (sh) => Boolean(sh),
      getShaderInfoLog: () => "lost",
      deleteShader: () => {},
      createProgram: () => (lost ? null : {}),
      attachShader: () => {}, linkProgram: () => {},
      getProgramParameter: (p) => Boolean(p),
      getProgramInfoLog: () => "lost",
      deleteProgram: () => {},
      createVertexArray: () => ({}), bindVertexArray: () => {}, deleteVertexArray: () => {},
      createBuffer: () => ({}), bindBuffer: () => {}, bufferData: () => {}, deleteBuffer: () => {},
      createTexture: () => ({}), activeTexture: () => {}, bindTexture: () => {},
      texParameteri: () => {}, pixelStorei: () => {},
      texImage2D: (_t, _l, _ifmt, w, h, _b, _f, _ty, data) => { texUploads += 1; uploadedTextures.push({ w, h, bytes: data ? Uint8Array.from(data) : null }); },
      deleteTexture: () => {},
      getUniformLocation: () => ({}), enableVertexAttribArray: () => {},
      vertexAttribPointer: () => {}, vertexAttribIPointer: () => {}, vertexAttribDivisor: () => {},
      viewport: () => {}, clearColor: () => {}, clear: () => {},
      enable: () => {}, blendFuncSeparate: () => {},
      useProgram: () => {}, uniform2f: () => {}, uniform1i: () => {},
      drawArraysInstanced: () => { drawCalls += 1; },
      getExtension: (name) => (name === "WEBGL_lose_context" ? loseExt : null),
    };
    return {
      width: 120,
      height: 80,
      getContext: () => gl,
      addEventListener: (t, fn) => { (listeners[t] = listeners[t] || []).push(fn); },
      removeEventListener: (t, fn) => {
        const arr = listeners[t] || [];
        const i = arr.indexOf(fn);
        if (i >= 0) arr.splice(i, 1);
      },
      triggerContextLost: () => { lost = true; dispatch("webglcontextlost"); },
      triggerContextRestored: () => { lost = false; dispatch("webglcontextrestored"); },
      stats: () => ({ drawCalls, texUploads, loseCalls, restoreCalls, lost, uploadedTextures }),
    };
  };

  // A permanently busy GPU must never accumulate Wasm views or block the
  // state producer. Only fresh bytes are submitted once capacity returns.
  {
    const canvas = makeAsyncFakeCanvas();
    const island = new dom.BurinWebGL2Island(canvas);
    const gl = island.gl;
    let serial = 0, completed = 0, flushes = 0, failCreate = false, failWait = false;
    const deleted = [], uploaded = [];
    Object.assign(gl, {
      SYNC_GPU_COMMANDS_COMPLETE: 1, TIMEOUT_EXPIRED: 2, ALREADY_SIGNALED: 3,
      CONDITION_SATISFIED: 4, WAIT_FAILED: 5,
      fenceSync: (kind, flags) => {
        assert.equal(kind, 1);
        assert.equal(flags, 0);
        return failCreate ? null : { id: ++serial };
      },
      clientWaitSync: ({ id }, flags, timeout) => {
        assert.equal(flags, 0);
        assert.equal(timeout, 0);
        if (failWait) return gl.WAIT_FAILED;
        return id <= completed ? (id % 2 ? gl.CONDITION_SATISFIED : gl.ALREADY_SIGNALED) : gl.TIMEOUT_EXPIRED;
      },
      deleteSync: ({ id }) => deleted.push(id),
      flush: () => ++flushes,
      bufferData: (_, bytes) => uploaded.push(bytes[0]),
    });
    const bytes = new Uint8Array(128);
    const offer = n => {
      bytes[0] = n;
      return island.tryDrawInstances(120, 80, bytes);
    };
    assert.equal(offer(1), true);
    assert.equal(offer(2), true);
    for (let i = 3; i <= 100; i++) assert.equal(offer(i), false);
    assert.deepEqual(uploaded, [1, 2]);
    assert.equal(flushes, 2);
    completed = 1;
    assert.equal(offer(101), true);
    assert.deepEqual(uploaded, [1, 2, 101]);
    assert.deepEqual(deleted, [1]);
    for (let cycle = 0; cycle < 3; cycle++) {
      island.suspend();
      assert.equal(offer(102), false);
      assert.equal(island.resume(), true);
      assert.equal(offer(102), false, "resume must not open a third in-flight slot");
      assert.deepEqual(deleted, [1], "same-context suspension retains busy fences");
      assert.equal(flushes, 3);
    }
    completed = 3;
    assert.equal(offer(103), true);
    assert.deepEqual(deleted, [1, 2, 3]);
    canvas.triggerContextLost();
    assert.equal(offer(104), false);
    canvas.triggerContextRestored();
    assert.equal(offer(105), true);
    assert.deepEqual(deleted, [1, 2, 3], "do not delete old-context syncs");
    completed = 5;
    failCreate = true;
    assert.equal(offer(106), true);
    assert.equal(offer(107), false);
    island.suspend();
    assert.equal(island.resume(), true);
    failCreate = false;
    assert.equal(offer(108), false, "retry a missing barrier without another draw");
    completed = 6;
    assert.equal(offer(109), true);
    assert.equal(offer(110), true);
    const draws = uploaded.length;
    failWait = true;
    assert.equal(offer(111), false);
    assert.equal(offer(112), false);
    failWait = false;
    assert.equal(offer(113), false, "issue one barrier covering both failed polls");
    assert.equal(serial, 9);
    for (let i = 0; i < 3; i++)
      assert.equal(offer(114), false, "a pending recovery barrier must not admit a third frame");
    assert.equal(uploaded.length, draws);
    assert.equal(serial, 9, "timeouts must reuse the same barrier");
    failWait = true;
    assert.equal(offer(115), false, "the recovery fence can also fail");
    failWait = false;
    assert.equal(offer(116), false);
    island.suspend();
    assert.equal(island.resume(), true);
    assert.equal(offer(117), false);
    assert.equal(uploaded.length, draws);
    completed = 10;
    assert.equal(offer(118), true);
    island.suspend();
    assert.deepEqual(deleted, [1, 2, 3, 5, 6, 7, 8, 9, 10]);
    island.destroy();
    island.destroy();
    assert.equal(offer(119), false);
    assert.deepEqual(deleted, [1, 2, 3, 5, 6, 7, 8, 9, 10, 11]);
    assert.deepEqual(uploaded, [1, 2, 101, 103, 105, 106, 109, 110, 118]);
  }

  const c1 = makeAsyncFakeCanvas();
  const c2 = makeAsyncFakeCanvas();
  const c3 = makeAsyncFakeCanvas();
  const island1 = new dom.BurinWebGL2Island(c1);
  const island2 = new dom.BurinWebGL2Island(c2);
  const island3 = new dom.BurinWebGL2Island(c3);
  island1.uploadGlyphAtlasR8(16, 16, new Uint8Array(256).fill(0x7f));
  island1.drawInstances(120, 80, new Uint8Array(128));
  assert.equal(c1.stats().drawCalls, 1);

  // Release context asynchronously, then resume() — must NOT crash while context is still lost
  island1.suspend({ releaseContext: true });
  await Promise.resolve();
  assert.equal(island1.contextLost, true);
  assert.equal(island1.resume(), false, "resume() must defer resource init while async context restore is pending");
  await Promise.resolve();
  assert.equal(island1.contextLost, false, "webglcontextrestored must complete async restore");
  island1.drawInstances(120, 80, new Uint8Array(128));
  assert.equal(c1.stats().drawCalls, 2, "Restored island must draw instances after async webglcontextrestored");

  // Context restore occurring while suspended must NOT leave atlases blank when resumed later
  island1.suspend();
  c1.triggerContextLost();
  c1.triggerContextRestored();
  const uploadsBeforeResume = c1.stats().uploadedTextures.length;
  assert.equal(island1.resume(), true);
  const newUploads = c1.stats().uploadedTextures.slice(uploadsBeforeResume);
  const glyphUpload = newUploads.find((u) => u.w === 16 && u.h === 16 && u.bytes && u.bytes.length === 256 && u.bytes[0] === 0x7f && u.bytes[255] === 0x7f);
  assert.ok(glyphUpload, "resume() after suspended context restore must re-upload cached 16x16 0x7f glyph atlas");

  // Destroyed island must remain dead on resume()
  const cDead = makeAsyncFakeCanvas();
  const deadIsland = new dom.BurinWebGL2Island(cDead);
  deadIsland.destroy();
  assert.equal(deadIsland.destroyed, true);
  assert.equal(deadIsland.resume(), false, "resume() on destroyed island must return false and stay dead");
  assert.equal(deadIsland.suspend(), false, "suspend() on destroyed island must return false");

  // 3. BurinSurfaceAssetLeaseHost security, lease limits, release, revocation, and eviction cleanup
  const makeMockPort = () => {
    const outbox = [];
    const transfers = [];
    const listeners = [];
    return {
      outbox,
      transfers,
      listeners,
      postMessage(msg, transferList = []) {
        outbox.push(msg);
        transfers.push(transferList);
      },
      addEventListener(type, fn) {
        if (type === "message") listeners.push(fn);
      },
      removeEventListener(type, fn) {
        const i = listeners.indexOf(fn);
        if (i >= 0) listeners.splice(i, 1);
      },
      emitFromSurface(data) {
        for (const fn of listeners.slice()) fn({ data });
      },
    };
  };

  const poseEvents = [];
  const evictedSurfaces = [];
  const leaseHost = new dom.BurinSurfaceAssetLeaseHost({
    maxActiveWebGL2Contexts: 2,
    maxLeasesPerSurface: 2,
    maxSingleAssetBytes: 1024,
    evictionTimeoutMs: 25,
    onScenePose: (ev) => poseEvents.push(ev),
    onEvictSurface: (surfaceId, reason) => evictedSurfaces.push({ surfaceId, reason }),
  });

  // Oversized asset rejected before copy
  assert.throws(
    () => leaseHost.registerAsset("huge.bin", { bytes: new Uint8Array(2048) }),
    /ERR_ASSET_TOO_LARGE/,
    "registerAsset must reject oversized buffers before copying",
  );

  leaseHost.registerAsset("hero_rig.glb", { bytes: validGlb, mimeType: "model/gltf-binary" });
  const mp4Bytes = new Uint8Array([0x00, 0x00, 0x00, 0x18, 0x66, 0x74, 0x79, 0x70]);
  leaseHost.registerAsset("intro_cut.mp4", { bytes: mp4Bytes, mimeType: "video/mp4" });
  leaseHost.registerAsset("oneshot.bin", { bytes: new Uint8Array([1, 2, 3, 4]), oneShot: true });

  const port1 = makeMockPort();
  const port2 = makeMockPort();
  const port3 = makeMockPort();

  leaseHost.attachSurface("surf-1", {
    target: port1,
    island: island1,
    allowedAssets: ["hero_rig.glb", "intro_cut.mp4", "oneshot.bin"],
    usesWebGL2: true,
    enforceSuspendAck: true,
  });
  leaseHost.attachSurface("surf-2", {
    target: port2,
    island: island2,
    allowedAssets: ["intro_cut.mp4"],
    usesWebGL2: true,
  });

  // Lease deduplication per (surfaceId, assetId)
  port1.emitFromSurface({ type: "surface:lease_req", reqId: "L-1", assetId: "hero_rig.glb" });
  const lease1 = port1.outbox.at(-1);
  assert.equal(lease1?.ok, true);
  port1.emitFromSurface({ type: "surface:lease_req", reqId: "L-1B", assetId: "hero_rig.glb" });
  assert.equal(port1.outbox.at(-1)?.leaseId, lease1.leaseId, "Repeated lease_req for same asset must deduplicate leaseId");

  // Cross-surface leaseId reuse must fail with ERR_INVALID_LEASE
  port2.emitFromSurface({ type: "surface:scene_pose", reqId: "X-1", leaseId: lease1.leaseId, camera: { fov: 45 } });
  assert.equal(port2.outbox.at(-1)?.type, "host:frame_ack");
  assert.equal(port2.outbox.at(-1)?.error, "ERR_INVALID_LEASE");

  // Mismatched surfaceId on scene_pose must reply with host:frame_ack, and unknown message types must be ignored
  port2.emitFromSurface({ type: "surface:scene_pose", reqId: "M-1", surfaceId: "surf-1", leaseId: lease1.leaseId });
  assert.equal(port2.outbox.at(-1)?.type, "host:frame_ack", "Mismatched surfaceId on scene_pose must reply with host:frame_ack");
  assert.equal(port2.outbox.at(-1)?.error, "ERR_SURFACE_MISMATCH");
  const outLenBeforeUnknown = port2.outbox.length;
  port2.emitFromSurface({ type: "surface:unknown_op", surfaceId: "surf-1" });
  assert.equal(port2.outbox.length, outLenBeforeUnknown, "Unknown message types must be ignored");

  // Non-object camera in scene_pose must be sanitized to null
  port1.emitFromSurface({ type: "surface:scene_pose", reqId: "P-BADCAM", leaseId: lease1.leaseId, camera: "not-an-object" });
  assert.equal(poseEvents.at(-1)?.camera, null, "Non-object camera must be sanitized to null");

  // Explicit lease release
  port1.emitFromSurface({ type: "surface:lease_release", reqId: "REL-1", leaseId: lease1.leaseId });
  assert.equal(port1.outbox.at(-1)?.type, "host:lease_released");
  assert.equal(port1.outbox.at(-1)?.ok, true);

  // oneShot asset transfer revokes asset after first fetch
  port1.emitFromSurface({ type: "surface:asset_req", reqId: "OS-1", assetId: "oneshot.bin" });
  assert.equal(port1.outbox.at(-1)?.ok, true);
  port1.emitFromSurface({ type: "surface:asset_req", reqId: "OS-2", assetId: "oneshot.bin" });
  assert.equal(port1.outbox.at(-1)?.error, "ERR_ASSET_NOT_FOUND", "oneShot asset must be unregistered after first transfer");

  // Suspending surf-1 rejects both lease_req and asset_req, and surface:suspend_ack cancels eviction watchdog
  leaseHost.attachSurface("surf-3", {
    target: port3,
    island: island3,
    allowedAssets: ["hero_rig.glb"],
    usesWebGL2: true,
    enforceSuspendAck: true,
  });
  const surf1SuspendMsg = port1.outbox.at(-1);
  assert.equal(surf1SuspendMsg?.type, "host:suspend");
  assert.ok(Number.isInteger(surf1SuspendMsg?.suspendId) && surf1SuspendMsg.suspendId > 0);
  port1.emitFromSurface({ type: "surface:suspend_ack", suspendId: surf1SuspendMsg.suspendId });
  port1.emitFromSurface({ type: "surface:lease_req", reqId: "S-L", assetId: "hero_rig.glb" });
  assert.equal(port1.outbox.at(-1)?.error, "ERR_SURFACE_SUSPENDED");
  port1.emitFromSurface({ type: "surface:asset_req", reqId: "S-A", assetId: "intro_cut.mp4" });
  assert.equal(port1.outbox.at(-1)?.error, "ERR_SURFACE_SUSPENDED");

  // Evicting surf-3 on missing suspend_ack must clean up listener, leases, and surface entry
  port3.emitFromSurface({ type: "surface:lease_req", reqId: "L-3", assetId: "hero_rig.glb" });
  assert.equal(port3.outbox.at(-1)?.ok, true);
  leaseHost.suspendSurface("surf-3", "tab_hidden");
  await new Promise((r) => setTimeout(r, 40));
  assert.equal(evictedSurfaces.length, 1, "Only uncooperative surf-3 (not acked surf-1) must be evicted");
  assert.equal(evictedSurfaces[0].surfaceId, "surf-3");
  assert.equal(port3.listeners.length, 0, "Evicted surface message listener must be removed");
  assert.equal(leaseHost.surfaces.has("surf-3"), false, "Evicted surface record must be detached");

  // Regression 1: valid surface:suspend_ack must post host:suspend_ack_ok back to surface with reqId
  port1.emitFromSurface({ type: "surface:suspend_ack", reqId: "ACK-42", suspendId: surf1SuspendMsg.suspendId });
  const ackMsg = port1.outbox.at(-1);
  assert.equal(ackMsg?.type, "host:suspend_ack_ok");
  assert.equal(ackMsg?.surfaceId, "surf-1");
  assert.equal(ackMsg?.reqId, "ACK-42");
  assert.equal(ackMsg?.ok, true);

  // Regression 2: resumeSurface on a destroyed island must return false and must NOT displace active contexts
  const destroyedIsland = new dom.BurinWebGL2Island(makeAsyncFakeCanvas());
  const port4 = makeMockPort();
  leaseHost.attachSurface("surf-4", {
    target: port4,
    island: destroyedIsland,
    allowedAssets: ["hero_rig.glb"],
    usesWebGL2: true,
  });
  leaseHost.suspendSurface("surf-4", "test");
  destroyedIsland.destroy();
  const activeBefore = leaseHost.activeWebGL2ContextCount();
  assert.equal(leaseHost.resumeSurface("surf-4"), false, "Destroyed island must fail resumeSurface");
  assert.equal(leaseHost.surfaces.get("surf-4")?.suspended, true, "Destroyed island surface must remain suspended");
  assert.equal(leaseHost.activeWebGL2ContextCount(), activeBefore, "Destroyed island must not displace active contexts");

  // Regression 3: rapid suspend/resume while async restoreContext is pending must not wedge restore
  const asyncCanvas = makeAsyncFakeCanvas();
  const asyncIsland = new dom.BurinWebGL2Island(asyncCanvas);
  let loseCalls = 0;
  let restoreCalls = 0;
  let glLostFlag = false;
  asyncIsland.gl.isContextLost = () => glLostFlag;
  asyncIsland.gl.getExtension = (name) => {
    if (name !== "WEBGL_lose_context") return null;
    return {
      loseContext() {
        loseCalls += 1;
        glLostFlag = true;
      },
      restoreContext() {
        restoreCalls += 1;
      },
    };
  };
  assert.equal(asyncIsland.suspend({ releaseContext: true }), true);
  assert.equal(loseCalls, 1);
  asyncIsland._onContextLost({ preventDefault() {} });
  assert.equal(asyncIsland.resume(), false, "Async restore must return false until webglcontextrestored fires");
  assert.equal(restoreCalls, 1);
  // Rapidly re-suspend (without releaseContext) BEFORE webglcontextrestored arrives
  assert.equal(asyncIsland.suspend(), true);
  assert.equal(loseCalls, 1, "Must not call loseContext again while already lost/restoring");
  // Now async restore completes while suspended
  glLostFlag = false;
  asyncIsland._onContextRestored();
  // Next resume must succeed immediately without calling restoreContext on a live context
  assert.equal(asyncIsland.resume(), true, "Subsequent resume must succeed without wedging _restorePending");
  assert.equal(restoreCalls, 1, "Must not call restoreContext on already-live context");
  asyncIsland.destroy();

  // Regression 4: parseGlbContainer bounds buffer[0].byteLength, empty buffers, MAT2/MAT3 alignment, and acc.sparse
  const buildGlb = (jsonObj, binBytes) => {
    const enc = new TextEncoder();
    const rawJson = enc.encode(JSON.stringify(jsonObj));
    const jsonPad = (4 - (rawJson.byteLength & 3)) & 3;
    const jsonLen = rawJson.byteLength + jsonPad;
    const binPad = binBytes ? ((4 - (binBytes.byteLength & 3)) & 3) : 0;
    const binLen = binBytes ? (binBytes.byteLength + binPad) : 0;
    const totalLen = 12 + 8 + jsonLen + (binBytes ? (8 + binLen) : 0);
    const out = new Uint8Array(totalLen);
    const dv = new DataView(out.buffer);
    dv.setUint32(0, 0x46546c67, true);
    dv.setUint32(4, 2, true);
    dv.setUint32(8, totalLen, true);
    dv.setUint32(12, jsonLen, true);
    dv.setUint32(16, 0x4e4f534a, true);
    out.set(rawJson, 20);
    for (let i = 0; i < jsonPad; i++) out[20 + rawJson.byteLength + i] = 0x20;
    if (binBytes) {
      const binOff = 20 + jsonLen;
      dv.setUint32(binOff, binLen, true);
      dv.setUint32(binOff + 4, 0x004e4942, true);
      out.set(binBytes, binOff + 8);
    }
    return out;
  };
  // 4a: bufferView exceeding buffers[0].byteLength (even if <= padded binChunk.byteLength) must fail
  assert.throws(
    () => dom.parseGlbContainer(buildGlb({
      asset: { version: "2.0" },
      buffers: [{ byteLength: 5 }],
      bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 8 }],
    }, new Uint8Array(5))),
    /ERR_GLB_BUFFERVIEW_OUT_OF_BOUNDS/,
  );
  // 4b: bufferView referencing buffer index when buffers array is empty must fail
  assert.throws(
    () => dom.parseGlbContainer(buildGlb({
      asset: { version: "2.0" },
      bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 4 }],
    }, new Uint8Array(8))),
    /ERR_GLB_INVALID_BUFFER_INDEX/,
  );
  // 4c: MAT2 of UNSIGNED_BYTE requires 8 bytes per element (4-byte column alignment), not 4
  assert.throws(
    () => dom.parseGlbContainer(buildGlb({
      asset: { version: "2.0" },
      buffers: [{ byteLength: 4 }],
      bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 4 }],
      accessors: [{ bufferView: 0, componentType: 5121, count: 1, type: "MAT2" }],
    }, new Uint8Array(4))),
    /ERR_GLB_ACCESSOR_OUT_OF_BOUNDS/,
  );
  // 4d: MAT3 of UNSIGNED_SHORT requires 24 bytes per element, not 18
  assert.throws(
    () => dom.parseGlbContainer(buildGlb({
      asset: { version: "2.0" },
      buffers: [{ byteLength: 18 }],
      bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 18 }],
      accessors: [{ bufferView: 0, componentType: 5123, count: 1, type: "MAT3" }],
    }, new Uint8Array(18))),
    /ERR_GLB_ACCESSOR_OUT_OF_BOUNDS/,
  );
  // 4e: sparse accessor with out-of-bounds values bufferView must fail
  assert.throws(
    () => dom.parseGlbContainer(buildGlb({
      asset: { version: "2.0" },
      buffers: [{ byteLength: 12 }],
      bufferViews: [
        { buffer: 0, byteOffset: 0, byteLength: 4 },
        { buffer: 0, byteOffset: 4, byteLength: 8 },
      ],
      accessors: [{
        componentType: 5126,
        count: 4,
        type: "VEC3",
        sparse: {
          count: 1,
          indices: { bufferView: 0, componentType: 5123 },
          values: { bufferView: 1 },
        },
      }],
    }, new Uint8Array(12))),
    /ERR_GLB_ACCESSOR_OUT_OF_BOUNDS/,
  );
  // 4f: prototype property names on GLB accessor type/componentType/sparse must be rejected
  assert.throws(
    () => dom.parseGlbContainer(buildGlb({
      asset: { version: "2.0" },
      buffers: [{ byteLength: 4 }],
      bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 4 }],
      accessors: [{ bufferView: 0, componentType: 5126, count: 1000, type: "constructor" }],
    }, new Uint8Array(4))),
    /ERR_GLB_INVALID_ACCESSOR_TYPE/,
  );
  assert.throws(
    () => dom.parseGlbContainer(buildGlb({
      asset: { version: "2.0" },
      buffers: [{ byteLength: 4 }],
      bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 4 }],
      accessors: [{ bufferView: 0, componentType: "toString", count: 1, type: "SCALAR" }],
    }, new Uint8Array(4))),
    /ERR_GLB_INVALID_ACCESSOR_TYPE/,
  );
  // 4g: prototype property name as msg.type in handleSurfaceMessage must be ignored without throwing
  const outLenBeforeProto = port1.outbox.length;
  assert.equal(leaseHost.handleSurfaceMessage("surf-1", { type: "toString", surfaceId: "other" }), null);
  assert.equal(port1.outbox.length, outLenBeforeProto, "Prototype msg.type must be ignored without posting");

  // 4h. Immediate resume() before webglcontextlost defers restoreContext() until after the loss event completes
  const cDef = makeAsyncFakeCanvas();
  const islDef = new dom.BurinWebGL2Island(cDef);
  islDef.suspend({ releaseContext: true });
  assert.equal(islDef.resume(), false, "Immediate resume before webglcontextlost must defer restore");
  assert.equal(cDef.stats().restoreCalls, 0, "restoreContext must not be invoked before webglcontextlost completes");
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(cDef.stats().restoreCalls, 1, "Deferred restoreContext must run after webglcontextlost");
  assert.equal(islDef.contextLost, false, "Deferred restore must complete and clear contextLost");
  islDef.destroy();

  // 4i. suspend({ releaseContext: true }) during pending restore honors release intent after webglcontextrestored
  const cRel = makeAsyncFakeCanvas();
  const islRel = new dom.BurinWebGL2Island(cRel);
  islRel.suspend({ releaseContext: true });
  await Promise.resolve();
  assert.equal(islRel.resume(), false);
  islRel.suspend({ releaseContext: true });
  await Promise.resolve();
  await Promise.resolve();
  assert.equal(islRel.suspended, true);
  assert.equal(islRel.contextLost, true, "Release intent during pending restore must re-lose context when still suspended");
  islRel.destroy();

  // 4j. GLB MAT3 UNSIGNED_SHORT fits in 22 bytes (no trailing padding after final column) and rejects 18 bytes; bufferView requires buffer index
  const mat3_22 = dom.buildGlbContainer(
    {
      asset: { version: "2.0" },
      buffers: [{ byteLength: 22 }],
      bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 22 }],
      accessors: [{ bufferView: 0, componentType: 5123, count: 1, type: "MAT3" }],
    },
    new Uint8Array(22),
  );
  assert.equal(dom.parseGlbContainer(mat3_22).summary.accessorCount, 1);
  const mat3_18 = dom.buildGlbContainer(
    {
      asset: { version: "2.0" },
      buffers: [{ byteLength: 18 }],
      bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 18 }],
      accessors: [{ bufferView: 0, componentType: 5123, count: 1, type: "MAT3" }],
    },
    new Uint8Array(18),
  );
  assert.throws(() => dom.parseGlbContainer(mat3_18), /ERR_GLB_ACCESSOR_OUT_OF_BOUNDS/);
  const noBufIdx = dom.buildGlbContainer(
    {
      asset: { version: "2.0" },
      bufferViews: [{ byteOffset: 0, byteLength: 4 }],
    },
    new Uint8Array(4),
  );
  assert.throws(() => dom.parseGlbContainer(noBufIdx), /ERR_GLB_INVALID_BUFFER_INDEX/);

  // 4k. registerAsset isolates Buffer copies from subsequent caller mutation
  const nodeBuf = Buffer.from([1, 2, 3, 4]);
  leaseHost.registerAsset("buf_copy.bin", { bytes: nodeBuf });
  nodeBuf[0] = 99;
  assert.equal(leaseHost.assets.get("buf_copy.bin").bytes[0], 1, "registerAsset must deep-copy Node Buffer inputs");

  // 4l. attachSurface rejects NaN surfaceId
  assert.throws(() => leaseHost.attachSurface(Number.NaN, {}), /ERR_INVALID_SURFACE_ID/);

  // 4m. Stale listener from detached target without removeEventListener cannot control replacement attachment
  const stickyListeners = [];
  const stickyPort = {
    outbox: [],
    postMessage(m) { this.outbox.push(m); },
    addEventListener(t, fn) { if (t === "message") stickyListeners.push(fn); },
  };
  const freshPort = makeMockPort();
  leaseHost.attachSurface("sticky-surf", { target: stickyPort, allowedAssets: ["buf_copy.bin"], usesWebGL2: false });
  leaseHost.attachSurface("sticky-surf", { target: freshPort, allowedAssets: ["buf_copy.bin"], usesWebGL2: false });
  stickyListeners[0]({ data: { type: "surface:lease_req", reqId: "STALE", assetId: "buf_copy.bin" } });
  assert.equal(freshPort.outbox.length, 0, "Stale attachment listener must be ignored after replacement");
  leaseHost.detachSurface("sticky-surf");

  // 4n. Stale suspend_ack with old suspendId does not clear newer suspension watchdog; oneShot preserved on postMessage throw
  let failPostOnce = true;
  const flakyPort = {
    outbox: [],
    postMessage(m) {
      if (failPostOnce && m.type === "host:asset_res") {
        failPostOnce = false;
        throw new Error("TRANSIENT_POST_FAIL");
      }
      this.outbox.push(m);
    },
  };
  leaseHost.registerAsset("retry_oneshot.bin", { bytes: new Uint8Array([7, 8, 9]), oneShot: true });
  leaseHost.attachSurface("flaky-surf", { target: flakyPort, allowedAssets: ["retry_oneshot.bin"], usesWebGL2: false, enforceSuspendAck: true });
  assert.throws(() => leaseHost.handleSurfaceMessage("flaky-surf", { type: "surface:asset_req", reqId: "R1", assetId: "retry_oneshot.bin" }), /TRANSIENT_POST_FAIL/);
  assert.equal(leaseHost.assets.has("retry_oneshot.bin"), true, "oneShot asset must survive failed postMessage");
  const retryRes = leaseHost.handleSurfaceMessage("flaky-surf", { type: "surface:asset_req", reqId: "R2", assetId: "retry_oneshot.bin" });
  assert.equal(retryRes?.ok, true);
  assert.equal(leaseHost.assets.has("retry_oneshot.bin"), false, "oneShot asset must be removed after successful postMessage");
  leaseHost.suspendSurface("flaky-surf", "s1");
  const s1Id = flakyPort.outbox.at(-1).suspendId;
  leaseHost.resumeSurface("flaky-surf");
  leaseHost.suspendSurface("flaky-surf", "s2");
  const staleAck = leaseHost.handleSurfaceMessage("flaky-surf", { type: "surface:suspend_ack", suspendId: s1Id });
  assert.equal(staleAck?.ok, false, "Stale suspend_ack must not match newer suspension");
  assert.ok(leaseHost.surfaces.get("flaky-surf")?._evictTimer, "Stale suspend_ack must not clear newer watchdog timer");
  leaseHost.detachSurface("flaky-surf");

  // Regression tests for CodeRabbit #6189675825:
  // 1) Synchronous surface:suspend_ack during host:suspend clears watchdog cleanly.
  let syncAckEvicted = false;
  const syncAckHost = new dom.BurinSurfaceAssetLeaseHost({
    evictionTimeoutMs: 15,
    onEvictSurface: () => { syncAckEvicted = true; },
  });
  const syncAckPort = {
    postMessage(msg) {
      if (msg?.type === "host:suspend") {
        syncAckHost.handleSurfaceMessage("sync-ack-surf", {
          type: "surface:suspend_ack",
          suspendId: msg.suspendId,
        });
      }
    },
  };
  syncAckHost.attachSurface("sync-ack-surf", { target: syncAckPort, usesWebGL2: false, enforceSuspendAck: true });
  syncAckHost.suspendSurface("sync-ack-surf", "sync_test");
  assert.equal(syncAckHost.surfaces.get("sync-ack-surf")?._evictTimer, null, "Sync suspend_ack must clear armed watchdog timer");
  await new Promise((r) => setTimeout(r, 35));
  assert.equal(syncAckEvicted, false, "Sync-acked surface must not be evicted");
  syncAckHost.destroy();

  // 2) Reentrant oneShot asset replacement during postMessage is preserved.
  const replacePort = {
    postMessage(msg) {
      if (msg?.type === "host:asset_res" && msg.assetId === "swap.bin") {
        leaseHost.registerAsset("swap.bin", { bytes: new Uint8Array([42, 43]), oneShot: true });
      }
    },
  };
  leaseHost.registerAsset("swap.bin", { bytes: new Uint8Array([1, 2]), oneShot: true });
  leaseHost.attachSurface("swap-surf", { target: replacePort, allowedAssets: ["swap.bin"], usesWebGL2: false });
  const swapRes = leaseHost.handleSurfaceMessage("swap-surf", { type: "surface:asset_req", reqId: "SW1", assetId: "swap.bin" });
  assert.equal(swapRes?.ok, true);
  assert.equal(leaseHost.assets.has("swap.bin"), true, "Replacement oneShot asset registered during postMessage must survive");
  assert.equal(leaseHost.assets.get("swap.bin").bytes[0], 42);
  leaseHost.detachSurface("swap-surf");
  leaseHost.unregisterAsset("swap.bin");

  // 3) Unaligned UNSIGNED_SHORT MAT3 (offset 2) rejected by glTF 4-byte column alignment.
  const unalignedMat3Json = JSON.stringify({
    asset: { version: "2.0" },
    buffers: [{ byteLength: 32 }],
    bufferViews: [{ buffer: 0, byteOffset: 2, byteLength: 24 }],
    accessors: [{ bufferView: 0, componentType: 5123, count: 1, type: "MAT3" }],
  });
  const umPad = (4 - (unalignedMat3Json.length % 4)) % 4;
  const umJsonBytes = Buffer.from(unalignedMat3Json + " ".repeat(umPad), "utf8");
  const umBinBytes = Buffer.alloc(32);
  const umTotal = 12 + 8 + umJsonBytes.length + 8 + umBinBytes.length;
  const umGlb = new Uint8Array(umTotal);
  const umDv = new DataView(umGlb.buffer);
  umDv.setUint32(0, 0x46546c67, true);
  umDv.setUint32(4, 2, true);
  umDv.setUint32(8, umTotal, true);
  umDv.setUint32(12, umJsonBytes.length, true);
  umDv.setUint32(16, 0x4e4f534a, true);
  umGlb.set(umJsonBytes, 20);
  const umBinOff = 20 + umJsonBytes.length;
  umDv.setUint32(umBinOff, umBinBytes.length, true);
  umDv.setUint32(umBinOff + 4, 0x004e4942, true);
  umGlb.set(umBinBytes, umBinOff + 8);
  assert.throws(
    () => leaseHost.registerAsset("unaligned_mat3.glb", { bytes: umGlb, mimeType: "model/gltf-binary" }),
    /ERR_GLB_INVALID_ACCESSOR_OFFSET/,
  );

  // 4) _onContextLost microtask canceled by re-suspend preserves _lostViaExtension for later resume().
  let cancelRestoreCalls = 0;
  let cancelLost = false;
  const cancelCanvas = makeAsyncFakeCanvas();
  const cancelIsland = new dom.BurinWebGL2Island(cancelCanvas);
  cancelIsland.gl.isContextLost = () => cancelLost;
  cancelIsland.gl.getExtension = (name) => name === "WEBGL_lose_context" ? {
    loseContext() { cancelLost = true; },
    restoreContext() { cancelRestoreCalls += 1; cancelLost = false; },
  } : null;
  cancelIsland.suspend({ releaseContext: true });
  cancelIsland.resume(); // queues restore on webglcontextlost
  cancelCanvas.triggerContextLost();
  // Re-suspend before the scheduled restore task runs:
  cancelIsland.suspend({ releaseContext: true });
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(cancelRestoreCalls, 0, "Canceled restore task must not invoke restoreContext");
  assert.equal(cancelIsland._restorePending, false, "Canceled restore microtask must reset _restorePending");
  assert.equal(cancelIsland._lostViaExtension, true, "Canceled restore microtask must preserve _lostViaExtension");
  cancelIsland.resume();
  assert.equal(cancelRestoreCalls, 1, "Subsequent resume() must still call restoreContext()");
  cancelIsland.destroy();

  // Regression tests for getouroboros[bot] #6190585608:
  // 5) Invalid or missing buffer URIs on unbacked GLB buffers must be rejected.
  assert.throws(
    () => dom.parseGlbContainer(buildGlb({
      asset: { version: "2.0" },
      buffers: [{ byteLength: 64, uri: null }],
    })),
    /ERR_GLB_INVALID_BUFFER/,
  );
  assert.throws(
    () => dom.parseGlbContainer(buildGlb({
      asset: { version: "2.0" },
      buffers: [{ byteLength: 0 }, { byteLength: 64 }],
    })),
    /ERR_GLB_INVALID_BUFFER/,
  );

  // 6) Storage-less GLB accessors must still validate componentType and type.
  assert.throws(
    () => dom.parseGlbContainer(buildGlb({
      asset: { version: "2.0" },
      accessors: [{ count: 1, componentType: "toString", type: "constructor" }],
    })),
    /ERR_GLB_INVALID_ACCESSOR_TYPE/,
  );
  assert.throws(
    () => dom.parseGlbContainer(buildGlb({
      asset: { version: "2.0" },
      accessors: [{ count: 1, componentType: "5126", type: "SCALAR" }],
    })),
    /ERR_GLB_INVALID_ACCESSOR_TYPE/,
  );
  assert.throws(
    () => dom.parseGlbContainer(buildGlb({
      asset: { version: "2.0" },
      accessors: [{ count: 1, type: "SCALAR" }],
    })),
    /ERR_GLB_INVALID_ACCESSOR_TYPE/,
  );

  // 7) Echoed reqId / assetId / leaseId sanitize non-primitive objects to null so MessagePort replies never throw DataCloneError.
  const objReq = { nonCloneable: () => {} };
  const mismatchReply = leaseHost.handleSurfaceMessage("surf-1", {
    type: "surface:asset_req",
    surfaceId: "other-surf",
    reqId: objReq,
    assetId: objReq,
  });
  assert.equal(mismatchReply?.reqId, null, "Non-primitive reqId must be sanitized to null");
  assert.equal(mismatchReply?.assetId, null, "Non-primitive assetId must be sanitized to null");
  const badLeaseReply = leaseHost.handleSurfaceMessage("surf-1", {
    type: "surface:lease_release",
    reqId: objReq,
    leaseId: objReq,
  });
  assert.equal(badLeaseReply?.reqId, null, "Non-primitive reqId on lease_release must be sanitized to null");
  assert.equal(badLeaseReply?.leaseId, null, "Non-primitive leaseId on lease_release must be sanitized to null");

  leaseHost.destroy();
  island1.destroy();
  island2.destroy();
  island3.destroy();
}

async function checkWasmTiledImageFallbackParity() {
  const wasmPath = process.argv[2] ? path.resolve(process.argv[2]) : path.join(repoRoot, "zig-out/bin/burin.wasm");
  if (!fs.existsSync(wasmPath)) {
    throw new Error(`Missing compiled WASM binary at ${wasmPath}; run zig build wasm first`);
  }
  const wasmBytes = fs.readFileSync(wasmPath);
  const { instance } = await WebAssembly.instantiate(wasmBytes, {});
  const ex = instance.exports;
  const mem = () => new Uint8Array(ex.memory.buffer);

  assert.equal(typeof ex.burin_wasm_island_upload_image_rgba, "function", "WASM must export burin_wasm_island_upload_image_rgba");
  assert.equal(typeof ex.burin_wasm_island_rasterize_tile_rgba, "function", "WASM must export burin_wasm_island_rasterize_tile_rgba");
  assert.equal(typeof ex.burin_wasm_island_rasterize_full_rgba, "function", "WASM must export burin_wasm_island_rasterize_full_rgba");

  assert.equal(ex.burin_wasm_init(128, 128), 0);
  ex.burin_wasm_island_reset_image_atlas();
  ex.burin_wasm_island_clear_instances();

  // Upload a 16x16 synthetic 4-quadrant multicolor image (red, green, blue, yellow).
  const imgW = 16;
  const imgH = 16;
  const upPtr = ex.burin_wasm_image_upload_buf_ptr();
  assert.ok(ex.burin_wasm_image_upload_buf_cap() >= imgW * imgH * 4);
  const upView = mem().subarray(upPtr, upPtr + imgW * imgH * 4);
  for (let y = 0; y < imgH; y++) {
    for (let x = 0; x < imgW; x++) {
      const o = (y * imgW + x) * 4;
      if (y < 8 && x < 8) { upView[o] = 235; upView[o + 1] = 45; upView[o + 2] = 55; upView[o + 3] = 255; }
      else if (y < 8) { upView[o] = 45; upView[o + 1] = 215; upView[o + 2] = 95; upView[o + 3] = 255; }
      else if (x < 8) { upView[o] = 40; upView[o + 1] = 115; upView[o + 2] = 240; upView[o + 3] = 255; }
      else { upView[o] = 245; upView[o + 1] = 210; upView[o + 2] = 40; upView[o + 3] = 255; }
    }
  }
  const slot = ex.burin_wasm_island_upload_image_rgba(imgW, imgH, upPtr, imgW * imgH * 4);
  assert.equal(slot, 0, "First uploaded image atlas slot must be 0");

  // Place a 64x64 image quad at (32, 32) spanning four 64x64 tiles across (64, 64).
  assert.equal(ex.burin_wasm_island_add_image_quad(0, 32.0, 32.0, 64.0, 64.0, 0.0), 1);

  const frameW = 128;
  const frameH = 128;
  const fullBytes = ex.burin_wasm_island_rasterize_full_rgba(1.0, 0.05, 0.07, 0.10, 1.0, frameW, frameH);
  assert.equal(fullBytes, frameW * frameH * 4);
  const fullPtr = ex.burin_wasm_island_full_buf_ptr();
  const fullCopy = new Uint8Array(mem().subarray(fullPtr, fullPtr + fullBytes));

  // Render in 64x64 tiles via burin_wasm_island_rasterize_tile_rgba and compare every pixel.
  const tileDim = 64;
  const tilePtr = ex.burin_wasm_tile_buf_ptr();
  let mismatches = 0;
  const stitched = new Uint8Array(frameW * frameH * 4);
  for (let ty = 0; ty < frameH; ty += tileDim) {
    for (let tx = 0; tx < frameW; tx += tileDim) {
      const nbytes = ex.burin_wasm_island_rasterize_tile_rgba(1.0, 0.05, 0.07, 0.10, 1.0, tx, ty, tileDim, tileDim);
      assert.equal(nbytes, tileDim * tileDim * 4);
      const tileView = mem().subarray(tilePtr, tilePtr + nbytes);
      for (let ry = 0; ry < tileDim; ry++) {
        const dstOff = ((ty + ry) * frameW + tx) * 4;
        const srcOff = ry * tileDim * 4;
        stitched.set(tileView.subarray(srcOff, srcOff + tileDim * 4), dstOff);
        for (let bx = 0; bx < tileDim * 4; bx++) {
          if (tileView[srcOff + bx] !== fullCopy[dstOff + bx]) mismatches += 1;
        }
      }
    }
  }
  assert.equal(mismatches, 0, "Tiled WASM CPU fallback must match full-frame CPU raster bit-for-bit across all 4 tiles");

  // Sample centers of all 4 quadrants spanning the 4 tiles to verify real textured pixels (not clear background).
  const pxAt = (x, y) => {
    const o = (y * frameW + x) * 4;
    return [stitched[o], stitched[o + 1], stitched[o + 2], stitched[o + 3]];
  };
  const qTL = pxAt(48, 48); // red quadrant (tile 0,0)
  const qTR = pxAt(80, 48); // green quadrant (tile 1,0)
  const qBL = pxAt(48, 80); // blue quadrant (tile 0,1)
  const qBR = pxAt(80, 80); // yellow quadrant (tile 1,1)
  assert.ok(qTL[0] > 200 && qTL[1] < 80 && qTL[2] < 80, `Expected red TL quadrant, got ${qTL}`);
  assert.ok(qTR[1] > 180 && qTR[0] < 80, `Expected green TR quadrant, got ${qTR}`);
  assert.ok(qBL[2] > 200 && qBL[0] < 80, `Expected blue BL quadrant, got ${qBL}`);
  assert.ok(qBR[0] > 200 && qBR[1] > 180 && qBR[2] < 80, `Expected yellow BR quadrant, got ${qBR}`);

  // Confirm hosts/web/index.html wires WebGL2 fallback to burin_wasm_island_rasterize_tile_rgba.
  const indexHtml = fs.readFileSync(path.join(repoRoot, "hosts/web/index.html"), "utf8");
  assert.ok(indexHtml.includes("burin_wasm_island_rasterize_tile_rgba"), "hosts/web/index.html must wire tiled CPU fallback");
  assert.ok(indexHtml.includes("ready (wasm + tiled cpu)"), "hosts/web/index.html must surface tiled CPU fallback status");
}

async function main() {
  checkWireContractParity();
  await checkWasmAndDomHostParity();
  await checkWasmTiledImageFallbackParity();
  await checkSurfaceAssetLeaseAndLifecycleParity();
  console.log("web_parity: PASS (wire contract + WASM exports + tiled image fallback + BurinDomHost + SurfaceAssetLeaseHost parity)");
}

main().catch((err) => {
  console.error("web_parity: FAIL:", err.message || err);
  process.exit(1);
});
