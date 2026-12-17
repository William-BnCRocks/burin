import { BurinDomHost, BurinWebGL2Island } from './burin_dom.mjs';
import { BurinWasmSession, ReplacementChannel } from './replacement.mjs';
import { decodeMultiplexPacket, encodeMultiplexPacket, TrackKind } from './etch_v2_bridge.mjs';

const check = (ok, msg) => { if (!ok) throw Error(msg); };
const now = () => performance.now();
const raf = () => new Promise(requestAnimationFrame);
const remote = new URL(import.meta.url).searchParams.has('remote');
const revisions = remote ? [1] : [1,2,3,4,5];
const assets = await Promise.all(['workload', 'policy', ...revisions.map(i => 'live-' + i)]
  .map(name => WebAssembly.compileStreaming(fetch(name + '.wasm'))));
const [workload, policy, ...modules] = assets;
const sets = modules.map((view, i) => ({
  core: 1, schema: 1, revision: i + 1, setId: i + 1, modules: { view },
}));
sets[0].coreModule = modules[0];

function event(socket, name) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(Error('socket timeout: ' + name)), 5000);
    socket.addEventListener(name, e => { clearTimeout(timer); resolve(e.data); }, { once: true });
  });
}

async function prepare(socket, channel, n, session, pins) {
  const start = now();
  const received = event(socket, 'message');
  socket.send('next');
  const bytes = await received;
  const arrived = now();
  if (remote) check(bytes instanceof ArrayBuffer && bytes.byteLength <= 96 + 65536, 'oversized delivery');
  const pkt = decodeMultiplexPacket(bytes);
  const f = pkt.frame;
  check(pkt.track === TrackKind.RELIABLE_INPUT && pkt.surfaceId === 7 && pkt.seq === BigInt(n)
    && f.surfaceIncarnation === 11n && !f.presentationFrameId && !f.actionGen && !f.hitTestSnapshotId, 'offer route');
  let delivery;
  if (remote) {
    // Validate the complete selector against this fixture's fixed sequence.
    // The client's digest list is provisioned independently of the socket.
    const view = new DataView(pkt.payload.buffer, pkt.payload.byteOffset, pkt.payload.length);
    const revision = n + 1;
    const expected = [0x31525542, 9, 42, n, 1, 1, revision, revision];
    check(pkt.payload.length > 32 && expected.every((v, i) => view.getUint32(4*i, true) === v), 'selector mismatch');
    const wasm = pkt.payload.subarray(32);
    const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', wasm));
    const digest = Array.from(hash, b => b.toString(16).padStart(2, '0')).join('');
    check(digest === pins[n-1], 'unapproved Wasm digest');
    const verified = now();
    const module = await WebAssembly.compile(wasm);
    delivery = { byteLength: wasm.length, digest, verifyMs: verified - arrived, compileMs: now() - verified };
    channel = new ReplacementChannel(session, [{
      core: 1, schema: 1, revision, setId: revision, modules: {view: module},
    }]);
  }
  check(channel.receive(remote ? pkt.payload.subarray(0, 32) : pkt.payload), 'offer rejected');
  return { pkt, start, arrived, ready: now(), channel, delivery };
}

function commit(socket, prepared) {
  const { pkt, start, arrived, ready, channel, delivery } = prepared;
  const activated = now();
  const { result, ack } = channel.frame();
  check(result === 'hot', result);
  const reply = encodeMultiplexPacket({ track: pkt.track, surfaceId: 7, frame: pkt.frame, seq: pkt.seq, payload: ack });
  const committed = now();
  const confirmed = event(socket, 'message');
  socket.send(reply);
  return {
    confirmation: confirmed.then(value => check(value === 'ok', 'ack rejected')),
    timing: { ...delivery, arrivalMs: arrived - start, prepareMs: ready - arrived,
      activationMs: committed - activated, requestAt: start },
  };
}

