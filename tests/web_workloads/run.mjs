import { chromium } from 'playwright-core';
import { readFile, writeFile, mkdir } from 'node:fs/promises';
import { createHash } from 'node:crypto';
import assert from 'node:assert/strict';
import { performance } from 'node:perf_hooks';

const file = name => readFile(new URL(name, import.meta.url));
const wasm = await file('../../zig-out/bin/web_workloads.wasm');
const { instance: { exports: api } } = await WebAssembly.instantiate(wasm);
const assets = new Map([
  ['/workload.wasm', ['application/wasm', wasm]],
  ['/burin_dom.mjs', ['text/javascript', await file('../../hosts/web/burin_dom.mjs')]],
  ['/client.mjs', ['text/javascript', await file('client.mjs')]],
  ['/screen.css', ['text/css', await file('screen.css')]]
]);
const out = process.env.RESULTS || 'zig-out/web-results';
await mkdir(out, { recursive: true });
const frames = Number(process.env.FRAMES ?? 120);
assert(Number.isInteger(frames) && frames >= 0 && frames <= 3600);
const headed = process.env.HEADED === '1';
const matrix = process.env.ONLY_4K === '1' ? [[3840, 2160, 1]] : [
  [390, 844, 3], [1024, 768, 2], [1920, 1080, 1], [3840, 2160, 1]
];
const scenes = ['market', 'transit'];
const results = { headed, frames, sha256: createHash('sha256').update(wasm).digest('hex'), cases: [] };

function ssr(scene) {
  assert.equal(api.init(scene), 1);
  const fragment = new TextDecoder('utf-8', { fatal: true }).decode(
    new Uint8Array(api.memory.buffer, api.html_ptr(), api.html_len()));
  return `<!doctype html><html lang="en"><meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <title>Burin / ${scenes[scene]}</title><link rel="stylesheet" href="/screen.css">
    <header><b>BURIN / ${scene ? 'NETWORK' : 'MARKETS'}</b><small id="tier">Snapshot</small></header>
    <main id="surface" data-scene="${scene}">${fragment}</main>
    <footer><span>Move the pointer or use the arrow keys to inspect</span>
    <small>Simulated data · ${scene ? 'City transit' : 'Intraday'}</small></footer></html>`;
}

function stats(values) {
  const sorted = [...values].sort((a,b) => a-b);
  const at = p => sorted[Math.ceil(p * sorted.length) - 1];
  return { n: sorted.length, p50: at(.5), p95: at(.95), p99: at(.99) };
}

function summarize({ cpu, intervals, applied, count, timing }) {
  return { fps: 1000 * intervals.length / intervals.reduce((a,b) => a+b, 0),
    intervalsMs: stats(intervals), cpuSubmitMs: stats(cpu), patches: applied, instances: count,
    gpuMs: timing && stats(timing.samples), invalid: timing?.invalid };
}

async function exercise(browser, scene, [width, height, dpr]) {
  const key = `${scenes[scene]}-${width}x${height}@${dpr}`;
  const page = await browser.newPage({ viewport: { width, height }, deviceScaleFactor: dpr });
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  page.setDefaultTimeout(6000);
  const doc = ssr(scene);
  await page.route('**/*', route => {
    const url = new URL(route.request().url());
    const resource = url.pathname === '/' ? ['text/html; charset=utf-8', doc] : assets.get(url.pathname);
    if (url.origin !== 'https://burin.invalid' || !resource) return route.abort();
    return route.fulfill({ contentType: resource[0], body: resource[1] });
  });
  await page.goto('https://burin.invalid/');
  const button = page.getByRole('button', { name: scene ? 'Next line' : 'Next instrument' });
  const name = page.locator('[data-node-id="3"]');
  const canvas = page.locator('canvas');
  assert.equal(await page.getByRole('heading', { name: scene ? 'Transit atlas' : 'Market tape' }).count(), 1);
  assert.equal(await button.count(), 1);
  const initial = await name.textContent();
  await button.focus();
  await page.addScriptTag({ type: 'module', url: '/client.mjs' });
  await page.waitForFunction(() => window.workload !== undefined).catch(e => { throw Error(errors.join() || e.message); });
  const focus = () => button.evaluate(el => el === document.activeElement);
  assert(await focus());
  await page.keyboard.press('Enter');
  const selected = await name.textContent();
  assert.notEqual(initial, selected);
  const switchTier = enabled => page.evaluate(async enabled => {
    workload.compose(enabled);
    await workload.nextFrame();
    await workload.nextFrame();
  }, enabled);
  await switchTier(true);
  assert(await focus());
  assert.equal(await name.textContent(), selected);
  const renderer = await page.evaluate(() => workload.device());
  assert(renderer && !/swiftshader|llvmpipe|software|basic render/i.test(renderer), renderer);
  const capture = () => page.evaluate(() => workload.snapshot());
  const before = await capture();
  const box = await canvas.boundingBox();
  assert(box && box.width > 0 && box.height > 0);
  assert.deepEqual(before.size, [Math.round(box.width*dpr), Math.round(box.height*dpr)]);
  assert(await page.evaluate(() => document.documentElement.scrollWidth <= innerWidth), key);
  await page.mouse.move(box.x + box.width * .25, box.y + box.height * .7);
  const pointer = await capture();
  assert.notEqual(pointer.hash, before.hash);
  assert.notEqual(pointer.value, before.value);
  await canvas.focus();
  await page.keyboard.press('ArrowRight');
  const moved = await capture();
  assert.notEqual(moved.hash, pointer.hash);
  await button.focus();
  await switchTier(false);
  assert(await focus());
  assert(await canvas.isHidden());
  await switchTier(true);
  assert.deepEqual(await capture(), moved);
  await button.click();
  const changed = await capture();
  assert.notEqual(changed.name, moved.name);
  assert.notEqual(changed.hash, moved.hash);
  await page.screenshot({ path: out + '/' + key + '.png', scale: 'css' });
  const row = { key, renderer, ...changed };
  if (frames) {
    for (const mode of ['dom', 'clear', 'mixed', 'instrumented']) {
      const samples = await page.evaluate(([n, mode]) => workload.measure(n, mode), [frames, mode]);
      row[mode] = summarize(samples);
      await writeFile(out + '/' + key + '-' + mode + '.json', JSON.stringify(samples));
    }
    for (const mode of ['dom', 'clear', 'instrumented']) {
      assert.equal(row[mode].patches, row.mixed.patches);
      assert.equal(row[mode].instances, row.mixed.instances);
    }
    row.offscreenUpdatesPerSecond = await page.evaluate(() => workload.throughput());
  }
  assert.deepEqual(errors, []);
  await page.close();
  console.log(key, frames ? [row.mixed.fps, row.instrumented.gpuMs.p95] : 'passed');
  return row;
}

const browser = await chromium.launch({ channel: 'chrome', headless: !headed, args: ['--enable-gpu'] });
try {
  results.browser = browser.version();
  const start = performance.now();
  for (const scene of scenes.keys()) {
    for (const viewport of matrix) results.cases.push(await exercise(browser, scene, viewport));
  }
  results.elapsedMs = performance.now() - start;
  await writeFile(out + '/summary.json', JSON.stringify(results, null, 2));
  console.log('Elapsed ms', results.elapsedMs);
} finally {
  await browser.close();
}
