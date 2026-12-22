// Compares WebGL2 with the CPU mesh reference in headless Chrome.
//
//   node mesh_parity.mjs <module.wasm> <burin_mesh.mjs> [image directory]
//
// The module exports parityInit() -> scene count, parityTable(), parityNamePtr/Len(i),
// parityWidth/Height(), parityScene(i, shadowSize) -> object count or 0,
// parityDepth() -> f32 buffer to fill, parityCompare() -> raster.Comparison and
// parityPasses(). Set CHROME to pick a browser and CHROME_ARGS to add flags.
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { existsSync } from 'node:fs';
import { mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const [wasmPath, hostPath, imageDir] = process.argv.slice(2);
const timeoutMs = 90_000;

const page = `<!doctype html><meta charset="utf-8"><title>Mesh parity</title><canvas></canvas><script type="module">
import { createMeshHost } from './burin_mesh.mjs';
const shadowSize = 2048;
async function run() {
  const imports = new Proxy({}, { get: () => new Proxy({}, { get: () => () => 0 }) });
  const module = await WebAssembly.compileStreaming(fetch('./module.wasm'));
  const zig = (await WebAssembly.instantiate(module, imports)).exports;
  const count = zig.parityInit(), width = zig.parityWidth(), height = zig.parityHeight();
  const canvas = Object.assign(document.querySelector('canvas'), { width, height });
  const gl = canvas.getContext('webgl2', { antialias: false, preserveDrawingBuffer: true });
  if (!gl) throw new Error('WebGL2 is unavailable');
  const debug = gl.getExtension('WEBGL_debug_renderer_info');
  const renderer = gl.getParameter(debug ? debug.UNMASKED_RENDERER_WEBGL : gl.RENDERER);
  const host = createMeshHost(gl, zig.memory, zig.parityTable(), { shadowSize });
  const scenes = [], depths = [];
  const compare = depth => {
    new Float32Array(zig.memory.buffer, zig.parityDepth(), width * height).set(depth);
    const at = zig.parityCompare();
    const [reference, candidate, shared] = new Uint32Array(zig.memory.buffer, at, 3);
    const [iou, depthError] = new Float32Array(zig.memory.buffer, at + 12, 2);
    return { reference, candidate, shared, iou, depthError, passes: zig.parityPasses() === 1 };
  };
  for (let i = 0; i < count; i++) {
    const objects = zig.parityScene(i, shadowSize);
    if (!objects) throw new Error('scene ' + i + ' did not build');
    const name = new TextDecoder().decode(new Uint8Array(zig.memory.buffer, zig.parityNamePtr(i), zig.parityNameLen(i)));
    host.draw(width, height);
    const pixels = new Uint8Array(width * height * 4);
    gl.readPixels(0, 0, width, height, gl.RGBA, gl.UNSIGNED_BYTE, pixels);
    const colors = new Set(new Uint32Array(pixels.buffer)).size;
    const depth = host.readDepth();
    const error = gl.getError();
    if (error) throw new Error(name + ' raised WebGL error ' + error);
    // The previous scene's depth must fail, or the thresholds prove nothing.
    const control = depths.length ? compare(depths.at(-1)).passes : false;
    depths.push(depth);
    scenes.push({ name, objects, colors, control, ...compare(depth), image: canvas.toDataURL('image/png') });
  }
  if (count) checkFailedResize(gl, host, width, height, depths.at(-1));
  return { renderer, width, height, scenes };
}
// A resize that cannot be allocated must leave the previous target working.
function checkFailedResize(gl, host, width, height, expected) {
  let failed = false;
  try { host.draw(gl.getParameter(gl.MAX_TEXTURE_SIZE) + 1, height); } catch { failed = true; }
  if (!failed) throw new Error('A resize past MAX_TEXTURE_SIZE did not fail');
  while (gl.getError());
  host.draw(width, height);
  const depth = host.readDepth();
  const error = gl.getError();
  if (error || depth.some((z, i) => z !== expected[i])) throw new Error('A failed resize broke the previous target, WebGL error ' + error);
}
const result = await run().catch(error => ({ error: String(error?.stack ?? error) }));
await fetch('./result', { method: 'POST', body: JSON.stringify(result) });
</script>`;

function findChrome() {
  const { CHROME, PROGRAMFILES, 'ProgramFiles(x86)': PROGRAMFILES_X86, LOCALAPPDATA } = process.env;
  if (CHROME) return CHROME;
  const windows = [PROGRAMFILES, PROGRAMFILES_X86, LOCALAPPDATA].filter(Boolean)
    .map(root => join(root, 'Google/Chrome/Application/chrome.exe'));
  const found = [...windows, '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
    '/usr/bin/google-chrome', '/usr/bin/chromium', '/usr/bin/chromium-browser'].find(existsSync);
  if (!found) throw new Error('Chrome was not found. Set CHROME to its path.');
  return found;
}

async function measure() {
  const files = {
    '/': ['text/html', page],
    '/burin_mesh.mjs': ['text/javascript', await readFile(hostPath)],
    '/module.wasm': ['application/wasm', await readFile(wasmPath)],
  };
  const chrome = findChrome();
  const profile = await mkdtemp(join(tmpdir(), 'mesh-parity-'));
  let browser, timer;
  const server = createServer();
  try {
    return await new Promise((resolve, reject) => {
      server.on('request', async (request, response) => {
        if (request.method === 'POST') {
          const chunks = [];
          for await (const chunk of request) chunks.push(chunk);
          response.end();
          resolve(JSON.parse(Buffer.concat(chunks)));
          return;
        }
        const file = files[request.url];
        response.writeHead(file ? 200 : 404, { 'content-type': file?.[0] ?? 'text/plain' }).end(file?.[1]);
      });
      server.listen(0, '127.0.0.1', () => {
        const extra = process.env.CHROME_ARGS?.split(' ').filter(Boolean) ?? [];
        // Some launch failures throw here instead of raising an error event.
        try {
          browser = spawn(chrome, ['--headless=new', `--user-data-dir=${profile}`, '--no-first-run',
            '--disable-extensions', '--disable-background-networking', '--enable-unsafe-swiftshader', ...extra,
            `http://127.0.0.1:${server.address().port}/`], { stdio: 'ignore' });
        } catch (error) {
          reject(error);
          return;
        }
        browser.on('error', reject);
        browser.on('exit', (code, signal) => reject(new Error(`Chrome exited early with ${signal ?? `code ${code}`}`)));
      });
      timer = setTimeout(() => reject(new Error(`No result after ${timeoutMs / 1000} s`)), timeoutMs);
    });
  } finally {
    clearTimeout(timer);
    server.close();
    server.closeAllConnections();
    // A browser that never started has no pid, and one ended by a signal has no exit code.
    if (browser?.pid && browser.exitCode === null && browser.signalCode === null) {
      const exited = new Promise(resolve => browser.once('exit', resolve));
      browser.kill();
      await exited;
    }
    await rm(profile, { recursive: true, force: true, maxRetries: 20, retryDelay: 100 }).catch(() => {});
  }
}

const result = await measure();
if (result.error) throw new Error(result.error);
console.log(`${result.renderer}, ${result.width}x${result.height}`);
let failed = result.scenes.length === 0;
for (const scene of result.scenes) {
  const ok = scene.passes && !scene.control && scene.colors > 100;
  failed ||= !ok;
  console.log(`${ok ? 'PASS' : 'FAIL'} ${scene.name}: ${scene.objects} objects, silhouette IoU ${scene.iou.toFixed(5)}, ` +
    `median depth error ${(scene.depthError * 100).toFixed(5)}%, ${scene.reference} CPU and ${scene.candidate} GPU pixels, ` +
    `${scene.colors} colors${scene.control ? ', and the previous scene also matched' : ''}`);
  if (imageDir) {
    await mkdir(imageDir, { recursive: true });
    await writeFile(join(imageDir, scene.name.replaceAll(' ', '-') + '.png'), Buffer.from(scene.image.split(',')[1], 'base64'));
  }
}
if (failed) process.exitCode = 1;