// Both scenes emit only rounded boxes and line segments. Retain SVG elements
// across frames, updating only the attributes whose record words changed.
function svgRenderer(svg) {
  let prior = new Uint32Array();
  return bytes => {
    const words = new Uint32Array(bytes.buffer, bytes.byteOffset, bytes.byteLength / 4);
    const floats = new Float32Array(words.buffer, words.byteOffset, words.length);
    for (let i = 0; i < words.length; i += 32) {
      const line = words[i+28] === 4;
      check(line || words[i+28] === 0, 'unexpected primitive');
      const tag = line ? 'line' : 'rect';
      let el = svg.children[i/32];
      const fresh = el?.localName !== tag;
      if (fresh) {
        const node = document.createElementNS(svg.namespaceURI, tag);
        if (el) el.replaceWith(node);
        else svg.append(node);
        el = node;
        if (line) el.setAttribute('stroke-linecap', 'round');
      }
      const keys = line ? ['x1','y1','x2','y2'] : ['x','y','width','height'];
      for (let j = 0; j < 4; ++j)
        if (fresh || words[i+j] !== prior[i+j]) el.setAttribute(keys[j], floats[i+j]);
      const k = i + (line ? 24 : 4);
      if (fresh || words[k] !== prior[k]) el.setAttribute(line ? 'stroke-width' : 'rx', floats[k]);
      if (fresh || [8,9,10,11].some(j => words[i+j] !== prior[i+j])) {
        const [r,g,b,a] = floats.subarray(i+8, i+12);
        el.setAttribute(line ? 'stroke' : 'fill', 'rgba(' + [255*r,255*g,255*b,a].join(',') + ')');
      }
    }
    while (svg.children.length > words.length / 32) svg.lastChild.remove();
    prior = words.slice();
  };
}

function gpuTimer(gl) {
  const ext = gl.getExtension('EXT_disjoint_timer_query_webgl2');
  check(ext, 'missing GPU timer');
  const queries = [], samples = [];
  let invalid = 0;
  function collect() {
    const disjoint = gl.getParameter(ext.GPU_DISJOINT_EXT);
    while (queries.length && (disjoint || gl.getQueryParameter(queries[0], gl.QUERY_RESULT_AVAILABLE))) {
      const q = queries.shift();
      const ms = disjoint ? 0 : gl.getQueryParameter(q, gl.QUERY_RESULT) / 1e6;
      if (ms > 0) samples.push(ms);
      else ++invalid;
      gl.deleteQuery(q);
    }
  }
  return {
    begin() {
      collect();
      const q = gl.createQuery();
      queries.push(q);
      gl.beginQuery(ext.TIME_ELAPSED_EXT, q);
    },
    end() { gl.endQuery(ext.TIME_ELAPSED_EXT); },
    async finish() {
      for (let i = 0; i < 120 && queries.length; ++i) { await raf(); collect(); }
      check(!queries.length && samples.length && !gl.getError(), 'timer failure');
      return { samples, invalid };
    },
  };
}

