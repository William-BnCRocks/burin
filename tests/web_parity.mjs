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

  const magicMatch = zigSrc.match(/pub const DOM_PATCH_WIRE_MAGIC\s*:\s*u16\s*=\s*(0x[0-9A-Fa-f]+)/);
  assert.ok(magicMatch, "src/etch_dom_patch.zig must define pub const DOM_PATCH_WIRE_MAGIC: u16");
  assert.equal(
    dom.DOM_PATCH_MAGIC,
    Number(magicMatch[1]),
    `DOM_PATCH_MAGIC mismatch: JS=${dom.DOM_PATCH_MAGIC} Zig=${magicMatch[1]}`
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
      this.parent = null;
      this.nodeValue = "";
      this.value = "";
      this.width = 0;
      this.height = 0;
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
    appendChild(child) {
      child.parent = this;
      this.children.push(child);
      return child;
    }
    insertBefore(child, ref) {
      child.parent = this;
      const idx = ref ? this.children.indexOf(ref) : -1;
      if (idx >= 0) this.children.splice(idx, 0, child);
      else this.children.push(child);
      return child;
    }
    remove() {
      if (!this.parent) return;
      const idx = this.parent.children.indexOf(this);
      if (idx >= 0) this.parent.children.splice(idx, 1);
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

function encodePatch({ op, role = 0, nodeId = 0, parentId = 0, surfaceId = 0, text = "" }) {
  const buf = new Uint8Array(dom.PATCH_SIZE);
  const view = new DataView(buf.buffer);
  const enc = new TextEncoder().encode(text).subarray(0, 92);
  view.setUint16(0, dom.DOM_PATCH_MAGIC, true);
  view.setUint8(2, op);
  view.setUint8(3, role);
  view.setUint32(4, nodeId, true);
  view.setUint32(8, parentId, true);
  view.setUint32(12, surfaceId, true);
  view.setUint8(33, enc.length);
  buf.set(enc, 36);
  return buf;
}

async function checkWasmAndDomHostParity() {
  const wasmPath = path.join(repoRoot, "zig-out/bin/burin.wasm");
  assert.ok(fs.existsSync(wasmPath), `Missing ${wasmPath}; run 'zig build wasm' first.`);

  const { instance } = await WebAssembly.instantiate(fs.readFileSync(wasmPath), {});
  const ex = instance.exports;
  const mem = () => new Uint8Array(ex.memory.buffer);

  for (const fnName of [
    "burin_wasm_init",
    "burin_wasm_etch_init_web_demo",
    "burin_wasm_etch_ssr_html",
    "burin_wasm_html_buf_ptr",
    "burin_wasm_etch_drain_dom_patches",
    "burin_wasm_dom_patch_buf_ptr",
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
  assert.ok(htmlLen > 0, `burin_wasm_etch_ssr_html returned ${htmlLen}`);
  const htmlPtr = ex.burin_wasm_html_buf_ptr();
  const ssrHtml = new TextDecoder().decode(mem().subarray(htmlPtr, htmlPtr + htmlLen));
  assert.ok(ssrHtml.includes("<!DOCTYPE html>"), "SSR HTML missing DOCTYPE");
  assert.ok(ssrHtml.includes("data-burin-island-id="), "SSR HTML missing canvas island");

  // Drain all initial patches and feed into BurinDomHost against fake DOM.
  const root = makeFakeDom();
  let resyncCount = 0;
  const host = new dom.BurinDomHost({
    root,
    callbacks: { onResync: () => { resyncCount += 1; } },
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

  // Verify child-preserving text update, recursive OP_REMOVE_NODE subtree cleanup, and OP_RESYNC.
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 9001, parentId: 0, text: "Parent" }));
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 10, nodeId: 9002, parentId: 9001 }));
  assert.ok(host.nodes.has(9001) && host.nodes.has(9002) && host.islands.has(9002));
  host.applyPatchBuffer(encodePatch({ op: dom.OP_SET_TEXT, nodeId: 9001, text: "Updated" }));
  assert.equal(host.nodes.get(9001).childElementCount, 1, "OP_SET_TEXT must not wipe child elements");

  host.applyPatchBuffer(encodePatch({ op: dom.OP_REMOVE_NODE, nodeId: 9001 }));
  assert.equal(host.nodes.has(9001), false, "OP_REMOVE_NODE must remove root node");
  assert.equal(host.nodes.has(9002), false, "OP_REMOVE_NODE must recursively remove descendant node");
  assert.equal(host.islands.has(9002), false, "OP_REMOVE_NODE must recursively clean up descendant islands");

  host.applyPatchBuffer(encodePatch({ op: dom.OP_RESYNC }));
  assert.equal(resyncCount, 1, "OP_RESYNC must invoke onResync callback");
  const sec10 = globalThis.document.createElement("section");
  sec10.setAttribute("data-surface-id", "10");
  root.appendChild(sec10);
  host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 9010, parentId: 0, surfaceId: 10, text: "SurfBtn" }));
  sec10.appendChild(host.nodes.get(9010));
  host.applyPatchBuffer(encodePatch({ op: dom.OP_REMOVE_SURFACE, surfaceId: 10 }));
  assert.equal(root.children.includes(sec10), false, "OP_REMOVE_SURFACE must remove surface section");
  assert.equal(host.nodes.has(9010), false, "OP_REMOVE_SURFACE must unindex nodes inside removed surface");
  host.destroy();
}

async function main() {
  checkWireContractParity();
  await checkWasmAndDomHostParity();
  console.log("web_parity: PASS (wire contract + WASM exports + BurinDomHost parity)");
}

main().catch((err) => {
  console.error("web_parity: FAIL:", err.message || err);
  process.exit(1);
});
