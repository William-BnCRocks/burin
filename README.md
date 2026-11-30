# Burin

**Burin** is a Zig UI framework built for **agent-first, high-speed UI testing and iteration**.

Instead of spinning up a browser or GPU to test an interface, Burin runs the entire UI, layout, and software rasterizer headlessly on the CPU — so you and your agents can run thousands of deterministic UI checks per second, inspect the live UI tree, catch layout/contrast bugs automatically, and replay any session frame-by-frame.

Live browser demo: **[william-bncrocks.github.io/burin](https://william-bncrocks.github.io/burin/)**

## Why Burin

- **Agent-First UI Testing on CPU**: Run full headless UI loops on the CPU at thousands of steps per second with zero heap allocations, automatic contrast/overlap/clipping verification, and deterministic frame hashing.
- **Deterministic Wire Replay**: Every command is a fixed 128-byte wire frame. Record any session and replay it with 0-pixel-diff parity.
- **Fast Native & WebAssembly Targets**: Direct TrueType Bezier text rendering, 120Hz spring animations, a C/C++ API (`include/burin.h` + `libburin.a`), and a standalone `wasm32` build.

## Screenshots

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

# Verify wire record/replay 0-pixel-diff parity
zig build replay

# Build the standalone WASM32 module
zig build wasm
```
