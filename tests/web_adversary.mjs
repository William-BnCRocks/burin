import assert from "node:assert/strict";
import {
  BurinWebGL2Island,
  BurinSurfaceAssetLeaseHost,
  buildGlbContainer,
} from "../hosts/web/burin_dom.mjs";

function makePrng(seed) {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function randInt(rng, max) {
  return Math.floor(rng() * max);
}

function makeFakeCanvas() {
  const listeners = new Map();
  let lost = false;
  let drawCalls = 0;
  let texUploads = 0;

  const dispatch = (type, ev) => {
    for (const fn of [...(listeners.get(type) || [])]) {
      fn(ev);
    }
  };

  const loseExt = {
    loseContext() {
      if (lost) return;
      lost = true;
      dispatch("webglcontextlost", { preventDefault() {} });
    },
    restoreContext() {
      if (!lost) return;
      lost = false;
      dispatch("webglcontextrestored", {});
    },
  };

  const gl = {
    VERTEX_SHADER: 0x8b31,
    FRAGMENT_SHADER: 0x8b30,
    COMPILE_STATUS: 0x8b81,
    LINK_STATUS: 0x8b82,
    ARRAY_BUFFER: 0x8892,
    STREAM_DRAW: 0x88e0,
    FLOAT: 0x1406,
    UNSIGNED_INT: 0x1405,
    TEXTURE_2D: 0x0de1,
    TEXTURE0: 0x84c0,
    TEXTURE1: 0x84c1,
    TEXTURE_MIN_FILTER: 0x2801,
    TEXTURE_MAG_FILTER: 0x2800,
    TEXTURE_WRAP_S: 0x2802,
    TEXTURE_WRAP_T: 0x2803,
    LINEAR: 0x2601,
    CLAMP_TO_EDGE: 0x812f,
    UNPACK_ALIGNMENT: 0x0cf5,
    RGBA8: 0x8058,
    RGBA: 0x1908,
    R8: 0x8229,
    RED: 0x1903,
    UNSIGNED_BYTE: 0x1401,
    BLEND: 0x0be2,
    ONE: 1,
    SRC_ALPHA: 0x0302,
    ONE_MINUS_SRC_ALPHA: 0x0303,
    TRIANGLES: 0x0004,
    COLOR_BUFFER_BIT: 0x4000,
    isContextLost: () => lost,
    getExtension: (name) => (name === "WEBGL_lose_context" ? loseExt : null),
    createShader: () => (lost ? null : {}),
    shaderSource() {},
    compileShader() {},
    getShaderParameter: () => !lost,
    getShaderInfoLog: () => "",
    createProgram: () => (lost ? null : {}),
    attachShader() {},
    linkProgram() {},
    getProgramParameter: () => !lost,
    getProgramInfoLog: () => "",
    deleteShader() {},
    deleteProgram() {},
    deleteVertexArray() {},
    deleteBuffer() {},
    deleteTexture() {},
    createVertexArray: () => (lost ? null : {}),
    bindVertexArray() {},
    createBuffer: () => (lost ? null : {}),
    bindBuffer() {},
    enableVertexAttribArray() {},
    vertexAttribPointer() {},
    vertexAttribIPointer() {},
    vertexAttribDivisor() {},
    getUniformLocation: () => ({}),
    activeTexture() {},
    createTexture: () => (lost ? null : {}),
    bindTexture() {},
    texParameteri() {},
    pixelStorei() {},
    texImage2D() {
      texUploads += 1;
    },
    viewport() {},
    clearColor() {},
    clear() {},
    enable() {},
    blendFuncSeparate() {},
    useProgram() {},
    uniform2f() {},
    uniform1i() {},
    bufferData() {},
    drawArraysInstanced() {
      drawCalls += 1;
    },
  };

  return {
    width: 120,
    height: 80,
    getContext: (kind) => (kind === "webgl2" ? gl : null),
    addEventListener(type, fn) {
      if (!listeners.has(type)) listeners.set(type, new Set());
      listeners.get(type).add(fn);
    },
    removeEventListener(type, fn) {
      listeners.get(type)?.delete(fn);
    },
    triggerLoss() {
      loseExt.loseContext();
    },
    triggerRestore() {
      loseExt.restoreContext();
    },
    stats: () => ({ drawCalls, texUploads, lost }),
  };
}

function makeMockPort() {
  const outbox = [];
  const listeners = new Set();
  return {
    outbox,
    postMessage(msg) {
      outbox.push(msg);
    },
    addEventListener(type, fn) {
      if (type === "message") listeners.add(fn);
    },
    removeEventListener(type, fn) {
      if (type === "message") listeners.delete(fn);
    },
  };
}

function makeValidGlbBytes() {
  const bin = new Uint8Array(12);
  return buildGlbContainer(
    {
      asset: { version: "2.0" },
      buffers: [{ byteLength: 12 }],
      bufferViews: [{ buffer: 0, byteOffset: 0, byteLength: 12 }],
      accessors: [
        {
          bufferView: 0,
          componentType: 5126,
          count: 1,
          type: "VEC3",
          min: [0, 0, 0],
          max: [0, 0, 0],
        },
      ],
    },
    bin,
  );
}

function assertIslandInvariants(island, ctx) {
  if (island.destroyed) {
    assert.equal(island.gl, null, `${ctx}: destroyed island must keep gl === null`);
    assert.equal(island.suspended, true, `${ctx}: destroyed island must stay suspended`);
    assert.equal(island._glResourcesAllocated, false, `${ctx}: destroyed island must hold no GL resources`);
  }
  if (island.suspended) {
    assert.equal(island._glResourcesAllocated, false, `${ctx}: suspended island must not hold allocated GL resources`);
  }
}

function assertHostInvariants(host, islands, ctx) {
  const active = host.activeWebGL2ContextCount();
  assert.ok(
    active <= host.maxActiveWebGL2Contexts,
    `${ctx}: active WebGL2 contexts (${active}) exceeded budget (${host.maxActiveWebGL2Contexts})`,
  );

  let expectedBytes = 0;
  for (const asset of host.assets.values()) {
    expectedBytes += asset.bytes.byteLength;
  }
  assert.equal(
    host.totalAssetBytes,
    expectedBytes,
    `${ctx}: totalAssetBytes (${host.totalAssetBytes}) drifted from sum (${expectedBytes})`,
  );

  for (const [leaseId, lease] of host.leases.entries()) {
    assert.ok(
      host.surfaces.has(lease.surfaceId),
      `${ctx}: dangling lease ${leaseId} references detached surface ${lease.surfaceId}`,
    );
    assert.ok(
      host.assets.has(lease.assetId),
      `${ctx}: dangling lease ${leaseId} references unregistered asset ${lease.assetId}`,
    );
  }

  for (const [sid, rec] of host.surfaces.entries()) {
    if (rec.island) {
      assertIslandInvariants(rec.island, `${ctx}:surface=${sid}`);
    }
  }
  for (const [sid, entry] of islands.entries()) {
    assertIslandInvariants(entry.island, `${ctx}:island=${sid}`);
  }
}

async function runSeed(seed, steps) {
  const rng = makePrng(seed);
  const host = new BurinSurfaceAssetLeaseHost({
    maxActiveWebGL2Contexts: 2,
    maxLeasesPerSurface: 4,
    maxSingleAssetBytes: 4096,
    maxTotalAssetBytes: 8192,
    evictionTimeoutMs: 60_000,
  });

  const surfaceIds = ["/s0", "/s1", "/s2", "/s3"];
  const assetIds = ["rig_a.glb", "rig_b.glb", "tex_c.bin"];
  const validGlb = makeValidGlbBytes();
  const islands = new Map();

  const ensureIsland = (sid) => {
    let entry = islands.get(sid);
    if (!entry || entry.island.destroyed) {
      const canvas = makeFakeCanvas();
      entry = { canvas, island: new BurinWebGL2Island(canvas) };
      islands.set(sid, entry);
    }
    return entry;
  };

  for (let step = 0; step < steps; step++) {
    const sid = surfaceIds[randInt(rng, surfaceIds.length)];
    const aid = assetIds[randInt(rng, assetIds.length)];
    const op = randInt(rng, 12);
    const ctx = `seed=0x${seed.toString(16)} step=${step} op=${op}`;

    switch (op) {
      case 0: {
        // Register valid GLB or raw binary asset (some oneShot).
        const isGlb = aid.endsWith(".glb");
        const bytes = isGlb ? validGlb : new Uint8Array([1, 2, 3, 4, step & 0xff]);
        try {
          host.registerAsset(aid, {
            bytes,
            mimeType: isGlb ? "model/gltf-binary" : "application/octet-stream",
            oneShot: rng() < 0.25,
          });
        } catch (err) {
          assert.match(String(err.message), /ERR_ASSET_BUDGET_EXCEEDED/, ctx);
        }
        break;
      }
      case 1: {
        host.unregisterAsset(aid);
        break;
      }
      case 2: {
        const entry = ensureIsland(sid);
        const port = makeMockPort();
        const allowed = rng() < 0.8 ? assetIds.slice(0, 1 + randInt(rng, assetIds.length)) : [];
        host.attachSurface(sid, {
          target: port,
          island: entry.island,
          usesWebGL2: true,
          allowedAssets: allowed,
          enforceSuspendAck: rng() < 0.5,
          releaseContextOnSuspend: rng() < 0.5,
        });
        break;
      }
      case 3: {
        host.detachSurface(sid);
        break;
      }
      case 4: {
        host.suspendSurface(sid, "adversary");
        break;
      }
      case 5: {
        host.resumeSurface(sid);
        break;
      }
      case 6: {
        const entry = islands.get(sid);
        if (entry) {
          if (rng() < 0.5) entry.canvas.triggerLoss();
          else entry.canvas.triggerRestore();
        }
        break;
      }
      case 7: {
        const entry = islands.get(sid);
        if (entry) {
          const glyphs = new Uint8Array(16).fill(0x5a);
          entry.island.uploadGlyphAtlasR8(4, 4, glyphs);
          entry.island.drawInstances(120, 80, new Uint8Array(64));
        }
        break;
      }
      case 8: {
        const entry = islands.get(sid);
        if (entry && rng() < 0.35) {
          entry.island.destroy();
          assert.equal(entry.island.resume(), false, `${ctx}: destroyed resume must return false`);
          assert.equal(entry.island.suspend(), false, `${ctx}: destroyed suspend must return false`);
        }
        break;
      }
      case 9: {
        const rec = host.surfaces.get(sid);
        const res = host.handleSurfaceMessage(sid, {
          type: "surface:lease_req",
          surfaceId: sid,
          assetId: aid,
          reqId: `req-${step}`,
        });
        if (rec && rec.suspended && res) {
          assert.equal(res.ok, false, `${ctx}: suspended surface must not acquire lease`);
        }
        break;
      }
      case 10: {
        const rec = host.surfaces.get(sid);
        const res = host.handleSurfaceMessage(sid, {
          type: "surface:asset_req",
          surfaceId: sid,
          assetId: aid,
          reqId: `asset-${step}`,
        });
        if (rec && rec.suspended && res) {
          assert.equal(res.ok, false, `${ctx}: suspended surface must not fetch asset`);
        }
        break;
      }
      case 11: {
        // Hostile / malformed messages must never throw uncaught exceptions.
        const hostileMsgs = [
          null,
          undefined,
          42,
          { type: "toString", surfaceId: "wrong" },
          { type: "__proto__", surfaceId: sid },
          { type: "surface:scene_pose", surfaceId: sid, leaseId: "bogus", camera: "not-obj" },
          { type: "surface:suspend_ack", surfaceId: sid, suspendId: 999999 },
          { type: "surface:lease_release", surfaceId: sid, leaseId: "nonexistent" },
        ];
        host.handleSurfaceMessage(sid, hostileMsgs[randInt(rng, hostileMsgs.length)]);
        break;
      }
    }

    assertHostInvariants(host, islands, ctx);
  }

  host.destroy();
  assert.equal(host.surfaces.size, 0, "host.destroy() must detach all surfaces");
  assert.equal(host.leases.size, 0, "host.destroy() must revoke all leases");
  assert.equal(host.assets.size, 0, "host.destroy() must clear all assets");
  assert.equal(host.totalAssetBytes, 0, "host.destroy() must zero totalAssetBytes");
}

// Verify same-seed PRNG determinism for reproducible debugging.
{
  const a = makePrng(0xb0120001);
  const b = makePrng(0xb0120001);
  for (let i = 0; i < 16; i++) {
    assert.equal(a(), b(), `makePrng determinism mismatch at step ${i}`);
  }
}

const seeds = [0xb0120001, 0xb0120002, 0xb0120003, 0xb0120004];
const stepsPerSeed = 300;
for (const seed of seeds) {
  await runSeed(seed, stepsPerSeed);
}
console.log(
  `web_adversary: PASS (${seeds.length} seeds x ${stepsPerSeed} steps = ${seeds.length * stepsPerSeed} ops, 0 invariant violations)`,
);
