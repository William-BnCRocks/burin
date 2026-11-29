# Burin

Zero-allocation, deterministic Zig GPU UI kernel, fixed-width 128-byte binary command protocol, dual CPU/GPU SDF renderer, and native OS/WebAssembly hosts.

## Flagship Showcases

Every pixel below is rendered headlessly by Burin's own zero-allocation Zig SDF engine, 95-character R8 glyph shelf atlas, two-pass frosted-glass backdrop blur, and 120 Hz analytic spring solver.

### 1. Modular Synthesizer + Lissajous Oscilloscope + Spring FFT + Patch Cables
![Modular Synth Cockpit](demo/synth_cockpit.svg)

### 2. 3D Projected Wireframe Planet + Orbital Satellite Telemetry HUD
![3D Orbital Mission HUD](demo/orbital_mission.svg)

### 3. 2D Spring-Cloth Mesh + Dual Gravity/Vortex Physics Lab
![2D Spring-Cloth Physics Lab](demo/fluid_physics_lab.svg)

### More Interactive Examples

| Showcase | Command | Preview |
| --- | --- | --- |
| Live Browser WASM Playground (8,160-Node Net + UI) | Open `examples/web/index.html` in any browser | [HTML](examples/web/index.html) |
| Unified 57,600-Node Spring-Cloth Net | `zig build spring-net -Doptimize=ReleaseFast` | 114,700 real edges |
| Node Graph + Syntax Studio | `zig build graph -Doptimize=ReleaseFast` | [SVG](demo/node_graph_studio.svg) |
| Docking Split-Pane + Particle Studio | `zig build dock -Doptimize=ReleaseFast` | [SVG](demo/dock_particle_studio.svg) |
| Flamegraph Waterfall + Anchor Popover | `zig build flame -Doptimize=ReleaseFast` | [SVG](demo/flamegraph_popover_studio.svg) |
| Sortable DataGrid + Spring Toasts | `zig build grid -Doptimize=ReleaseFast` | [SVG](demo/datagrid_toast_studio.svg) |
| Code Diff LCS + Spatial Minimap | `zig build diff -Doptimize=ReleaseFast` | [SVG](demo/diff_minimap_studio.svg) |
| TrueType Bezier Font + Drag & Drop | `zig build font -Doptimize=ReleaseFast` | [SVG](demo/vector_font_drag_studio.svg) |
| Telemetry Console (65k Fenwick Rows) | `zig build console -Doptimize=ReleaseFast` | [SVG](demo/telemetry_console.svg) |
| 2D Grid Solver + Command Deck | `zig build deck -Doptimize=ReleaseFast` | [SVG](demo/command_deck.svg) |

## Quick Start

Requires Zig 0.17.1+.

```sh
zig build test --summary all
zig build wasm
zig build bench -Doptimize=ReleaseFast
zig build replay -Doptimize=ReleaseFast
./scripts/render_demos.sh
```
