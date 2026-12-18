// Run with node tests/web_multiply.mjs.
import assert from "node:assert/strict";
import { BurinWebGL2Island, WEBGL2_UBER_FRAGMENT_GLSL } from "../hosts/web/burin_dom.mjs";

const straight = "#version 300 es\nprecision highp float; out vec4 c; void main(){ c=vec4(1.,0.,0.,0.5); }";
const premultiplied = straight.replace("1.,", "0.5,");
const memory = new WebAssembly.Memory({ initial: 1 });
new Uint8Array(memory.buffer).set(new TextEncoder().encode(straight));
const wasmExports = {
  memory,
  burin_wasm_webgl2_vert_glsl_ptr: () => 0,
  burin_wasm_webgl2_vert_glsl_len: () => 0,
  burin_wasm_webgl2_frag_glsl_ptr: () => 0,
  burin_wasm_webgl2_frag_glsl_len: () => straight.length,
};
const calls = [];
const gl = new Proxy({
  isContextLost: () => false,
  ONE: 1, SRC_ALPHA: 2, ONE_MINUS_SRC_ALPHA: 3, DST_COLOR: 4, ZERO: 0, ONE_MINUS_DST_ALPHA: 5,
  ALREADY_SIGNALED: true,
}, {
  get(target, key) {
    return target[key] ?? ((...args) => {
      calls.push([key, ...args]);
      return true;
    });
  },
});
const canvas = { width: 32, height: 32, getContext: () => gl };
const bytes = new Uint8Array(4 * 128 + 7).subarray(7);
const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.length);
view.setUint32(112, 262, true); // Low byte matches image, full kind does not.
view.setUint32(116, 32, true);
view.setUint32(2 * 128 + 112, 6, true);
view.setUint32(2 * 128 + 116, 32 | 64, true);
const normal = bytes.subarray(0, 256);
const blends = () => calls.filter(([name]) => name === "blendFuncSeparate").map(call => call.slice(1));

for (const args of [
  [undefined, straight],
  [{ wasmExports, vertexGlsl: "#version 300 es\nvoid main(){ gl_Position=vec4(0.); }" }],
  [{ fragmentGlsl: straight }],
  [{ fragmentGlsl: straight, premultipliedFragmentOutput: false }],
]) {
  const island = new BurinWebGL2Island(canvas, ...args);
  calls.length = 0;
  assert.equal(island.tryDrawInstances(32, 32, normal), true);
  assert.deepEqual(blends(), [[2, 3, 1, 3]]);
  const pending = island._frameFences.slice();
  assert.equal(pending.length, 1);
  calls.length = 0;
  for (const input of [bytes, view, new Uint8ClampedArray(bytes)]) {
    for (const method of ["drawInstances", "tryDrawInstances"]) {
      assert.throws(() => island[method](32, 32, input), /premultipliedFragmentOutput/);
      assert.deepEqual(calls, [], "no fence poll, clear, upload or draw on rejection");
      assert.deepEqual(island._frameFences, pending);
    }
  }
  // Replay late and early multiply markers at deterministic offsets within the same batch.
  let seed = 0x45acd;
  const batch = new Uint8Array(17 * 128);
  for (let i = 0; i < 32; i++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    const offset = (seed % 17) * 128;
    batch.fill(0);
    batch[offset + 112] = 6;
    batch[offset + 116] = 32;
    assert.throws(() => island.tryDrawInstances(32, 32, batch), TypeError);
    assert.deepEqual(calls, []);
  }
  assert.equal(island.tryDrawInstances(32, 32, normal), true);
  island.destroy();
}

for (const [args, factor] of [
  [[], gl.SRC_ALPHA],
  [[undefined, WEBGL2_UBER_FRAGMENT_GLSL], gl.SRC_ALPHA],
  [[{ premultipliedFragmentOutput: true }], gl.ONE],
  [[{ fragmentGlsl: premultiplied, premultipliedFragmentOutput: true }], gl.ONE],
]) {
  const island = new BurinWebGL2Island(canvas, ...args);
  calls.length = 0;
  island.drawInstances(32, 32, view);
  assert.deepEqual(blends(), [[factor, 3, 1, 3], [4, 3, 0, 1], [5, 1, 1, 3], [factor, 3, 1, 3]]);
  assert.deepEqual(calls.filter(([name]) => name === "drawArraysInstanced").map(call => call.at(-1)), [2, 1, 1, 1]);
  island.destroy();
}

// A context without separate alpha blending can still draw ordinary frames.
const fallback = new BurinWebGL2Island(canvas);
gl.blendFuncSeparate = false;
calls.length = 0;
assert.throws(() => fallback.drawInstances(32, 32, bytes), /blendFuncSeparate/);
assert.deepEqual(calls, []);
fallback.drawInstances(32, 32, normal);
assert.ok(calls.some(([name]) => name === "blendFunc"));
fallback.destroy();
