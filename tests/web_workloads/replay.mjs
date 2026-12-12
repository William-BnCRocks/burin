import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import { decodePatchBuffer, OP_SET_TEXT } from '../../hosts/web/burin_dom.mjs';

const wasm = await readFile(new URL('../../zig-out/bin/web_workloads.wasm', import.meta.url));
const { instance: { exports: api } } = await WebAssembly.instantiate(wasm);
const bytes = (ptr, size) => new Uint8Array(api.memory.buffer, ptr, size);

function replay(scene) {
  assert.equal(api.init(scene), 1);
  const html = new TextDecoder('utf-8', { fatal: true }).decode(bytes(api.html_ptr(), api.html_len()));
  assert.match(html, /<button /);
  assert.match(html, /<canvas /);
  const hash = createHash('sha256').update(html);
  let previous = 0;
  for (let tick = 0; tick < 240; tick++) {
    const selection = Math.floor(tick / 30) % 4;
    const width = [320, 768, 1920, 3840][tick % 4];
    const count = api.frame(tick, selection, tick * 7 % 1001, tick * 19 % 1001, width, 540);
    assert(count > 500 && count <= 4096);
    const patches = bytes(api.patches_ptr(), api.patches_len());
    const decoded = decodePatchBuffer(patches);
    assert.deepEqual(decoded.map(p => p.nodeId), selection === previous ? [4] : [3, 4]);
    for (const p of decoded) assert(p.op === OP_SET_TEXT && p.text && html.includes('data-node-id="' + p.nodeId + '"'));
    hash.update(patches).update(bytes(api.instances_ptr(), count * 128));
    previous = selection;
  }
  return hash.digest('hex');
}

const first = replay(0);
const second = replay(1);
assert.notEqual(first, second);
assert.equal(replay(0), first);
assert.equal(replay(1), second);
assert.equal(api.init(2), 0);
assert.equal(api.frame(0, 0, 0, 0, 960, 540), 0);
console.log('Replayed both web workloads twice', first, second);
