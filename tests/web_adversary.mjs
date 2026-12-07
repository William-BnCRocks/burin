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
  const pendingEvents = [];
  let lost = false;
  let lossDelivered = false;
  let lossCanceled = false;
  let restoreQueued = false;
  let drawCalls = 0;
  let texUploads = 0;

  const dispatchNow = (type, ev) => {
    if (type === "webglcontextrestored") {
      lost = false;
      lossDelivered = false;
      lossCanceled = false;
      restoreQueued = false;
    }
    for (const fn of [...(listeners.get(type) || [])]) {
      fn(ev);
    }
    if (type === "webglcontextlost") {
      lossDelivered = true;
    }
  };

  const enqueue = (type, ev) => {
    pendingEvents.push({ type, ev });
  };

  const loseExt = {
    loseContext() {
      if (lost) return;
      lost = true;
      lossDelivered = false;
      lossCanceled = false;
      restoreQueued = false;
      enqueue("webglcontextlost", {
        preventDefault() {
          lossCanceled = true;
        },
      });
    },
    restoreContext() {
      if (!lost || !lossDelivered || !lossCanceled || restoreQueued) return;
      restoreQueued = true;
      enqueue("webglcontextrestored", {});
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
    flushEvents(maxCount = 8) {
      let delivered = 0;
      while (pendingEvents.length > 0 && delivered < maxCount) {
        const next = pendingEvents.shift();
        dispatchNow(next.type, next.ev);
        delivered += 1;
      }
      return delivered;
    },
    pendingCount: () => pendingEvents.length,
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
      listeners.delete(fn);
    },
    deliver(msg) {
      for (const fn of [...listeners]) {
        fn({ data: msg });
      }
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
  // Independent active WebGL2 surface count (never self-referential to host.activeWebGL2ContextCount()).
  let independentActive = 0;
  for (const rec of host.surfaces.values()) {
    if (rec.usesWebGL2 && !rec.suspended && !rec.evicted) {
      independentActive += 1;
    }
  }
  assert.equal(
    independentActive,
    host.activeWebGL2ContextCount(),
    `${ctx}: host.activeWebGL2ContextCount() (${host.activeWebGL2ContextCount()}) drifted from independent count (${independentActive})`,
  );
  assert.ok(
    independentActive <= host.maxActiveWebGL2Contexts,
    `${ctx}: active WebGL2 contexts (${independentActive}) exceeded budget (${host.maxActiveWebGL2Contexts})`,
  );

  let expectedBytes = 0;
  for (const [aid, asset] of host.assets.entries()) {
    assert.ok(
      asset.bytes.byteLength <= host.maxSingleAssetBytes,
      `${ctx}: asset ${aid} (${asset.bytes.byteLength} B) exceeded maxSingleAssetBytes (${host.maxSingleAssetBytes})`,
    );
    expectedBytes += asset.bytes.byteLength;
  }
  assert.equal(
    host.totalAssetBytes,
    expectedBytes,
    `${ctx}: totalAssetBytes (${host.totalAssetBytes}) drifted from sum (${expectedBytes})`,
  );
  assert.ok(
    host.totalAssetBytes <= host.maxTotalAssetBytes,
    `${ctx}: totalAssetBytes (${host.totalAssetBytes}) exceeded maxTotalAssetBytes (${host.maxTotalAssetBytes})`,
  );

  const leasesPerSurface = new Map();
  for (const [leaseId, lease] of host.leases.entries()) {
    assert.ok(
      host.surfaces.has(lease.surfaceId),
      `${ctx}: dangling lease ${leaseId} references detached surface ${lease.surfaceId}`,
    );
    assert.ok(
      host.assets.has(lease.assetId),
      `${ctx}: dangling lease ${leaseId} references unregistered asset ${lease.assetId}`,
    );
    leasesPerSurface.set(lease.surfaceId, (leasesPerSurface.get(lease.surfaceId) || 0) + 1);
  }
  for (const [sid, count] of leasesPerSurface.entries()) {
    assert.ok(
      count <= host.maxLeasesPerSurface,
      `${ctx}: surface ${sid} lease count (${count}) exceeded maxLeasesPerSurface (${host.maxLeasesPerSurface})`,
    );
  }

  let expectedDeliveredBytes = 0;
  let expectedDeliveredCount = 0;
  for (const [sid, rec] of host.surfaces.entries()) {
    assert.ok(
      rec.deliveredBytes <= rec.maxDeliveredBytes,
      `${ctx}: surface ${sid} deliveredBytes (${rec.deliveredBytes}) exceeded maxDeliveredBytes (${rec.maxDeliveredBytes})`,
    );
    assert.ok(
      rec.deliveredCount <= rec.maxAssetDeliveries,
      `${ctx}: surface ${sid} deliveredCount (${rec.deliveredCount}) exceeded maxAssetDeliveries (${rec.maxAssetDeliveries})`,
    );
    expectedDeliveredBytes += rec.deliveredBytes;
    expectedDeliveredCount += rec.deliveredCount;
    if (rec.island) {
      assertIslandInvariants(rec.island, `${ctx}:surface=${sid}`);
      if (rec.suspended) {
        assert.equal(rec.island.suspended, true, `${ctx}: suspended surface ${sid} must have suspended island`);
      } else if (!rec.evicted) {
        assert.equal(rec.island.suspended, false, `${ctx}: active surface ${sid} must not hold suspended island`);
      }
    }
  }
  assert.equal(
    host.totalDeliveredBytes,
    expectedDeliveredBytes,
    `${ctx}: totalDeliveredBytes (${host.totalDeliveredBytes}) drifted from sum (${expectedDeliveredBytes})`,
  );
  assert.equal(
    host.totalDeliveredCount,
    expectedDeliveredCount,
    `${ctx}: totalDeliveredCount (${host.totalDeliveredCount}) drifted from sum (${expectedDeliveredCount})`,
  );
  assert.ok(
    host.totalDeliveredBytes <= host.maxTotalDeliveredBytes,
    `${ctx}: totalDeliveredBytes (${host.totalDeliveredBytes}) exceeded maxTotalDeliveredBytes (${host.maxTotalDeliveredBytes})`,
  );
  assert.ok(
    host.totalDeliveredCount <= host.maxTotalAssetDeliveries,
    `${ctx}: totalDeliveredCount (${host.totalDeliveredCount}) exceeded maxTotalAssetDeliveries (${host.maxTotalAssetDeliveries})`,
  );
  for (const [sid, entry] of islands.entries()) {
    assertIslandInvariants(entry.island, `${ctx}:island=${sid}`);
  }
}

async function runSeed(seed, steps, metrics) {
  const rng = makePrng(seed);
  const host = new BurinSurfaceAssetLeaseHost({
    maxActiveWebGL2Contexts: 2,
    maxLeasesPerSurface: 2,
    maxSingleAssetBytes: 1024,
    maxTotalAssetBytes: 1800,
    evictionTimeoutMs: 5,
    onEvictSurface: () => {
      metrics.evictions += 1;
    },
  });

  const surfaceIds = ["/s0", "/s1", "/s2", "/s3"];
  const assetIds = ["rig_a.glb", "rig_b.glb", "rig_c.glb", "tex_c.bin", "tex_d.bin", "huge_e.bin"];
  const validGlb = makeValidGlbBytes();
  const payloadFor = (aid, step) => {
    if (aid.endsWith(".glb")) return validGlb;
    if (aid === "huge_e.bin") return new Uint8Array(1200).fill(step & 0xff);
    return new Uint8Array(700).fill(step & 0xff);
  };
  const islands = new Map();
  const ports = new Map();

  const createFreshIsland = (sid) => {
    const canvas = makeFakeCanvas();
    const entry = { canvas, island: new BurinWebGL2Island(canvas) };
    islands.set(sid, entry);
    return entry;
  };

  try {
    for (let step = 0; step < steps; step++) {
      const sid = surfaceIds[randInt(rng, surfaceIds.length)];
      const aid = assetIds[randInt(rng, assetIds.length)];
      const op = randInt(rng, 14);
      const ctx = `seed=0x${seed.toString(16)} step=${step} op=${op}`;

      switch (op) {
        case 0: {
          const isGlb = aid.endsWith(".glb");
          const bytes = payloadFor(aid, step);
          const prev = host.assets.get(aid);
          const prevBytes = prev ? prev.bytes.byteLength : 0;
          const expectTooLarge = bytes.byteLength > host.maxSingleAssetBytes;
          const expectBudget = !expectTooLarge && (host.totalAssetBytes - prevBytes + bytes.byteLength > host.maxTotalAssetBytes);
          const spec = {
            bytes,
            mimeType: isGlb ? "model/gltf-binary" : "application/octet-stream",
            oneShot: rng() < 0.35,
          };
          if (expectTooLarge) {
            assert.throws(
              () => host.registerAsset(aid, spec),
              /ERR_ASSET_TOO_LARGE/,
              `${ctx}: oversized asset should throw ERR_ASSET_TOO_LARGE`,
            );
            metrics.tooLargeRejects += 1;
          } else if (expectBudget) {
            assert.throws(
              () => host.registerAsset(aid, spec),
              /ERR_ASSET_BUDGET_EXCEEDED/,
              `${ctx}: over-budget asset should throw ERR_ASSET_BUDGET_EXCEEDED`,
            );
            metrics.budgetRejects += 1;
          } else {
            host.registerAsset(aid, spec);
            const stored = host.assets.get(aid);
            assert.ok(stored, `${ctx}: registered asset must exist in host.assets`);
            assert.deepEqual(stored.bytes, bytes, `${ctx}: stored asset bytes must match registered bytes`);
            metrics.assetRegistrations += 1;
          }
          break;
        }
        case 1: {
          host.unregisterAsset(aid);
          break;
        }
        case 2: {
          // Always attach a fresh non-suspended island so host record and island start synchronized.
          const entry = createFreshIsland(sid);
          const port = makeMockPort();
          ports.set(sid, port);
          const allowed = rng() < 0.85 ? assetIds : assetIds.slice(0, 1);
          host.attachSurface(sid, {
            target: port,
            island: entry.island,
            usesWebGL2: true,
            allowedAssets: allowed,
            enforceSuspendAck: rng() < 0.6,
            releaseContextOnSuspend: rng() < 0.6,
          });
          break;
        }
        case 3: {
          host.detachSurface(sid);
          ports.delete(sid);
          break;
        }
        case 4: {
          host.suspendSurface(sid, "adversary");
          break;
        }
        case 5: {
          const recBefore = host.surfaces.get(sid);
          const wasSuspended = Boolean(recBefore && recBefore.suspended);
          const port = ports.get(sid);
          const outBefore = port ? port.outbox.length : 0;
          const resumed = host.resumeSurface(sid);
          const recAfter = host.surfaces.get(sid);
          if (!recBefore || recBefore.evicted || (recBefore.island && (recBefore.island.destroyed || !recBefore.island.gl))) {
            assert.equal(resumed, false, `${ctx}: resumeSurface must fail on missing/evicted/destroyed surface`);
          } else {
            assert.equal(resumed, true, `${ctx}: resumeSurface must succeed on valid surface`);
            assert.equal(recAfter.suspended, false, `${ctx}: resumed surface record must not be suspended`);
            assert.equal(recAfter.island.suspended, false, `${ctx}: resumed island must not be suspended`);
            if (recAfter.island._restoreQueued) {
              metrics.deferredRestores += 1;
            }
            if (wasSuspended && port) {
              assert.ok(port.outbox.length > outBefore, `${ctx}: resumeSurface must emit host:resume`);
              const resumeMsg = port.outbox[port.outbox.length - 1];
              assert.equal(resumeMsg.type, "host:resume", ctx);
              const expectedPending = Boolean(
                recAfter.island.contextLost ||
                (recAfter.island.gl && recAfter.island.gl.isContextLost()) ||
                recAfter.island._restorePending ||
                recAfter.island._restoreQueued,
              );
              assert.equal(
                resumeMsg.contextPendingRestore,
                expectedPending,
                `${ctx}: host:resume contextPendingRestore mismatch`,
              );
            }
          }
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
            const before = entry.canvas.stats();
            const readyToRender = Boolean(
              !entry.island.suspended &&
              !entry.island.destroyed &&
              !entry.island.contextLost &&
              !entry.island._restorePending &&
              !entry.island._restoreQueued &&
              !before.lost,
            );
            if (readyToRender) {
              assert.equal(
                entry.island._glResourcesAllocated,
                true,
                `${ctx}: live, unsuspended, restored island must have GL resources allocated`,
              );
            }
            const canUpload = Boolean(
              readyToRender ||
              (!entry.island.suspended &&
                !entry.island.destroyed &&
                !entry.island.contextLost &&
                entry.island._glResourcesAllocated),
            );
            const canDraw = readyToRender;
            const glyphs = new Uint8Array(16).fill(0x5a);
            entry.island.uploadGlyphAtlasR8(4, 4, glyphs);
            entry.island.drawInstances(120, 80, new Uint8Array(128));
            const after = entry.canvas.stats();
            if (canUpload) {
              assert.equal(after.texUploads, before.texUploads + 1, `${ctx}: active island must upload glyph atlas`);
              metrics.texUploadIncrements += 1;
            } else {
              assert.equal(after.texUploads, before.texUploads, `${ctx}: suspended/lost island must skip texImage2D`);
            }
            if (canDraw) {
              assert.equal(after.drawCalls, before.drawCalls + 1, `${ctx}: active island must issue drawArraysInstanced`);
              metrics.drawIncrements += 1;
            } else {
              assert.equal(after.drawCalls, before.drawCalls, `${ctx}: inactive/lost island must skip drawArraysInstanced`);
            }
          }
          break;
        }
        case 8: {
          const entry = islands.get(sid);
          const rec = host.surfaces.get(sid);
          if (entry && (!rec || rec.suspended) && rng() < 0.35) {
            entry.island.destroy();
            assert.equal(entry.island.resume(), false, `${ctx}: destroyed resume must return false`);
            assert.equal(entry.island.suspend(), false, `${ctx}: destroyed suspend must return false`);
          }
          break;
        }
        case 9: {
          const rec = host.surfaces.get(sid);
          const port = ports.get(sid);
          if (rec && port) {
            const burst = (!rec.suspended && rng() < 0.5) ? 3 : 1;
            for (let b = 0; b < burst; b++) {
              const reqId = `req-${step}-${b}`;
              const outBefore = port.outbox.length;
              const regIds = [...host.assets.keys()];
              const unleasedReg = regIds.filter((id) => ![...host.leases.values()].some((l) => l.surfaceId === sid && l.assetId === id));
              const targetAid = (unleasedReg.length > 0 && rng() < 0.85) ? unleasedReg[randInt(rng, unleasedReg.length)] : (regIds.length > 0 && rng() < 0.5 ? regIds[randInt(rng, regIds.length)] : aid);
              const existedBefore = host.assets.has(targetAid);
              const existingLeaseBefore = [...host.leases.values()].find((l) => l.surfaceId === sid && l.assetId === targetAid) || null;
              const hadLeaseBefore = Boolean(existingLeaseBefore);
              const surfaceLeaseCountBefore = [...host.leases.values()].filter((l) => l.surfaceId === sid).length;
              port.deliver({
                type: "surface:lease_req",
                surfaceId: sid,
                assetId: targetAid,
                reqId,
              });
              assert.equal(port.outbox.length, outBefore + 1, `${ctx}: surface:lease_req must emit exactly one reply`);
              const reply = port.outbox[outBefore];
              assert.equal(reply.type, "host:lease_res", ctx);
              assert.equal(reply.reqId, reqId, ctx);
              assert.equal(reply.surfaceId, sid, ctx);
              if (rec.suspended) {
                assert.equal(reply.ok, false, ctx);
                assert.equal(reply.error, "ERR_SURFACE_SUSPENDED", ctx);
              } else if (!rec.allowedAssets.has(targetAid)) {
                assert.equal(reply.ok, false, ctx);
                assert.equal(reply.error, "ERR_ASSET_FORBIDDEN", ctx);
              } else if (!existedBefore) {
                assert.equal(reply.ok, false, ctx);
                assert.equal(reply.error, "ERR_ASSET_NOT_FOUND", ctx);
              } else if (!hadLeaseBefore && surfaceLeaseCountBefore >= host.maxLeasesPerSurface) {
                assert.equal(reply.ok, false, ctx);
                assert.equal(reply.error, "ERR_LEASE_LIMIT_EXCEEDED", ctx);
                metrics.leaseLimitRejects += 1;
              } else {
                assert.equal(reply.ok, true, ctx);
                assert.ok(Number.isInteger(reply.leaseId) && reply.leaseId > 0, ctx);
                const storedLease = host.leases.get(reply.leaseId);
                assert.ok(storedLease, `${ctx}: reply.leaseId ${reply.leaseId} must exist in host.leases`);
                assert.equal(storedLease.surfaceId, sid, `${ctx}: stored lease surfaceId mismatch`);
                assert.equal(storedLease.assetId, targetAid, `${ctx}: stored lease assetId mismatch`);
                if (existingLeaseBefore) {
                  assert.equal(
                    reply.leaseId,
                    existingLeaseBefore.leaseId,
                    `${ctx}: repeat lease request must reuse original leaseId`,
                  );
                }
                metrics.leaseGrants += 1;
              }
            }
          }
          break;
        }
        case 10: {
          const rec = host.surfaces.get(sid);
          const port = ports.get(sid);
          if (rec && port) {
            const reqId = `asset-${step}`;
            const outBefore = port.outbox.length;
            const assetBefore = host.assets.get(aid);
            const wasOneShot = Boolean(assetBefore && assetBefore.oneShot);
            const expectedLen = assetBefore ? assetBefore.bytes.byteLength : 0;
            const expectedBytes = assetBefore ? assetBefore.bytes.slice() : null;
            const expectDeliveryLimit = Boolean(
              assetBefore &&
              (rec.deliveredCount + 1 > rec.maxAssetDeliveries ||
                host.totalDeliveredCount + 1 > host.maxTotalAssetDeliveries),
            );
            const expectDeliveryBudget = Boolean(
              assetBefore && !expectDeliveryLimit &&
              (rec.deliveredBytes + expectedLen > rec.maxDeliveredBytes ||
                host.totalDeliveredBytes + expectedLen > host.maxTotalDeliveredBytes),
            );
            port.deliver({
              type: "surface:asset_req",
              surfaceId: sid,
              assetId: aid,
              reqId,
            });
            assert.equal(port.outbox.length, outBefore + 1, `${ctx}: surface:asset_req must emit exactly one reply`);
            const reply = port.outbox[outBefore];
            assert.equal(reply.type, "host:asset_res", ctx);
            assert.equal(reply.reqId, reqId, ctx);
            if (rec.suspended) {
              assert.equal(reply.ok, false, ctx);
              assert.equal(reply.error, "ERR_SURFACE_SUSPENDED", ctx);
            } else if (!rec.allowedAssets.has(aid)) {
              assert.equal(reply.ok, false, ctx);
              assert.equal(reply.error, "ERR_ASSET_FORBIDDEN", ctx);
            } else if (!assetBefore) {
              assert.equal(reply.ok, false, ctx);
              assert.equal(reply.error, "ERR_ASSET_NOT_FOUND", ctx);
            } else if (expectDeliveryLimit) {
              assert.equal(reply.ok, false, ctx);
              assert.equal(reply.error, "ERR_ASSET_DELIVERY_LIMIT_EXCEEDED", ctx);
            } else if (expectDeliveryBudget) {
              assert.equal(reply.ok, false, ctx);
              assert.equal(reply.error, "ERR_ASSET_DELIVERY_BUDGET_EXCEEDED", ctx);
            } else {
              assert.equal(reply.ok, true, ctx);
              assert.equal(reply.byteLength, expectedLen, ctx);
              assert.ok(reply.buffer instanceof ArrayBuffer && reply.buffer.byteLength === expectedLen, ctx);
              assert.deepEqual(
                new Uint8Array(reply.buffer),
                expectedBytes,
                `${ctx}: delivered asset bytes must match registered bytes`,
              );
              metrics.assetFetches += 1;
              if (wasOneShot) {
                assert.equal(host.assets.has(aid), false, `${ctx}: one-shot asset must be consumed after delivery`);
                const retryBefore = port.outbox.length;
                port.deliver({
                  type: "surface:asset_req",
                  surfaceId: sid,
                  assetId: aid,
                  reqId: `${reqId}-retry`,
                });
                assert.equal(port.outbox.length, retryBefore + 1, ctx);
                assert.equal(port.outbox[retryBefore].ok, false, ctx);
                assert.equal(port.outbox[retryBefore].error, "ERR_ASSET_NOT_FOUND", ctx);
                metrics.oneShotConsumes += 1;
              }
            }
          }
          break;
        }
        case 11: {
          // Valid and stale surface:suspend_ack delivery through mock port.
          const rec = host.surfaces.get(sid);
          const port = ports.get(sid);
          if (rec && port && rec.suspended) {
            const sendValid = rng() < 0.5;
            const outBefore = port.outbox.length;
            const timerBefore = rec._evictTimer;
            port.deliver({
              type: "surface:suspend_ack",
              surfaceId: sid,
              suspendId: sendValid ? rec.suspendId : rec.suspendId + 999,
              reqId: `ack-${step}`,
            });
            assert.equal(port.outbox.length, outBefore + 1, `${ctx}: suspend_ack must emit reply`);
            const reply = port.outbox[outBefore];
            assert.equal(reply.type, "host:suspend_ack_ok", ctx);
            if (sendValid) {
              assert.equal(reply.ok, true, `${ctx}: matching suspend_ack must succeed`);
              assert.equal(rec._evictTimer, null, `${ctx}: matching suspend_ack must clear eviction timer`);
              metrics.validSuspendAcks += 1;
            } else {
              assert.equal(reply.ok, false, `${ctx}: stale suspend_ack must be rejected`);
              assert.equal(
                rec._evictTimer,
                timerBefore,
                `${ctx}: stale suspend_ack must leave eviction watchdog unchanged`,
              );
              if (timerBefore !== null) {
                metrics.staleSuspendAcks += 1;
              }
            }
          }
          break;
        }
        case 12: {
          // Flush queued async WebGL context loss/restore events and allow short eviction timers to fire.
          for (const entry of islands.values()) {
            entry.canvas.flushEvents(2);
          }
          if (rng() < 0.35) {
            await new Promise((r) => setTimeout(r, 10));
            for (const entry of islands.values()) {
              entry.canvas.flushEvents(4);
            }
          }
          break;
        }
        case 13: {
          // Hostile / malformed messages must never throw uncaught exceptions.
          const port = ports.get(sid);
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
          const chosen = hostileMsgs[randInt(rng, hostileMsgs.length)];
          if (port) port.deliver(chosen);
          else host.handleSurfaceMessage(sid, chosen);
          break;
        }
      }

      assertHostInvariants(host, islands, ctx);
    }

    // Drain any pending async restore/loss events and verify invariants hold at rest.
    const maxDrainPasses = 8;
    for (let pass = 0; pass < maxDrainPasses; pass++) {
      for (const entry of islands.values()) {
        entry.canvas.flushEvents(16);
      }
      const hasPending = [...islands.values()].some(
        (entry) =>
          entry.canvas.pendingCount() > 0 ||
          (!entry.island.destroyed && (entry.island._restoreQueued || entry.island._restorePending)),
      );
      const hasTimers = [...host.surfaces.values()].some((rec) => rec._evictTimer !== null);
      if (!hasPending && !hasTimers) break;
      await new Promise((r) => setTimeout(r, 15));
    }
    for (const [sid, entry] of islands.entries()) {
      assert.equal(
        entry.canvas.pendingCount(),
        0,
        `seed=0x${seed.toString(16)} post-drain: pending canvas events remain for ${sid}`,
      );
      if (!entry.island.destroyed) {
        assert.equal(
          entry.island._restoreQueued,
          false,
          `seed=0x${seed.toString(16)} post-drain: _restoreQueued remains true for ${sid}`,
        );
        assert.equal(
          entry.island._restorePending,
          false,
          `seed=0x${seed.toString(16)} post-drain: _restorePending remains true for ${sid}`,
        );
      }
    }
    assertHostInvariants(host, islands, `seed=0x${seed.toString(16)} post-drain`);
  } finally {
    host.destroy();
  }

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

const metrics = {
  assetRegistrations: 0,
  tooLargeRejects: 0,
  budgetRejects: 0,
  leaseGrants: 0,
  leaseLimitRejects: 0,
  assetFetches: 0,
  oneShotConsumes: 0,
  validSuspendAcks: 0,
  staleSuspendAcks: 0,
  evictions: 0,
  drawIncrements: 0,
  texUploadIncrements: 0,
  deferredRestores: 0,
};

// Regression: suspend() canceling a queued restore before webglcontextlost arrives
// must clear both _restoreQueued and _restorePending so the island does not wedge.
{
  const canvas = makeFakeCanvas();
  const island = new BurinWebGL2Island(canvas);
  try {
    assert.equal(island.suspend({ releaseContext: true }), true);
    assert.equal(island._lossEventPending, true);
    assert.equal(island.resume(), false);
    assert.equal(island._restoreQueued, true);
    assert.equal(island._restorePending, true);

    // Cancel the queued restore before webglcontextlost is delivered.
    assert.equal(island.suspend(), true);
    assert.equal(island._restoreQueued, false);
    assert.equal(island._restorePending, false);

    // Deliver the pending webglcontextlost; island remains suspended with no pending restore.
    canvas.flushEvents(4);
    assert.equal(island._lossEventPending, false);
    assert.equal(island._restoreQueued, false);
    assert.equal(island._restorePending, false);
    assert.equal(island.contextLost, true);

    // A later resume must still restore the context and reallocate GL resources.
    assert.equal(island.resume(), false);
    assert.equal(island._restorePending, true);
    canvas.flushEvents(4);
    assert.equal(island.contextLost, false);
    assert.equal(island._restorePending, false);
    assert.equal(island._glResourcesAllocated, true);
  } finally {
    island.destroy();
  }
}

const seeds = [0xb0120001, 0xb0120002, 0xb0120003, 0xb0120004, 0xb0120019];
const stepsPerSeed = 300;
for (const seed of seeds) {
  await runSeed(seed, stepsPerSeed, metrics);
}

for (const [k, v] of Object.entries(metrics)) {
  assert.ok(v > 0, `web_adversary: expected non-zero coverage for ${k}, got ${v}`);
}

console.log(
  `web_adversary: PASS (${seeds.length} seeds x ${stepsPerSeed} steps = ${seeds.length * stepsPerSeed} ops, 0 invariant violations; ` +
  `leases=${metrics.leaseGrants}, leaseCaps=${metrics.leaseLimitRejects}, fetches=${metrics.assetFetches}, oneShot=${metrics.oneShotConsumes}, ` +
  `tooLarge=${metrics.tooLargeRejects}, budgetCaps=${metrics.budgetRejects}, acks=${metrics.validSuspendAcks}/${metrics.staleSuspendAcks}, ` +
  `evictions=${metrics.evictions}, draws=${metrics.drawIncrements}, deferredRestores=${metrics.deferredRestores})`,
);
