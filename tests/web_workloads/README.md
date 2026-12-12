# Three-tier web workloads

Market tape rebuilds the linked price, volume, instrument and crosshair interactions found in [TradingView Supercharts](https://www.tradingview.com/features/). Transit atlas takes [Mapbox's hover interaction](https://docs.mapbox.com/mapbox-gl-js/example/hover-styles/) into an animated transit network with route selection, nearest stops and arrival times. Both use original procedural scenes, synthetic data and local assets. They cover these interactions only. They do not load the reference websites, map tiles or third-party scripts.

## Reproduce

Use Zig 0.17.1 and Node 22 or later. From the repository root on a build runner, run

```sh
zig build web-workloads -Dsluice=false -Doptimize=ReleaseFast
zig test src/web_workloads.zig --test-filter standalone
node tests/web_workloads/replay.mjs
```

The last command needs no browser. It repeats two 240-frame sequences with intervening scene changes and compares the exact SSR, patch and instance bytes. CI runs this check. The benchmark has its own Wasm binary and export list.

On a GPU runner with Chrome installed, use a scratch checkout and the same Wasm file. Install Playwright Core in a parent directory or in the scratch checkout.

```sh
npm install --no-save --package-lock=false --ignore-scripts playwright-core@1.56.1
FRAMES=0 node tests/web_workloads/run.mjs
node tests/web_workloads/run.mjs
```

The first browser run skips timed loops. The second uses 120 samples per mode. Set `RESULTS` to keep runs separate. The default is `zig-out/web-results`. Each run writes CSS-resolution screenshots and a summary with the actual backing dimensions, browser, renderer and Wasm SHA-256. Timed runs also save raw samples. Compare identical scenes, viewport, DPR, browser, machine and frame counts. The default matrix is 390×844 @3, 1024×768 @2, 1920×1080 @1 and 3840×2160 @1.

## What passes

1. Node runs the Wasm Etch serializer before navigation. Chrome receives semantic HTML through an intercepted origin. The heading and named button must exist before hydration.
2. The production `BurinDomHost` indexes the same nodes and applies binary patches. Keyboard activation must update the selection and preserve focus through promotion.
3. The production `BurinWebGL2Island` draws the instance stream. Pointer and keyboard input must change the scene. The metric must follow the pointer. Suspending to text view and resuming must reproduce the same pixels, selection and readout. Changing selection must redraw. The runner rejects blank output, horizontal overflow, wrong backing dimensions, software renderers and missing timing support.

These are targeted accessibility and visual checks. Screenshot review still matters. GPU hashes are compared within one browser and device only.

## How to read the numbers

Each mode warms up for 20 frames, then replays the same synthetic ticks, selection changes and pointer positions. The DOM control still generates the Zig draw list. The clear control adds a changing WebGL surface without uploading or drawing instances. Mixed measures the full path. Instrumented repeats it with asynchronous WebGL timer queries. Disjoint or zero readings are excluded and counted.

- **FPS** measures requestAnimationFrame cadence in headless Chrome. A frame interval includes scheduling and browser work. It cannot certify physical presentation or input-to-photon latency.
- **CPU submit** measures Wasm frame generation, patching and any WebGL submission. Layout and paint may happen later.
- **GPU time** brackets the island draw, including the clear and upload. It excludes final browser composition. Never invert this number to predict display FPS.
- **Offscreen updates/s** runs five batches of 60 updates, each ending in a blocking pixel read. The browser can coalesce DOM and presentation work. Use this as a throughput diagnostic only.

The matrix emulates viewports on desktop GPUs. It does not measure phone silicon, Safari, network latency, full application behavior or general website compatibility.

## Matched Windows presentation runs

Use the same Wasm, browser, GPU and sample count for both runs. Set
`ONLY_4K=1` to select the 3840 × 2160 @1 viewport and `HEADED=1` for a
windowed browser. These switches default to the full matrix and headless
mode. Use separate output folders. For example, in PowerShell

```powershell
$env:ONLY_4K = "1"
$env:HEADED = "0"
$env:RESULTS = "zig-out/headless"
node tests/web_workloads/run.mjs
$env:HEADED = "1"
$env:RESULTS = "zig-out/headed"
node tests/web_workloads/run.mjs
```

On December 12, 2026, one run per mode on a Windows desktop (Chrome 159.0.8154.58,
ANGLE D3D11, Radeon RX 7600 XT, 120 samples per case) yielded these rates.
The Wasm SHA-256 was `6e7ce92492b391dce9e45e5c6a56b0dceb6c04dc4f286c306694e6573aa2bfc8`.

| Browser | Scene | DOM FPS | Clear FPS | Mixed FPS | Instrumented GPU p95 ms |
| --- | --- | ---: | ---: | ---: | ---: |
| Headless | Market | 60.00 | 28.13 | 28.46 | 0.98 |
| Headless | Transit | 60.00 | 21.69 | 20.46 | 3.37 |
| Headed | Market | 60.00 | 31.44 | 31.04 | 0.98 |
| Headed | Transit | 60.01 | 31.72 | 28.46 | 3.37 |

The 4K slowdown remains with a changing clear alone in both modes. Investigate
canvas composition and scheduling before optimizing scene code. These are
browser callback rates. The GPU timer covers the instrumented draw only.
One pair of runs cannot establish a stable advantage for either browser mode.
