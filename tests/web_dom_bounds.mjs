#!/usr/bin/env node
// Unit tests for BurinDomHost resource bounds and pre-flight DOM tree mutation validation.
// Zero external dependencies; runs under Node.js 18+.

import assert from "node:assert/strict";
import * as dom from "../hosts/web/burin_dom.mjs";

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
            if (sel === "[data-surface-id]" && c.hasAttribute("data-surface-id")) out.push(c);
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
    contains(other) {
      let cur = other;
      while (cur) {
        if (cur === this) return true;
        cur = cur.parent || null;
      }
      return false;
    }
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

function concatPatches(list) {
  const out = new Uint8Array(dom.PATCH_SIZE * list.length);
  list.forEach((p, idx) => out.set(encodePatch(p), idx * dom.PATCH_SIZE));
  return out;
}

function run() {
  // 1. Patch buffer byte-size and op-count bounds in decodePatchBuffer.
  const oversizeBytes = concatPatches([
    { op: dom.OP_INSERT_NODE, role: 1, nodeId: 1, parentId: 0, text: "A" },
    { op: dom.OP_INSERT_NODE, role: 1, nodeId: 2, parentId: 0, text: "B" },
    { op: dom.OP_INSERT_NODE, role: 1, nodeId: 3, parentId: 0, text: "C" },
  ]);
  const resyncFallback = dom.decodePatchBuffer(oversizeBytes, { maxPatchBytes: dom.PATCH_SIZE * 2 });
  assert.equal(resyncFallback.length, 1);
  assert.equal(resyncFallback[0].op, dom.OP_RESYNC, "Oversize decodePatchBuffer must fall back to OP_RESYNC by default");
  assert.throws(
    () => dom.decodePatchBuffer(oversizeBytes, { maxPatchBytes: dom.PATCH_SIZE * 2, throwOnError: true }),
    (err) => err instanceof dom.BurinDomPatchError && err.code === "PATCH_BUFFER_TOO_LARGE",
  );
  assert.throws(
    () => dom.decodePatchBuffer(oversizeBytes, { maxPatchOps: 2, throwOnError: true }),
    (err) => err instanceof dom.BurinDomPatchError && err.code === "PATCH_OP_LIMIT_EXCEEDED",
  );

  // 2. Host resource limits: maxPatchBytes, maxPatchOps, maxRetainedNodes, maxRetainedSurfaces, maxRetainedIslands, maxResyncTrackedIds, maxTreeDepth.
  const errors = [];
  const root = makeFakeDom();
  const host = new dom.BurinDomHost({
    root,
    limits: {
      maxPatchBytes: dom.PATCH_SIZE * 4,
      maxPatchOps: 3,
      maxRetainedNodes: 4,
      maxRetainedSurfaces: 2,
      maxRetainedIslands: 1,
      maxResyncTrackedIds: 4,
      maxTreeDepth: 3,
    },
    callbacks: {
      onPatchError: (err) => errors.push(err),
    },
  });

  const fivePatches = concatPatches([1, 2, 3, 4, 5].map((id) => ({ op: dom.OP_INSERT_NODE, role: 1, nodeId: id, text: `B${id}` })));
  assert.equal(host.applyPatchBuffer(fivePatches), 0);
  assert.equal(host.lastError?.code, "PATCH_BUFFER_TOO_LARGE");
  assert.equal(host.nodes.size, 0);

  const fourPatches = concatPatches([1, 2, 3, 4].map((id) => ({ op: dom.OP_INSERT_NODE, role: 1, nodeId: id, text: `B${id}` })));
  assert.equal(host.applyPatchBuffer(fourPatches), 0);
  assert.equal(host.lastError?.code, "PATCH_OP_LIMIT_EXCEEDED");
  assert.equal(host.nodes.size, 0);

  // Valid paginated updates within maxPatchOps (2 pages of 2 ops = 4 retained nodes).
  assert.equal(
    host.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 10, parentId: 0, surfaceId: 1, text: "Root10" },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 11, parentId: 10, surfaceId: 1, text: "Btn11" },
    ])),
    2,
  );
  assert.equal(host.lastError, null);
  assert.equal(
    host.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 12, parentId: 10, surfaceId: 1, text: "Box12" },
      { op: dom.OP_INSERT_NODE, role: 10, nodeId: 13, parentId: 12, surfaceId: 1, text: "Island13" },
    ])),
    2,
  );
  assert.equal(host.nodes.size, 4);
  assert.equal(host.islands.size, 1);

  // Atomic rejection on NODE_LIMIT_EXCEEDED preserves earlier ops untouched.
  const preLimitBatch = concatPatches([
    { op: dom.OP_SET_TEXT, nodeId: 11, text: "ShouldNotApply" },
    { op: dom.OP_INSERT_NODE, role: 1, nodeId: 14, parentId: 10, surfaceId: 1, text: "Overflow14" },
  ]);
  assert.equal(host.applyPatchBuffer(preLimitBatch), 0);
  assert.equal(host.lastError?.code, "NODE_LIMIT_EXCEEDED");
  assert.equal(host.nodes.size, 4);
  assert.equal(host.nodes.get(11).textContent, "Btn11");

  // Removing a node frees capacity; island limit (1) and surface limit (2) are enforced.
  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_REMOVE_NODE, nodeId: 11 })), 1);
  assert.equal(host.nodes.size, 3);
  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 10, nodeId: 15, parentId: 10, surfaceId: 1 })), 0);
  assert.equal(host.lastError?.code, "ISLAND_LIMIT_EXCEEDED");
  assert.equal(host.islands.size, 1);

  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 20, parentId: 0, surfaceId: 2, text: "Surf2" })), 1);
  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_REMOVE_NODE, nodeId: 13 })), 1);
  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 30, parentId: 0, surfaceId: 3, text: "Surf3" })), 0);
  assert.equal(host.lastError?.code, "SURFACE_LIMIT_EXCEEDED");
  assert.equal(host.nodes.has(30), false);

  // Paginated binary resync replacing existing nodes with 4 new IDs stays usable within maxRetainedNodes=4.
  assert.equal(
    host.applyPatchBuffer(concatPatches([
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_BEGIN, surfaceId: 1, text: "/page2" },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 100, parentId: 0, surfaceId: 1, text: "NewRoot" },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 101, parentId: 100, surfaceId: 1, text: "NewChild1" },
    ])),
    3,
  );
  assert.equal(
    host.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 9, nodeId: 102, parentId: 101, surfaceId: 1, text: "InputLeaf" },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 103, parentId: 100, surfaceId: 1, text: "Btn103" },
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_END, surfaceId: 1, text: "/page2" },
    ])),
    3,
  );
  assert.equal(host.nodes.size, 4);
  assert.equal(host.nodes.has(10), false);
  assert.equal(host.nodes.has(100) && host.nodes.has(102) && host.nodes.has(103), true);

  // 3. Pre-flight DOM tree mutation validation & recovery.
  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 0, parentId: 0, text: "Zero" })), 0);
  assert.equal(host.lastError?.code, "INVALID_NODE_ID");

  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 99, nodeId: 104, parentId: 100 })), 0);
  assert.equal(host.lastError?.code, "INVALID_ROLE");

  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_SET_RECT, nodeId: 103, rect: [0, 0, -5, 10] })), 0);
  assert.equal(host.lastError?.code, "INVALID_RECT");
  const nanRectPatch = encodePatch({ op: dom.OP_SET_RECT, nodeId: 103, rect: [0, 0, 10, 10] });
  new DataView(nanRectPatch.buffer).setFloat32(16, Number.NaN, true);
  assert.equal(host.applyPatchBuffer(nanRectPatch), 0);
  assert.equal(host.lastError?.code, "INVALID_RECT");

  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 100, parentId: 100, text: "Self" })), 0);
  assert.equal(host.lastError?.code, "INVALID_PARENT_SELF");

  // Direct and ancestor-descendant cycles.
  const cycleResult = host.validatePatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 100, parentId: 101, text: "Cycle" }));
  assert.equal(cycleResult.ok, false);
  assert.equal(cycleResult.error?.code, "INVALID_PARENT_CYCLE");
  assert.throws(
    () => host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 100, parentId: 101, text: "Cycle" }), { throwOnError: true }),
    (err) => err instanceof dom.BurinDomPatchError && err.code === "INVALID_PARENT_CYCLE",
  );
  assert.equal(host.nodes.get(101).parent, host.nodes.get(100));

  // Multi-op intra-batch cycle.
  const intraCycleBatch = concatPatches([
    { op: dom.OP_INSERT_NODE, role: 0, nodeId: 103, parentId: 101, surfaceId: 1, text: "Moved103" },
    { op: dom.OP_INSERT_NODE, role: 0, nodeId: 100, parentId: 103, surfaceId: 1, text: "Cycle100" },
  ]);
  assert.equal(host.applyPatchBuffer(intraCycleBatch), 0);
  assert.equal(host.lastError?.code, "INVALID_PARENT_CYCLE");
  assert.equal(host.nodes.get(103).parent, host.nodes.get(100));

  // Leaf parent (<input>) and missing parent.
  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 103, parentId: 102, text: "InInput" })), 0);
  assert.equal(host.lastError?.code, "INVALID_PARENT_LEAF");
  assert.equal(host.nodes.get(102).childElementCount, 0);

  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 103, parentId: 99999, text: "Orphan" })), 0);
  assert.equal(host.lastError?.code, "INVALID_PARENT_MISSING");

  // Tree depth bound (maxTreeDepth = 3).
  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_REMOVE_NODE, nodeId: 102 })), 1);
  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 103, parentId: 101, surfaceId: 1, text: "D2" })), 1);
  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 104, parentId: 103, surfaceId: 1, text: "D3" })), 1);
  assert.equal(
    host.applyPatchBuffer(concatPatches([
      { op: dom.OP_REMOVE_NODE, nodeId: 104 },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 104, parentId: 103, surfaceId: 1, text: "D3" },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 105, parentId: 104, surfaceId: 1, text: "D4TooDeep" },
    ])),
    0,
  );
  assert.equal(host.lastError?.code, "TREE_DEPTH_EXCEEDED");

  // Recovery after rejected batches.
  assert.equal(host.applyPatchBuffer(encodePatch({ op: dom.OP_SET_TEXT, nodeId: 100, text: "RecoveredRoot" })), 1);
  assert.equal(host.lastError, null);
  assert.equal(host.nodes.get(100).textContent.startsWith("RecoveredRoot"), true);
  assert.ok(errors.length >= 10);
  host.destroy();

  // 4. Regression tests for stage-root reparenting, subtree surface migration, external roots, and resync seen-cap checks.
  const root2 = document.createElement("div");
  const main2 = document.createElement("main");
  const extRoot = document.createElement("div");
  root2.appendChild(main2);
  const host2 = new dom.BurinDomHost({
    root: root2,
    externalRoots: [extRoot],
    limits: {
      maxRetainedNodes: 4,
      maxRetainedSurfaces: 2,
      maxTreeDepth: 4,
    },
  });

  // 4a. ETCH_STAGE_ROOT_ID (0xffffffff) reparenting detaches child B from parent A to root, so A can be parented under B.
  assert.equal(
    host2.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 1, parentId: 0, surfaceId: 1, text: "A" },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 2, parentId: 1, surfaceId: 1, text: "B" },
    ])),
    2,
  );
  assert.equal(host2.nodes.get(2).parent, host2.nodes.get(1));
  assert.equal(
    host2.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 2, parentId: dom.ETCH_STAGE_ROOT_ID, surfaceId: 1, text: "BRoot" },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 1, parentId: 2, surfaceId: 1, text: "AUnderB" },
    ])),
    2,
  );
  assert.equal(host2.nodes.get(1).parent, host2.nodes.get(2));

  // 4b. Subtree surface migration updates descendant surface membership before subsequent OP_REMOVE_SURFACE.
  assert.equal(
    host2.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 2, parentId: 0, surfaceId: 2, text: "BOnSurf2" },
      { op: dom.OP_REMOVE_SURFACE, surfaceId: 1 },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 3, parentId: 2, surfaceId: 2, text: "C" },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 4, parentId: 2, surfaceId: 2, text: "D" },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 5, parentId: 2, surfaceId: 2, text: "Exceeds4" },
    ])),
    0,
  );
  assert.equal(host2.lastError?.code, "NODE_LIMIT_EXCEEDED");

  // 4c. Resync node cap enforced when existing nodes become seen after inserting a new node first.
  assert.equal(
    host2.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 3, parentId: 2, surfaceId: 2, text: "C" },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 4, parentId: 2, surfaceId: 2, text: "D" },
    ])),
    2,
  );
  assert.equal(host2.nodes.size, 4);
  assert.equal(
    host2.applyPatchBuffer(concatPatches([
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_BEGIN, surfaceId: 1 },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 5, parentId: 0, surfaceId: 1, text: "NewFifth" },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 2, parentId: 0, surfaceId: 1, text: "B" },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 1, parentId: 2, surfaceId: 1, text: "A" },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 3, parentId: 2, surfaceId: 1, text: "C" },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 4, parentId: 2, surfaceId: 1, text: "D" },
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_END },
    ])),
    0,
  );
  assert.equal(host2.lastError?.code, "NODE_LIMIT_EXCEEDED");

  // 4d. Resync surface cap enforced when existing surfaces become seen after a new surface is inserted first.
  assert.equal(
    host2.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 2, parentId: 0, surfaceId: 2, text: "BOn2" },
    ])),
    1,
  );
  assert.equal(
    host2.applyPatchBuffer(concatPatches([
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_BEGIN, surfaceId: 3 },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 5, parentId: 0, surfaceId: 3, text: "Surf3Root" },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 1, parentId: 0, surfaceId: 1, text: "Surf1Root" },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 2, parentId: 0, surfaceId: 2, text: "Surf2Root" },
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_END },
    ])),
    0,
  );
  assert.equal(host2.lastError?.code, "SURFACE_LIMIT_EXCEEDED");

  // 4e. External-root node placement preserved in shadow state when unchanged-role insert targets another parent.
  const extA = document.createElement("div");
  extA.setAttribute("data-node-id", "200");
  extA.setAttribute("data-role", "container");
  const extB = document.createElement("button");
  extB.setAttribute("data-node-id", "201");
  extB.setAttribute("data-role", "button");
  extA.appendChild(extB);
  extRoot.appendChild(extA);

  const root3 = document.createElement("div");
  const main3 = document.createElement("main");
  root3.appendChild(main3);
  const host3 = new dom.BurinDomHost({
    root: root3,
    externalRoots: [extRoot],
    limits: { maxRetainedNodes: 3 },
  });
  assert.equal(host3.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 202, parentId: 0, surfaceId: 1, text: "C" })), 1);
  assert.equal(host3.nodes.size, 3);
  assert.equal(
    host3.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 201, parentId: 202, surfaceId: 1, text: "StayInExt" },
      { op: dom.OP_REMOVE_NODE, nodeId: 202 },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 203, parentId: 0, surfaceId: 1, text: "D" },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 204, parentId: 0, surfaceId: 1, text: "EExceeds3" },
    ])),
    0,
  );
  assert.equal(host3.lastError?.code, "NODE_LIMIT_EXCEEDED");
  assert.equal(host3.nodes.size, 3);

  // 4f. External-root unchanged-role reinsert with a new surfaceId does not create an uncounted surface section.
  assert.equal(
    host3.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 201, parentId: 0, surfaceId: 99, text: "StillExt" })),
    1,
  );
  assert.equal(root3.querySelectorAll("[data-surface-id]").length, 1);

  // 4g. Moving a node from a surface to the main root (surfaceId=0, parentId=ETCH_STAGE_ROOT_ID) clears its surface membership.
  const root4 = document.createElement("div");
  const main4 = document.createElement("main");
  root4.appendChild(main4);
  const host4 = new dom.BurinDomHost({
    root: root4,
    limits: { maxRetainedNodes: 1 },
  });
  assert.equal(host4.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 300, parentId: 0, surfaceId: 1, text: "A" })), 1);
  assert.equal(
    host4.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 300, parentId: dom.ETCH_STAGE_ROOT_ID, surfaceId: 0, text: "AMain" },
      { op: dom.OP_REMOVE_SURFACE, surfaceId: 1 },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 301, parentId: 0, surfaceId: 2, text: "BExceeds1" },
    ])),
    0,
  );
  assert.equal(host4.lastError?.code, "NODE_LIMIT_EXCEEDED");
  assert.equal(host4.nodes.size, 1);

  // 4h. External-root node under a data-surface-id attribute is not uncounted when OP_REMOVE_SURFACE removes that surface in main root.
  const extSurfRoot = document.createElement("div");
  extSurfRoot.setAttribute("data-surface-id", "1");
  const extSurfNode = document.createElement("button");
  extSurfNode.setAttribute("data-node-id", "400");
  extSurfNode.setAttribute("data-role", "button");
  extSurfRoot.appendChild(extSurfNode);
  const root5 = document.createElement("div");
  const main5 = document.createElement("main");
  root5.appendChild(main5);
  const host5 = new dom.BurinDomHost({
    root: root5,
    externalRoots: [extSurfRoot],
    limits: { maxRetainedNodes: 2 },
  });
  assert.equal(host5.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 401, parentId: 0, surfaceId: 1, text: "MainS1" })), 1);
  assert.equal(host5.nodes.size, 2);
  assert.equal(
    host5.applyPatchBuffer(concatPatches([
      { op: dom.OP_REMOVE_SURFACE, surfaceId: 1 },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 402, parentId: 0, surfaceId: 2, text: "MainS2A" },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 403, parentId: 0, surfaceId: 2, text: "MainS2BExceeds2" },
    ])),
    0,
  );
  assert.equal(host5.lastError?.code, "NODE_LIMIT_EXCEEDED");
  assert.equal(host5.nodes.size, 2);

  // 4i. Indexed external node without data-role undergoes role replacement in _applyOne, so preflight must enforce maxRetainedSurfaces.
  const extNoRoleRoot = document.createElement("div");
  const extNoRoleBtn = document.createElement("button");
  extNoRoleBtn.setAttribute("data-node-id", "501");
  extNoRoleRoot.appendChild(extNoRoleBtn);
  const root6 = document.createElement("div");
  const main6 = document.createElement("main");
  root6.appendChild(main6);
  const host6 = new dom.BurinDomHost({
    root: root6,
    externalRoots: [extNoRoleRoot],
    limits: { maxRetainedSurfaces: 1 },
  });
  assert.equal(host6.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 500, parentId: 0, surfaceId: 1, text: "Surf1" })), 1);
  assert.equal(
    host6.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 501, parentId: 0, surfaceId: 2, text: "MoveToSurf2" })),
    0,
  );
  assert.equal(host6.lastError?.code, "SURFACE_LIMIT_EXCEEDED");
  assert.equal(root6.querySelectorAll("[data-surface-id]").length, 1);

  // 4j. Retained node promoted to main when its unseen parent or surface is swept at RESYNC_END
  // updates shadow surfaceId=0 and inExternalRoot=false so follow-up OP_REMOVE_SURFACE does not falsely drop its count.
  const root7 = document.createElement("div");
  const main7 = document.createElement("main");
  root7.appendChild(main7);
  const host7 = new dom.BurinDomHost({
    root: root7,
    limits: { maxRetainedNodes: 1 },
  });
  assert.equal(
    host7.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 700, parentId: 0, surfaceId: 7, text: "Parent700" },
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_BEGIN },
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 701, parentId: 700, surfaceId: 7, text: "Child701" },
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_END },
      { op: dom.OP_REMOVE_SURFACE, surfaceId: 7 },
    ])),
    5,
  );
  assert.equal(host7.nodes.size, 1);
  assert.equal(host7.nodes.has(701), true);
  assert.equal(
    host7.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 1, nodeId: 702, parentId: 0, surfaceId: 8, text: "Exceeds1" })),
    0,
  );
  assert.equal(host7.lastError?.code, "NODE_LIMIT_EXCEEDED");

  // 4k. Indexed element with data-burin-island-id releases shadow island membership on any roleChanged replacement.
  const root8 = document.createElement("div");
  const main8 = document.createElement("main");
  const preIsland = document.createElement("div");
  preIsland.setAttribute("data-node-id", "800");
  preIsland.setAttribute("data-role", "container");
  preIsland.setAttribute("data-burin-island-id", "800");
  main8.appendChild(preIsland);
  root8.appendChild(main8);
  const host8 = new dom.BurinDomHost({
    root: root8,
    limits: { maxRetainedIslands: 1 },
  });
  assert.equal(host8.islands.has(800), true);
  assert.equal(
    host8.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 1, nodeId: 800, parentId: 0, text: "Btn800" },
      { op: dom.OP_INSERT_NODE, role: 10, nodeId: 801, parentId: 0 },
    ])),
    2,
  );
  assert.equal(host8.islands.has(800), false);
  assert.equal(host8.islands.has(801), true);

  // 4l. Cycle validation detects ancestry through unmapped intermediate DOM wrappers, and _cleanupSubtree promotes seen descendants at any depth.
  const root9 = document.createElement("div");
  const main9 = document.createElement("main");
  const anc9 = document.createElement("div");
  anc9.setAttribute("data-node-id", "900");
  anc9.setAttribute("data-role", "container");
  const unmapped9 = document.createElement("div");
  const desc9 = document.createElement("div");
  desc9.setAttribute("data-node-id", "901");
  desc9.setAttribute("data-role", "container");
  unmapped9.appendChild(desc9);
  anc9.appendChild(unmapped9);
  main9.appendChild(anc9);
  root9.appendChild(main9);
  const host9 = new dom.BurinDomHost({ root: root9 });
  assert.equal(
    host9.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 900, parentId: 901, text: "CycleThroughUnmapped" })),
    0,
  );
  assert.equal(host9.lastError?.code, "INVALID_PARENT_CYCLE");
  // Resync dropping anc9 must promote desc9 (nested inside unmapped9) directly to main9.
  assert.equal(
    host9.applyPatchBuffer(concatPatches([
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_BEGIN },
      { op: dom.OP_SET_TEXT, nodeId: 901, text: "PromotedDeep" },
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_END },
    ])),
    3,
  );
  assert.equal(host9.nodes.has(900), false);
  assert.equal(host9.nodes.get(901)?.parent, main9);

  // 4m. OP_MOUNT_ISLAND rejects non-canvas nodes with INVALID_ROLE and leaves this.islands clean.
  const root10 = document.createElement("div");
  const main10 = document.createElement("main");
  root10.appendChild(main10);
  const host10 = new dom.BurinDomHost({ root: root10 });
  assert.equal(
    host10.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 1000, parentId: 0, text: "PlainDiv" },
      { op: dom.OP_MOUNT_ISLAND, nodeId: 1000 },
    ])),
    0,
  );
  assert.equal(host10.lastError?.code, "INVALID_ROLE");
  assert.equal(host10.islands.size, 0);

  // 4n. OP_REMOVE_NODE and OP_REMOVE_SURFACE during an active resync do not falsely count toward live-seen caps.
  const root11 = document.createElement("div");
  const main11 = document.createElement("main");
  root11.appendChild(main11);
  const host11 = new dom.BurinDomHost({
    root: root11,
    limits: { maxRetainedNodes: 1, maxRetainedSurfaces: 1 },
  });
  assert.equal(host11.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 0, nodeId: 1100, parentId: 0, surfaceId: 1, text: "Old" })), 1);
  assert.equal(
    host11.applyPatchBuffer(concatPatches([
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_BEGIN, surfaceId: 2 },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 1101, parentId: 0, surfaceId: 2, text: "New" },
      { op: dom.OP_REMOVE_NODE, nodeId: 1100 },
      { op: dom.OP_REMOVE_SURFACE, surfaceId: 1 },
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_END },
    ])),
    5,
  );
  assert.equal(host11.nodes.size, 1);
  assert.equal(host11.nodes.has(1101), true);

  // 4o. Resync sweep removes unseen indexed descendants inside a kept ancestor and promotes kept descendants under an unseen indexed middle ancestor.
  const root12 = document.createElement("div");
  const main12 = document.createElement("main");
  root12.appendChild(main12);
  const host12 = new dom.BurinDomHost({ root: root12 });
  assert.equal(
    host12.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 1200, parentId: 0, text: "UnseenRoot" },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 1201, parentId: 1200, text: "KeptOuter" },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 1202, parentId: 1201, text: "UnseenMiddle" },
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 1203, parentId: 1202, text: "KeptInner" },
    ])),
    4,
  );
  assert.equal(
    host12.applyPatchBuffer(concatPatches([
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_BEGIN },
      { op: dom.OP_SET_TEXT, nodeId: 1201, text: "KeptOuterAlive" },
      { op: dom.OP_SET_TEXT, nodeId: 1203, text: "KeptInnerAlive" },
      { op: dom.OP_RESYNC, flags: dom.PATCH_FLAG_RESYNC_END },
    ])),
    4,
  );
  assert.equal(host12.nodes.has(1200), false);
  assert.equal(host12.nodes.has(1202), false);
  assert.equal(host12.nodes.has(1201), true);
  assert.equal(host12.nodes.has(1203), true);
  assert.equal(host12.nodes.get(1201)?.parent, main12);
  assert.equal(host12.nodes.get(1203)?.parent, main12);
  assert.equal(host12.nodes.get(1201)?.querySelectorAll("[data-node-id]").length, 0);

  // 4p. OP_MOUNT_ISLAND rejects non-canvas elements even if pre-existing DOM carries data-role="canvas_island".
  const root13 = document.createElement("div");
  const main13 = document.createElement("main");
  const fakeIsland = document.createElement("div");
  fakeIsland.setAttribute("data-node-id", "1300");
  fakeIsland.setAttribute("data-role", "canvas_island");
  main13.appendChild(fakeIsland);
  root13.appendChild(main13);
  const host13 = new dom.BurinDomHost({ root: root13 });
  assert.equal(
    host13.applyPatchBuffer(encodePatch({ op: dom.OP_MOUNT_ISLAND, nodeId: 1300 })),
    0,
  );
  assert.equal(host13.lastError?.code, "INVALID_ROLE");
  assert.equal(host13.islands.size, 0);

  // 4q. Replacing a container with a leaf role cleans up indexed descendants nested inside unmapped wrapper elements.
  const root14 = document.createElement("div");
  const main14 = document.createElement("main");
  root14.appendChild(main14);
  const host14 = new dom.BurinDomHost({ root: root14 });
  assert.equal(
    host14.applyPatchBuffer(concatPatches([
      { op: dom.OP_INSERT_NODE, role: 0, nodeId: 1400, parentId: 0, text: "HostContainer" },
      { op: dom.OP_INSERT_NODE, role: 10, nodeId: 1401, parentId: 1400 },
      { op: dom.OP_MOUNT_ISLAND, nodeId: 1401 },
    ])),
    3,
  );
  const wrapper14 = document.createElement("div");
  const islandEl14 = host14.nodes.get(1401);
  wrapper14.appendChild(islandEl14);
  host14.nodes.get(1400).appendChild(wrapper14);
  assert.equal(
    host14.applyPatchBuffer(encodePatch({ op: dom.OP_INSERT_NODE, role: 9, nodeId: 1400, parentId: 0 })),
    1,
  );
  assert.equal(host14.nodes.has(1401), false);
  assert.equal(host14.islands.has(1401), false);

  host12.destroy();
  host13.destroy();
  host14.destroy();
  host2.destroy();
  host3.destroy();
  host4.destroy();
  host5.destroy();
  host6.destroy();
  host7.destroy();
  host8.destroy();
  host9.destroy();
  host10.destroy();
  host11.destroy();

  // 15. GLB metadata complexity limits (JSON chunk size, chunk count, depth, node count, entity counts)
  //     and host isolation on rejected GLBs.
  assert.ok(dom.DEFAULT_GLB_LIMITS.maxJsonBytes > 0, "DEFAULT_GLB_LIMITS must be exported");
  const bigJsonGlb = dom.buildGlbContainer({ asset: { version: "2.0" }, extras: { pad: "x".repeat(512) } });
  assert.throws(
    () => dom.parseGlbContainer(bigJsonGlb, { maxJsonBytes: 128 }),
    /ERR_GLB_JSON_TOO_LARGE/,
    "Oversized GLB JSON chunk must be rejected before decoding",
  );

  const baseSmallGlb = dom.buildGlbContainer({ asset: { version: "2.0" } });
  const extraChunks = 5;
  const manyChunkBuf = new Uint8Array(baseSmallGlb.byteLength + extraChunks * 8);
  manyChunkBuf.set(baseSmallGlb, 0);
  const mcDv = new DataView(manyChunkBuf.buffer);
  mcDv.setUint32(8, manyChunkBuf.byteLength, true);
  let mcOff = baseSmallGlb.byteLength;
  for (let i = 0; i < extraChunks; i++) {
    mcDv.setUint32(mcOff, 0, true);
    mcDv.setUint32(mcOff + 4, 0x58545845, true);
    mcOff += 8;
  }
  assert.throws(
    () => dom.parseGlbContainer(manyChunkBuf, { maxChunks: 4 }),
    /ERR_GLB_CHUNK_LIMIT_EXCEEDED/,
    "GLB exceeding maxChunks must be rejected",
  );

  let deepObj = { leaf: 1 };
  for (let d = 0; d < 12; d++) deepObj = { next: deepObj };
  const deepGlb = dom.buildGlbContainer({ asset: { version: "2.0" }, extras: deepObj });
  assert.throws(
    () => dom.parseGlbContainer(deepGlb, { maxJsonDepth: 8 }),
    /ERR_GLB_METADATA_DEPTH_EXCEEDED/,
    "Deeply nested GLB metadata must be rejected",
  );

  const wideGlb = dom.buildGlbContainer({
    asset: { version: "2.0" },
    extras: { items: Array.from({ length: 120 }, (_, i) => i) },
  });
  assert.throws(
    () => dom.parseGlbContainer(wideGlb, { maxJsonNodes: 64 }),
    /ERR_GLB_METADATA_COMPLEXITY_EXCEEDED/,
    "GLB exceeding maxJsonNodes must be rejected",
  );

  const manyNodesGlb = dom.buildGlbContainer({
    asset: { version: "2.0" },
    nodes: Array.from({ length: 10 }, () => ({})),
  });
  assert.throws(
    () => dom.parseGlbContainer(manyNodesGlb, { maxNodes: 4 }),
    /ERR_GLB_METADATA_LIMIT_EXCEEDED/,
    "GLB exceeding maxNodes must be rejected",
  );
  const okNodes = dom.parseGlbContainer(manyNodesGlb, { maxNodes: 16 });
  assert.equal(okNodes.summary.nodeCount, 10);

  // 16. Sandboxed asset delivery budgets: per-surface, aggregate, teardown release, oneShot preservation,
  //     GLB host isolation, and transient postMessage rollback.
  const makeTestPort = () => ({
    sent: [],
    postMessage(msg, transfer) {
      this.sent.push({ msg, transfer });
    },
  });
  const budgetHost = new dom.BurinSurfaceAssetLeaseHost({
    maxDeliveredBytesPerSurface: 250,
    maxTotalDeliveredBytes: 350,
    maxAssetDeliveriesPerSurface: 3,
    maxTotalAssetDeliveries: 4,
  });
  budgetHost.registerAsset("chunk100.bin", { bytes: new Uint8Array(100).fill(7) });
  budgetHost.registerAsset("oneshot150.bin", { bytes: new Uint8Array(150).fill(9), oneShot: true });

  const bytesBeforeReject = budgetHost.totalAssetBytes;
  assert.throws(
    () => budgetHost.registerAsset("oversized_meta.glb", {
      bytes: manyNodesGlb,
      mimeType: "model/gltf-binary",
      glbLimits: { maxNodes: 4 },
    }),
    /ERR_GLB_METADATA_LIMIT_EXCEEDED/,
  );
  assert.equal(budgetHost.assets.has("oversized_meta.glb"), false);
  assert.equal(budgetHost.totalAssetBytes, bytesBeforeReject);

  // Per-asset glbLimits cannot bypass host glbLimits via undefined, non-positive, or larger values,
  // and invalid nested maxVertices overrides cannot discard an explicit spec.maxVertices cap.
  const strictGlbHost = new dom.BurinSurfaceAssetLeaseHost({
    glbLimits: { maxNodes: 4, maxVertices: 10 },
  });
  assert.throws(
    () => strictGlbHost.registerAsset("undef_override.glb", {
      bytes: manyNodesGlb,
      mimeType: "model/gltf-binary",
      glbLimits: { maxNodes: undefined },
    }),
    /ERR_GLB_METADATA_LIMIT_EXCEEDED/,
  );
  assert.throws(
    () => strictGlbHost.registerAsset("widen_override.glb", {
      bytes: manyNodesGlb,
      mimeType: "model/gltf-binary",
      glbLimits: { maxNodes: 999 },
    }),
    /ERR_GLB_METADATA_LIMIT_EXCEEDED/,
  );
  const twoVertGlb = dom.buildGlbContainer({
    asset: { version: "2.0" },
    buffers: [{ byteLength: 24 }],
    bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 24 }],
    accessors: [{ bufferView: 0, componentType: 5126, count: 2, type: "VEC3" }],
  }, new Uint8Array(24));
  for (const badMaxVert of [undefined, 0, -1, 100]) {
    assert.throws(
      () => strictGlbHost.registerAsset("vert_cap.glb", {
        bytes: twoVertGlb,
        mimeType: "model/gltf-binary",
        maxVertices: 1,
        glbLimits: { maxVertices: badMaxVert },
      }),
      /ERR_GLB_ACCESSOR_COUNT_EXCEEDED/,
    );
  }
  strictGlbHost.destroy();

  const bp1 = makeTestPort();
  const bp2 = makeTestPort();
  budgetHost.attachSurface("b-surf-1", { target: bp1, allowedAssets: ["chunk100.bin", "oneshot150.bin"], usesWebGL2: false });
  budgetHost.attachSurface("b-surf-2", { target: bp2, allowedAssets: ["chunk100.bin", "oneshot150.bin"], usesWebGL2: false });

  assert.equal(budgetHost.handleSurfaceMessage("b-surf-1", { type: "surface:asset_req", reqId: "B1", assetId: "chunk100.bin" }).ok, true);
  assert.equal(budgetHost.handleSurfaceMessage("b-surf-1", { type: "surface:asset_req", reqId: "B2", assetId: "chunk100.bin" }).ok, true);
  assert.equal(budgetHost.totalDeliveredBytes, 200);
  assert.equal(budgetHost.totalDeliveredCount, 2);

  const br3 = budgetHost.handleSurfaceMessage("b-surf-1", { type: "surface:asset_req", reqId: "B3", assetId: "chunk100.bin" });
  assert.equal(br3.ok, false);
  assert.equal(br3.error, "ERR_ASSET_DELIVERY_BUDGET_EXCEEDED");
  assert.equal(budgetHost.totalDeliveredBytes, 200);

  assert.equal(budgetHost.handleSurfaceMessage("b-surf-2", { type: "surface:asset_req", reqId: "B4", assetId: "chunk100.bin" }).ok, true);
  assert.equal(budgetHost.totalDeliveredBytes, 300);
  const br5 = budgetHost.handleSurfaceMessage("b-surf-2", { type: "surface:asset_req", reqId: "B5", assetId: "oneshot150.bin" });
  assert.equal(br5.ok, false);
  assert.equal(br5.error, "ERR_ASSET_DELIVERY_BUDGET_EXCEEDED");
  assert.equal(budgetHost.assets.has("oneshot150.bin"), true, "Budget rejection must not consume oneShot asset");

  budgetHost.detachSurface("b-surf-1");
  assert.equal(budgetHost.totalDeliveredBytes, 100);
  assert.equal(budgetHost.totalDeliveredCount, 1);
  assert.equal(budgetHost.handleSurfaceMessage("b-surf-2", { type: "surface:asset_req", reqId: "B6", assetId: "oneshot150.bin" }).ok, true);
  assert.equal(budgetHost.totalDeliveredBytes, 250);
  assert.equal(budgetHost.assets.has("oneshot150.bin"), false);

  budgetHost.registerAsset("tiny.bin", { bytes: new Uint8Array(1) });
  const bp3 = makeTestPort();
  budgetHost.attachSurface("b-surf-3", { target: bp3, allowedAssets: ["tiny.bin"], usesWebGL2: false, maxAssetDeliveries: 1 });
  assert.equal(budgetHost.handleSurfaceMessage("b-surf-3", { type: "surface:asset_req", reqId: "C1", assetId: "tiny.bin" }).ok, true);
  const brCountErr = budgetHost.handleSurfaceMessage("b-surf-3", { type: "surface:asset_req", reqId: "C2", assetId: "tiny.bin" });
  assert.equal(brCountErr.ok, false);
  assert.equal(brCountErr.error, "ERR_ASSET_DELIVERY_LIMIT_EXCEEDED");

  const bytesBeforeFail = budgetHost.totalDeliveredBytes;
  const countBeforeFail = budgetHost.totalDeliveredCount;
  const failingPort = { postMessage: () => { throw new Error("POST_FAIL"); } };
  budgetHost.attachSurface("b-surf-fail", { target: failingPort, allowedAssets: ["tiny.bin"], usesWebGL2: false });
  assert.throws(
    () => budgetHost.handleSurfaceMessage("b-surf-fail", { type: "surface:asset_req", reqId: "F1", assetId: "tiny.bin" }),
    /POST_FAIL/,
  );
  assert.equal(budgetHost.totalDeliveredBytes, bytesBeforeFail);
  assert.equal(budgetHost.totalDeliveredCount, countBeforeFail);

  budgetHost.destroy();
  assert.equal(budgetHost.totalDeliveredBytes, 0);
  assert.equal(budgetHost.totalDeliveredCount, 0);

  console.log("web_dom_bounds: PASS (resource bounds + pre-flight DOM tree mutation validation + GLB/asset budgets + recovery)");
}

run();
