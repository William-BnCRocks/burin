# Burin

**Burin** is a Zig UI framework and window compositor (**Etch**) built for **agent-first, high-speed UI testing and iteration**.

Instead of spinning up a browser or GPU to test an interface, Burin runs the entire UI, layout, and software rasterizer headlessly on the CPU — so you and your agents can run thousands of deterministic UI checks per second, inspect and control widgets directly, catch layout/contrast bugs automatically, and replay any session frame-by-frame.

Live browser demo: **[william-bncrocks.github.io/burin](https://william-bncrocks.github.io/burin/)**

## Why Burin

- **Agent-First UI Testing on CPU**: Run full headless UI loops on the CPU at thousands of steps per second with zero heap allocations. Agents query the live element tree, trigger controls directly (no brittle pixel clicking), and verify contrast, overlap, and clipping automatically.
- **Time-Travel Replay**: Every command is a fixed 128-byte wire frame. Record any session, rewind to any step, and reproduce bugs with bit-exact state hashes.
- **Window Compositor & App Embedding (Etch)**: Manage multiple native surfaces with focus, z-order, and tiling — or embed external apps (like Electron or WebViews) via shared textures and surface-local input forwarding, with remote TCP and WebSocket streaming powered by [Sluice](https://github.com/William-BnCRocks/sluice).
- **Fast Native & WebAssembly Targets**: Direct TrueType Bezier text rendering, 120Hz spring animations, a C/C++ API (`include/burin.h` + `libburin.a`), and a standalone `wasm32` build.

## Screenshots

### Etch Compositor & Time-Travel Inspector
![Etch Compositor](demo/etch_lab.svg)

### Atelier — Direct TrueType Bezier Text
![Atelier Typography](demo/atelier.svg)

### Apex — High-Density Telemetry & Order Book
![Apex Telemetry](demo/apex.svg)

## Quick Start

Under active development. Requires Zig `0.17.1+`.

```bash
# Run all unit, C-ABI, parity, and simulation tests
zig build test --summary all

# Build all libraries and examples
zig build

# Run the Etch compositor & time-travel replay demo
zig build etch

# Verify wire record/replay 0-pixel-diff parity
zig build replay

# Build the standalone WASM32 module
zig build wasm
```

### C / C++ Usage

Link `zig-out/lib/libburin.a` and include `include/burin.h`:

```c
#include "burin.h"

EtchHandle *comp = burin_etch_create(1280, 720);
uint64_t hash = burin_etch_state_hash(comp);
uint8_t json[4096];
uint32_t len = burin_etch_semantic_json(comp, json, sizeof(json));
burin_etch_destroy(comp);
```