function renderTarget(scene, mode) {
  const width = innerWidth, height = innerHeight;
  const api = new WebAssembly.Instance(workload).exports;
  const span = (offset, length) => new Uint8Array(api.memory.buffer, offset, length);
  check(api.init(scene), 'scene init');
  document.body.innerHTML = new TextDecoder().decode(span(api.html_ptr(), api.html_len()));
  const canvas = document.querySelector('canvas');
  const host = mode === 'gpu' ? null : new BurinDomHost({root: document.body});
  if (!host) document.body.replaceChildren(canvas);
  canvas.width = width;
  canvas.height = height;
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  const project = svgRenderer(svg);
  if (mode === 'semantic') {
    canvas.replaceWith(svg);
    svg.setAttribute('viewBox', '0 0 ' + width + ' ' + height);
    svg.setAttribute('aria-label', scene ? 'Transit atlas' : 'Market tape');
  }
  const island = mode === 'semantic' ? null : new BurinWebGL2Island(canvas);
  const gl = island?.gl;
  const renderer = gl && gl.getParameter(gl.getExtension('WEBGL_debug_renderer_info').UNMASKED_RENDERER_WEBGL);
  if (gl) check(renderer && !/swiftshader|llvmpipe|software|basic render/i.test(renderer), 'software renderer');
  const button = host?.nodes.get(2);
  button?.focus();
  return {
    renderer, gl,
    draw(tick, selection, timer) {
      const count = api.frame(tick, selection, tick * 7 % 1001, tick * 19 % 1001, width, height);
      check(count > 500 && count <= 4096, 'invalid record count');
      const records = span(api.instances_ptr(), count * 128);
      if (host) {
        const len = api.patches_len();
        check(host.applyPatchBuffer(span(api.patches_ptr(), len), {throwOnError: true}) === len / 128, 'DOM patch');
      }
      if (gl) {
        check(gl.drawingBufferWidth === width && gl.drawingBufferHeight === height, 'backing size changed');
        timer?.begin();
        island.drawInstances(width, height, records);
        timer?.end();
      } else project(records);
      return count;
    },
    label() { return host?.nodes.get(3).textContent; },
    verify() {
      if (host) check(button === document.activeElement && host.nodes.get(4).textContent, 'focus or metric lost');
    },
    fingerprint() {
      let bytes;
      if (gl) {
        bytes = new Uint8Array(width * height * 4);
        gl.readPixels(0, 0, width, height, gl.RGBA, gl.UNSIGNED_BYTE, bytes);
        check(!gl.getError(), 'readback');
      } else bytes = new TextEncoder().encode(svg.outerHTML);
      let hash = 2166136261;
      for (const byte of bytes) hash = Math.imul(hash ^ byte, 16777619);
      return hash >>> 0;
    },
    destroy() { host?.destroy(); island?.destroy(); },
  };
}

function stats(a) {
  if (!a.length) return null;
  const sorted = [...a].sort((x,y) => x-y);
  const at = q => sorted[Math.ceil(a.length * q) - 1];
  return { n: a.length, p50: at(.50), p95: at(.95), p99: at(.99), max: at(1) };
}

