# Burin

**Burin** is a Zig UI framework and window compositor (**Etch**) built for **agent-first, high-speed UI testing and iteration**.

Instead of spinning up a browser or GPU to test an interface, Burin runs the entire UI, layout, and software rasterizer headlessly on the CPU, so you and your agents can run thousands of deterministic UI checks per second, inspect and control widgets directly, catch layout/contrast bugs automatically, and replay any session frame-by-frame.

**[Browse demos and runnable examples](examples/README.md)** · [Live four-view demo](https://william-bncrocks.github.io/burin/) · [Etch viewers and input](examples/README.md#etch-compositor-and-transport) · [Preview one UI at different sizes](examples/README.md#browser-previews)

Try the [Zig authoring lab](examples/authoring/README.md) to compare poster designs, replay a layout failure, or get a tested example from the CLI.

Use [native HTML forms](examples/native_forms.md) to render a labeled POST form from Zig and submit Draft or Send with JavaScript disabled.
Try [interactive option cards](examples/native_forms.md#offer-choices-in-a-discussion) for one-click replies, keyboard selection and optional partial HTML updates.

[Create and style controls once in Zig](examples/navigation.md) for native HTML, Win32, GTK, AppKit, UIKit and Android. Copy the [field journal template](examples/templates/workspace.md), or try the [mail reader](examples/navigation.zig) and [departure board](examples/departures.zig). Browser navigation runs locally in Wasm with static HTML fallback.

Try the [offline task list](examples/tasks.md) to add, reorder, filter and restore rows from one Zig model. The same application runs in browser Wasm, native controls and custom drawing.

## Why Burin

- **Agent-First UI Testing on CPU**: Run full headless UI loops on the CPU at thousands of steps per second with zero heap allocations. Agents query the live element tree, trigger controls directly (no brittle pixel clicking), and verify contrast, overlap, density, and clipping automatically.
- **Time-Travel Replay**: Every command is a fixed 128-byte wire frame. Record any session, rewind to any step, and reproduce bugs with bit-exact state hashes.
- **Window Compositor & App Embedding (Etch)**: Manage multiple native surfaces with focus, z-order, and tiling, or embed external apps (like Electron or WebViews) via shared textures and surface-local input forwarding, with remote TCP and WebSocket streaming powered by [Sluice](https://github.com/William-BnCRocks/sluice).
- **Fast Native & WebAssembly Targets**: Direct TrueType Bezier text rendering, 120Hz spring animations, a C/C++ API (`include/burin.h` + `libburin.a`), and a reusable `wasm_bridge` exporting compact 128-byte `Instance[]` command buffers for WebGL2/WebGPU (with straight-alpha RGBA fragment output blended into a premultiplied WebGL2 canvas on `BurinWebGL2Island`, or `{ premultipliedFragmentOutput: true }` for custom premultiplied `fragmentGlsl` shaders).

Try the [three-tier web benchmarks](tests/web_workloads/README.md) to replay a market chart and a transit map across semantic HTML, live DOM updates and WebGL2.

## Screenshots

### Etch Compositor & Time-Travel Inspector
![Etch Compositor](demo/etch_lab.svg)

### Atelier: Direct TrueType Bezier Text
![Atelier Typography](demo/atelier.svg)

### Apex: High-Density Telemetry & Order Book
![Apex Telemetry](demo/apex.svg)

## Script-free HTML studies

Run `zig build site-studies -Dsluice=false -Doptimize=ReleaseFast` and open
`zig-out/web/studies/index.html` to compare the desktop and phone views of
Earth, Stripe and Can I use. The [study notes](tests/site_studies.md)
describe the source views, supported interactions and frame measurements.

## Adding Burin to Your Zig Project (`build.zig.zon`)

Requires Zig `0.17.1+`. Fetch Burin into your `build.zig.zon`:

```bash
zig fetch --save=burin git+https://github.com/William-BnCRocks/burin#main
```

Then import the `"burin"` Zig module (or link the `"burin"` C-ABI static library artifact) in your `build.zig`:

```zig
const burin_dep = b.dependency("burin", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("burin", burin_dep.module("burin"));

// Optional: link C-ABI static library (libburin.a) for C/ObjC/Win32 hosts
// exe.root_module.linkLibrary(burin_dep.artifact("burin"));
```

## Zig Quickstart (`GlyphAtlas` + `kit.DrawBuilder` + `cpu_raster` + `ui_verifier`)

```zig
const std = @import("std");
const burin = @import("burin");

pub fn main() !void {
    const gpa = std.heap.page_allocator;

    // 1. Initialize the static-capacity TrueType/UTF-8 glyph shelf atlas.
    const ga = try gpa.create(burin.atlas.GlyphAtlas);
    defer gpa.destroy(ga);
    ga.initInPlace();
    // Optionally load a system font from a caller-owned .ttf slice.
    // try ga.loadTtfSlice(.regular, ttf_bytes);

    // Optionally prepare a known style before the first frame.
    _ = try ga.prewarm(.{ .px_height = 12 }, .{
        .printable_ascii = true,
        .codepoints = &.{ '·', '—', '…' },
    });

    // 2. Build a frame of 128-byte Instance draw records with DrawBuilder.
    var instances: [256]burin.instance.Instance = @splat(.{});
    const dark = burin.theme.resolve(true);
    var ui = burin.kit.DrawBuilder.init(&instances, dark, ga);

    try ui.card(24, 24, 360, 160, 12, false);
    try ui.badge(40, 40, "READY", dark.success);
    try ui.textBox(40, 76, 320, 24, "Deterministic CPU/GPU UI Kernel", 16, dark.text_primary, .ellipsis, 0.0);
    try ui.button(40, 124, 120, 34, "Launch", 14, dark.accent, dark.border, dark.bg, 8.0, 101);

    // 3. Hit-test pointer coordinates directly against the emitted Instance[] list.
    const clicked_id = burin.hit_test.hitTestWidgetId(ui.slice(), 80.0, 140.0);
    std.debug.assert(clicked_id == 101);

    // 4. Verify WCAG 2.1 contrast, border/text overlaps, and non-vacuous content density.
    const report = burin.ui_verifier.verifyInstancesWithPolicy(
        ui.slice(),
        640.0,
        360.0,
        dark.bg,
        4.5,
        .{ .min_glyphs = 4, .max_empty_area_ratio = 0.95, .min_cursor_regions = 1, .cursor_count = ui.cursor_count },
    );
    if (!report.ok()) {
        var diag_buf: [2048]u8 = undefined;
        var w = std.Io.Writer.fixed(&diag_buf);
        try report.writeSummaryText(&w);
        std.debug.print("{s}\n", .{w.buffered()});
        return error.UiVerificationFailed;
    }

    // 5. Rasterize headlessly on the CPU (RGBA8 or Win32 premultiplied BGRA8).
    const pixels = try gpa.alloc(u8, 640 * 360 * 4);
    defer gpa.free(pixels);
    var fb = burin.cpu_raster.Framebuffer.init(640, 360, pixels);
    burin.cpu_raster.rasterizeWithAtlas(&fb, ui.slice(), dark.bg, ga, null);
    // For Win32 StretchDIBits, convert in-place: fb.toBgraPremulInPlace();
}
```

### Updating a retained overlay

Use `ga.prewarm` after choosing a font and scale. It returns the number of added
entries. A failed batch leaves the atlas unchanged. Other text still loads on demand.

For a retained CPU surface, keep `burin.cpu_raster.DamageRenderer` and its
history alive across frames. Its `draw` method returns the pixel rectangles to
upload. Call `invalidate()` if another writer touches the surface.

For a retained **tiled** surface, keep the grid, tracker and pixels across
frames. Use a separate grid and history for each retained pixel buffer.
The grid follows framebuffer resizes. Diff the draw lists using
the logical dimensions of your scene. After diffing, call
`tracker.markFull(width, height)` on the first frame, when replacing the pixel
buffer or when changing the background. Use logical units for both dimensions.

```zig
var slots: [16]burin.cpu_raster.PixelRect = undefined;
const drawn = try burin.cpu_raster.rasterizeTiledDamageAndUploads(
    &fb, ui.slice(), dark.bg, ga, null, null, &grid, &tracker, &slots,
);
for (drawn.rects) |r| {
    try uploadRegion(r.x0, r.y0, r.x1 - r.x0, r.y1 - r.y0);
}
```

`drawn.tiles` counts the rasterized tiles. The returned rectangles borrow
`slots` and include changes detected by the grid, even if the draw list stayed
the same. `uploadRegion` is your texture upload function. The upper edges are
exclusive. An empty result skips the upload. Extra rectangles merge into the
last slot, so a smaller buffer can increase the area copied.

If you already track every change in your own renderer, convert the tracker's
logical damage to physical pixels directly. This only covers declared damage.
`tracker.diffInstances` compares draw lists only. If an atlas can change
between frames, diff with `tracker.diffInstancesWithAtlases` and pass each
atlas `generation`, or add the changed area yourself. The generation check
cannot see an atlas replaced by one that reuses the same generation. In that
case mark the frame dirty or use the tiled upload helper above, which also
checks atlas identity.

```zig
var slots: [16]burin.cpu_raster.PixelRect = undefined;
const rects = try burin.cpu_raster.damagePixelRects(
    &tracker, fb.width, fb.height, fb.scale_factor, &slots,
);
for (rects) |r| {
    try uploadRegion(r.x0, r.y0, r.x1 - r.x0, r.y1 - r.y0);
}
```

To check a transparent opening, compare the rendered RGBA8 pixels
against a separate frame without the overlay using
`burin.ui_verifier.firstCutoutChange`. Use `burin.screen_test.verify` to
check that the intended actions receive input at their centers.

To check an animation, record each frame as a slice of `burin.ui_verifier.MotionNode`
and pass the frames to `burin.ui_verifier.verifyNodeMotion`. It follows every `node_id`
and reports the frame, node and box of each pop, jump, snap, jiggle and cut fade.
Declare a deliberate scene change by the index of its first frame:

```zig
var findings: [32]burin.ui_verifier.NodeMotionFinding = undefined;
const report = try burin.ui_verifier.verifyNodeMotion(&frames, &.{scene_two}, .{}, &findings);
if (!report.ok()) return error.MotionDefect;
```

### Core `Instance` Struct Layout (`burin.instance.Instance`, 128 bytes)

| Field | Type | Description |
| :--- | :--- | :--- |
| `rect` | `[4]f32` | `[x, y, width, height]` in logical pixels (`[x0, y0, x1, y1]` for `.segment`, `[cx, cy, radius, thickness]` for `.arc`). |
| `radii` | `[4]f32` | Corner radii `[tl, tr, br, bl]` for `.rect`/`.backdrop_blur`, or atlas UV box `[u0, v0, u1, v1]` for `.glyph`. |
| `fill_rgba` | `[4]f32` | Straight RGBA fill color in `[0.0, 1.0]`. |
| `border_rgba` | `[4]f32` | Border stroke color (or secondary gradient stop when `FLAG_GRADIENT` is set). |
| `shadow_rgba` | `[4]f32` | Drop-shadow / glow RGBA color. |
| `clip_rect` | `[4]f32` | Scissor clip box `[x, y, w, h]` active when `FLAG_CLIP_ENABLED` is set in `flags`. |
| `border_width` | `f32` | Border thickness in pixels (or line width for `.segment`). |
| `shadow_blur` | `f32` | Drop-shadow blur radius in pixels (or frosted-glass box-blur radius for `.backdrop_blur` / glow spread for `.segment` and `.glow`). |
| `shadow_offset_x` | `f32` | Drop-shadow horizontal offset in pixels (or gradient angle in radians when `FLAG_GRADIENT` is set). |
| `shadow_offset_y` | `f32` | Drop-shadow vertical offset in pixels (should be `0.0` when `FLAG_SPECULAR_RIM` is set on `.backdrop_blur` glass surfaces). |
| `kind` | `u32` | `@intFromEnum(instance.Kind)` (`rect`, `glyph`, `backdrop_blur`, `glow`, `segment`, `arc`). |
| `flags` | `u32` | Bitmask of `FLAG_CLIP_ENABLED`, `FLAG_GRADIENT`, `FLAG_SPECULAR_RIM` (`FLAG_ADDITIVE` is reserved/ignored by single-pass source-over rendering). |
| `node_id` | `u32` | Widget/node identifier returned by `hit_test.hitTestInstances` / `hitTestWidgetId`. |
| `z_order` | `u32` | Monotonic painter's-order index assigned automatically by `DrawBuilder.push`. |

## Mesh scenes (`burin_mesh`)

`burin_mesh` draws a lit, shadowed, fogged 3D scene under the 2D draw list. It is a separate module that imports only `std` and allocates nothing. The core `burin` module never imports it.

```zig
exe.root_module.addImport("burin_mesh", burin_dep.module("burin_mesh"));
```

A v0 packet is a 112-byte `View`, then 80-byte `Object` records, then 128-byte overlay instances. It is little-endian and has no header, so the reader supplies the object count. Compile-time checks pin every size and field offset.

| Part | Purpose |
| :--- | :--- |
| `packet` | Record layouts, fixed-capacity object lists, reading, writing and hashing. |
| `draw` | Groups objects into instanced draws and computes the shader uniforms. |
| `raster` | CPU reference renderer, and the silhouette and depth comparison. |
| `shader` | HLSL, GLSL 330 and GLSL ES 300 source. `shaders/mesh` holds the same text as files. |
| `host` | The table a graphics host reads. `hosts/web/burin_mesh.mjs` is the WebGL2 host. |

```sh
zig build test-mesh                # Unit tests, core isolation and freestanding builds
zig build mesh-shaders -- --sync   # Rewrite shaders/mesh after changing src/mesh/shader.zig
zig build mesh-parity              # Compare WebGL2 with the CPU reference in headless Chrome
```

Version 0 has no skinning, textures or materials beyond vertex color and tint.

## Check a screen across display sizes

```sh
zig build test-screens -Doptimize=ReleaseFast -- --out snapshots
zig build test-screens -Doptimize=ReleaseFast -- --case 311 --out replay
zig build test-screens -Doptimize=ReleaseFast -- --profile 13 --out reference
zig build test-screens -Doptimize=ReleaseFast -- --size 360x780 --layout stacked_only --out narrow
```

Open `snapshots/index.html` to inspect the original PNGs. Use a new directory for each export. Omit `--out` to run the checks without writing files. A failure reports its replay flags. With `--out`, a failing sweep case writes a report and a frame when drawable. A pixel mismatch exports expected, actual and highlighted images with the changed area and first affected action in the console.

The [composer](examples/responsive_composer.zig) defaults to `prefer_inline`. It tries an inline row and then a stack. The [example application](examples/screen_cases.zig) explicitly requests compact spacing when neither fits above a keyboard. Pin a custom 1× viewport with `--size` and `--layout inline_only`, `stacked_only` or `compact_only`. A pinned layout returns `NoLayoutSpace` if it cannot fit. The example uses bundled fonts and printable ASCII labels.

The [width sweep](examples/screen_sweep.zig) compares each choice with the first valid pinned layout, replays it, and finds both sides of each transition. Cases 0–4967 cover widths 280–900 dp at height 760. Cases 4968–6263 vary height, keyboard, display scale, text size and label. The gallery also renders phones, folds, split windows, desktops and 4K. Five small [reference PNGs](examples/screens) are checked pixel by pixel even without export. To review a deliberate change, export its single `--profile`, compare the images and replace only the corresponding reference with `screen-0.png` after review.

For an existing UI, pass viewport profiles to `burin.ui_explorer.WidthSweep.init`. Call `burin.screen_test.verify` with the viewport, draw list, background and published actions. Use `burin.screen_test.compare` for a rendered RGBA8 framebuffer and a same-size reference. Both checks accept caller-owned buffers. The [fixed toolbar](examples/fixed_toolbar.zig) tests unchanged geometry across 1,162 viewports without any responsive policy.

## CLI Commands

```bash
# Run all unit, C-ABI, parity, and simulation tests + Win32 C11 host check
zig build audit -j2 --summary all

# Run Sinebar verification oracles, contracts, and adversarial trace replay (Debug/ReleaseSafe/ReleaseFast)
zig build audit-sinebar -Denable-audit=true -Dsluice=false --summary all

# Build only the C-ABI static library (zig-out/lib/libburin.a)
zig build lib

# Build the standalone WASM32 module (zig-out/bin/burin.wasm)
zig build wasm

# Run the Etch compositor & time-travel replay demo
zig build etch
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

### Pinning Burin and Sluice Together (`Zig 0.17.1`)

To pin both Burin and Sluice in a downstream application's `build.zig.zon`, generate both hashes with `zig fetch --save`:

```bash
zig fetch --save "git+https://github.com/William-BnCRocks/burin#<burin-commit-or-tag>"
zig fetch --save "https://github.com/William-BnCRocks/sluice/archive/refs/tags/v0.4.0.tar.gz"
```

Wire both dependencies in `build.zig` using Sluice's `.profile = .core` profile:

```zig
const burin_dep = b.dependency("burin", .{
    .target = target,
    .optimize = optimize,
    .sluice = true,
});
const sluice_dep = b.dependency("sluice", .{
    .target = target,
    .optimize = optimize,
    .profile = .core,
});

root_mod.addImport("burin", burin_dep.module("burin"));
root_mod.addImport("core_io", sluice_dep.module("core_io"));
root_mod.addImport("realtime", sluice_dep.module("realtime"));
```

See `examples/burin_sluice_smoke/` for a self-contained downstream consumer verified from an empty package cache on both Linux and Windows in CI.
