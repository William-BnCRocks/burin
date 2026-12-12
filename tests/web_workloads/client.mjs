import { BurinDomHost, BurinWebGL2Island } from './burin_dom.mjs';

const root = document.querySelector('#surface');
const canvas = root.querySelector('canvas');
const status = document.querySelector('#tier');
const scene = Number(root.dataset.scene);
const now = () => performance.now();
const nextFrame = () => new Promise(resolve => requestAnimationFrame(resolve));
const { instance } = await WebAssembly.instantiateStreaming(fetch('./workload.wasm'));
const api = instance.exports;
if (api.init(scene) !== 1) throw Error('initialization failed');

let x = 500, y = 500, selection = 0, tick = 0, island;
let width, height, count, patches;
const host = new BurinDomHost({
  root,
  callbacks: {
    onClick(id) {
      if (id !== 2) return;
      selection = (selection + 1) % 4;
      update(tick);
    },
    onMountIsland(id, element, w, h) {
      if (!w || !h) return;
      width = Math.max(1, Math.round(w));
      height = Math.max(1, Math.round(h));
      if (island && !island.suspended) update(tick);
    }
  }
});
const title = host.nodes.get(3);
const metric = host.nodes.get(4);
title.setAttribute('aria-live', 'polite');
metric.id = 'metric';
canvas.setAttribute('aria-describedby', 'metric');
canvas.setAttribute('aria-label', scene ? 'Transit map' : 'Price and volume chart');
canvas.setAttribute('role', 'img');
canvas.tabIndex = 0;
canvas.addEventListener('pointermove', event => {
  const box = canvas.getBoundingClientRect();
  x = Math.round(1000 * (event.clientX - box.left) / box.width);
  y = Math.round(1000 * (event.clientY - box.top) / box.height);
  update(tick);
});
canvas.addEventListener('keydown', event => {
  const step = { ArrowLeft: [-25, 0], ArrowRight: [25, 0], ArrowUp: [0, -25], ArrowDown: [0, 25] }[event.key];
  if (!step) return;
  event.preventDefault();
  x += step[0];
  y += step[1];
  update(tick);
});

function update(time, timer, clearOnly = false) {
  tick = time;
  x = Math.min(1000, Math.max(0, x));
  y = Math.min(1000, Math.max(0, y));
  count = api.frame(tick, selection, x, y, width, height);
  const bytes = api.memory.buffer;
  const len = api.patches_len();
  if (!count || len % 128) throw Error('invalid frame');
  patches = len ? host.applyPatchBuffer(new Uint8Array(bytes, api.patches_ptr(), len), { throwOnError: true }) : 0;
  if (patches !== len / 128) throw Error('incomplete DOM update');
  if (!island || island.suspended) return;
  if (island.contextLost || island.gl.isContextLost()) throw Error('WebGL context lost');
  // Keep the same frame generation, DOM work and changing canvas, omitting
  // just the instance upload and draw to isolate the cost of composition.
  if (clearOnly) {
    const gl = island.gl;
    gl.clearColor((tick % 64) / 255, 25/255, 35/255, 1);
    gl.clear(gl.COLOR_BUFFER_BIT);
    return;
  }
  timer?.begin();
  island.drawInstances(width, height, new Uint8Array(bytes, api.instances_ptr(), count * 128), [16/255, 25/255, 35/255, 1]);
  timer?.end();
}

function compose(enabled) {
  if (enabled) {
    island ??= new BurinWebGL2Island(canvas);
    if (island.suspended && !island.resume()) throw Error('resume failed');
  } else {
    island?.suspend();
  }
  canvas.style.visibility = enabled ? 'visible' : 'hidden';
  status.textContent = enabled ? 'Live projection' : 'Text view';
  update(tick);
}