export async function run({ scene, mode, rate, live, url, pins, prestage = null }) {
  const openedAt = now();
  const session = new BurinWasmSession({region: 9, incarnation: 42, policy, initial: sets[0]});
  const channel = new ReplacementChannel(session, sets.slice(1));
  const target = renderTarget(scene, mode);
  const socket = live && new WebSocket(url);
  if (socket) { socket.binaryType = 'arraybuffer'; await event(socket, 'open'); }
  const timer = target.gl && gpuTimer(target.gl);
  for (let i = 0; i < 16; i++) target.draw(i, 0);
  await raf();
  const rAF = [], work = [], late = [], events = [];
  let active = true, previous = await raf();
  function sample(ts) {
    if (!active) return;
    rAF.push(ts - previous);
    previous = ts;
    requestAnimationFrame(sample);
  }
  let records = 0, candidate, confirmation, staged;
  // Install the rejection handler immediately. Any asynchronous failure is
  // rethrown at the next boundary, even if it precedes the scheduled tick.
  const observe = p => p.catch(error => ({error}));
  async function checked(p) {
    const result = await p;
    if (result?.error) throw result.error;
    return result;
  }
  // Prime only the first update before starting the measured schedule.
  // Further offers begin after the preceding receipt, leaving up to 64 ticks.
  if (remote && prestage) {
    staged = await prepare(socket, channel, 1, session, pins);
    previous = await raf();
  }
  const primeMs = staged ? staged.ready - staged.start : 0;
  requestAnimationFrame(sample);
  const start = now();
  for (let i = 0; i < 256; ++i) {
    const due = rate ? start + i * 1000 / rate : 0;
    if (rate) {
      const delay = due - now();
      if (delay > 1) await new Promise(resolve => setTimeout(resolve, delay));
    }
    const old = session.generation;
    const offer = live && i % 64 === 32;
    let exchangeStats;
    if (live && prestage && !remote && i % 64 === 0) {
      // Only one offer or receipt may be in flight on this ordered stream.
      candidate = observe(checked(confirmation).then(() => prepare(socket, channel, old, session, pins)));
    }
    if (offer) {
      const boundary = now();
      let prepared;
      if (remote && prestage) {
        // A late candidate cannot stall a scheduled draw or silently change
        // the tested schedule. Reject that trial rather than comparing it.
        check(staged, 'remote candidate missed scheduled commit ' + i);
        if (staged.error) throw staged.error;
        prepared = staged;
      } else {
        prepared = prestage ? await checked(candidate) : await prepare(socket, channel, old, session, pins);
      }
      const waitMs = now() - boundary;
      const result = commit(socket, prepared);
      confirmation = observe(result.confirmation);
      if (remote && prestage && old < 4) {
        staged = null;
        observe(checked(confirmation).then(() => prepare(socket, channel, old + 1, session, pins)))
          .then(next => { staged = next; });
      }
      if (!prestage) await checked(confirmation);
      const {requestAt, ...timing} = result.timing;
      // Retain the original combined preparation/activation field for
      // the standard baseline-vs-live report.
      exchangeStats = prestage === null
        ? { arrivalMs: timing.arrivalMs, activationMs: timing.prepareMs + timing.activationMs,
            exchangeMs: now() - requestAt }
        : { ...timing, waitMs, leadMs: boundary - requestAt, exchangeMs: now() - boundary };
    }
    const t = now();
    const selection = session.call(session.generation, 'view', 'select', i);
    check(selection === (Math.floor(i / 30) + session.generation - 1) % 4, 'selection');
    const before = target.label();
    records += target.draw(i, selection, timer);
    work.push(now() - t);
    if (rate) late.push(now() - due);
    if (offer) {
      const after = target.label();
      check(session.generation === old + 1 && (mode === 'gpu' || before !== after), 'update not applied');
      events.push({tick:i, selection, before, after, ...exchangeStats});
    }
  }
  if (target.gl) target.gl.readPixels(0,0,1,1,target.gl.RGBA,target.gl.UNSIGNED_BYTE,new Uint8Array(4));
  else void document.body.offsetHeight;
  const elapsed = now() - start;
  active = false;
  await checked(confirmation);
  const receiptDrainMs = now() - start - elapsed;
  const gpu = timer && await timer.finish();
  check(session.generation === (live ? 5 : 1) && session.call(session.generation,'view','calls') === 256, 'migration');
  target.verify();
  // Compare the same tick with and without the changed selection after timing.
  const proof = [];
  for (const e of events) {
    target.draw(e.tick, (e.selection + 3) % 4);
    const before = target.fingerprint();
    target.draw(e.tick, e.selection);
    const after = target.fingerprint();
    check(before !== after, 'unchanged projection');
    proof.push([before, after]);
  }
  if (socket) socket.close();
  // Keep the proof frame available to the screenshot runner.
  await raf();
  target.destroy();
  return {scene, mode, rate, live, ...(remote ? {remote, primeMs, startupMs: start - openedAt, receiptDrainMs} : {}), ...(prestage === null ? {} : {prestage}), width: innerWidth, height: innerHeight, renderer: target.renderer,
    elapsed, updatesPerSecond: 256000 / elapsed, records, events, proof,
    workMs: stats(work), gpuMs: stats(gpu?.samples || []), invalid: gpu?.invalid, rAFMs: stats(rAF),
    overBudget: rate && late.filter(t => t > 1000/rate).length, lateMs: stats(late),
    raw: {work, gpu:gpu?.samples, rAF, late}};
}