// Read back outside timing. A uniform clear or stale selection must fail the run.
function snapshot() {
  update(tick);
  const gl = island.gl;
  const pixels = new Uint8Array(canvas.width * canvas.height * 4);
  gl.readPixels(0, 0, canvas.width, canvas.height, gl.RGBA, gl.UNSIGNED_BYTE, pixels);
  if (gl.getError() !== gl.NO_ERROR) throw Error('readback failed');
  const words = new Uint32Array(pixels.buffer);
  let hash = 2166136261, changed = 0;
  for (const word of words) {
    hash = Math.imul(hash ^ word, 16777619);
    if (word !== words[0]) changed++;
  }
  if (changed < words.length / 100) throw Error('empty frame');
  return { hash: hash >>> 0, name: title.textContent, value: metric.textContent, count,
    size: [canvas.width, canvas.height] };
}

function gpuTimer(gl) {
  const ext = gl.getExtension('EXT_disjoint_timer_query_webgl2');
  if (!ext) throw Error('hardware timer unavailable');
  const pending = [], samples = [];
  let invalid = 0;
  return {
    begin() {
      const query = gl.createQuery();
      pending.push(query);
      gl.beginQuery(ext.TIME_ELAPSED_EXT, query);
    },
    end() { gl.endQuery(ext.TIME_ELAPSED_EXT); },
    collect() {
      const disjoint = gl.getParameter(ext.GPU_DISJOINT_EXT);
      while (pending.length && (disjoint || gl.getQueryParameter(pending[0], gl.QUERY_RESULT_AVAILABLE))) {
        const q = pending.shift();
        const ms = disjoint ? 0 : gl.getQueryParameter(q, gl.QUERY_RESULT) / 1e6;
        if (ms > 0 && Number.isFinite(ms)) samples.push(ms);
        else invalid++;
        gl.deleteQuery(q);
      }
    },
    async finish() {
      for (let i = 0; pending.length && i < 120; i++) {
        await nextFrame();
        this.collect();
      }
      if (pending.length || !samples.length || gl.getError() !== gl.NO_ERROR) throw Error('invalid GPU samples');
      return { samples, invalid };
    }
  };
}

async function measure(frames, mode) {
  const gpu = mode !== 'dom';
  compose(gpu);
  await nextFrame();
  const gl = gpu && island.gl;
  const timer = mode === 'instrumented' ? gpuTimer(gl) : null;
  const cpu = [], intervals = [];
  let applied = 0, previous;
  for (let i = -20; i < frames; i++) {
    const at = await nextFrame();
    if (i >= 0) intervals.push(at - previous);
    previous = at;
    timer?.collect();
    const n = i + 20;
    x = (n * 11) % 1001;
    y = (n * 17) % 1001;
    selection = Math.floor(n / 30) % 4;
    const start = now();
    update(n, i >= 0 ? timer : null, mode === 'clear');
    if (i >= 0) {
      cpu.push(now() - start);
      applied += patches;
    }
  }
  if (!applied) throw Error('no live patches');
  const timing = timer ? await timer.finish() : null;
  return { cpu, intervals, applied, count, timing };
}

// One blocking pixel read per batch orders the draw calls before the end time.
// No layout, browser presentation or display refresh is guaranteed in this loop.
function throughput() {
  const gl = island.gl;
  const pixel = new Uint8Array(4);
  const drain = () => gl.readPixels(0, 0, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, pixel);
  const batches = [];
  drain();
  for (let batch = 0; batch < 5; batch++) {
    const start = now();
    for (let n = 0; n < 60; n++) {
      x = n * 13;
      y = n * 7;
      selection = Math.floor(n / 15);
      update(n);
    }
    drain();
    batches.push(60000 / (now() - start));
  }
  if (gl.getError() !== gl.NO_ERROR || gl.isContextLost()) throw Error('incomplete batch');
  return batches;
}

function device() {
  const gl = island.gl;
  const info = gl.getExtension('WEBGL_debug_renderer_info');
  return info && gl.getParameter(info.UNMASKED_RENDERER_WEBGL);
}

compose(false);
window.workload = { compose, snapshot, device, measure, throughput, nextFrame };
