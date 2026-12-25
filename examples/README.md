# Burin demos and examples

Run these commands from the repository root with Zig 0.17.1. For a named step in the tables, run `zig build <step>`. The [root build file](../build.zig) defines the steps. Add `-j2` to limit parallel jobs. Use `-Dsluice=false` for local-only builds where supported. Leave Sluice enabled for transport checks marked Sluice.

## Find a demo

| I want to see | Start with | Command |
| --- | --- | --- |
| Four synchronized views of one app | [Adversarial Reality Compiler](#live-browser-demo) | [Open the live demo](https://william-bncrocks.github.io/burin/) |
| One live HTML app in three linked Etch viewports | [Etch preview](etch_preview.md) and [swatch fixture](../tests/etch_preview_fixture.zig) | `zig build etch-preview-serve "-Dcomponent-app=tests/etch_preview_fixture.zig" -Dsluice=false` |
| A clickable single-file Wasm preview | [Browser previews](#browser-previews) | `zig build html-preview -Dsluice=false` |
| One document at desktop and mobile widths | [Script-free site studies](../tests/site_studies.md) | `zig build site-studies -Dsluice=false -Doptimize=ReleaseFast` |
| Multiple Etch viewers with independent delivery | [Peer snapshots and replay](../src/etch_fanout.zig) | `zig build test-etch -Dsluice=false` |
| One Zig UI as static HTML, Wasm navigation and native controls | [navigation.md](navigation.md) and [navigation.zig](navigation.zig) | `zig build navigation -Dsluice=false` |
| A command palette, popover and timed notice | [commands.md](commands.md) and [commands.zig](commands.zig) | See the guide |
| Rows, columns and scrolling panes | [tracks.md](tracks.md) and [tracks.zig](tracks.zig) | See the guide |
| HTML forms with no JavaScript | [native_forms.md](native_forms.md) and [native_forms.zig](native_forms.zig) | `zig build native-forms -j2` |
| Responsive layout checked across thousands of screen sizes | [screen_matrix.zig](screen_matrix.zig) | `zig build test-screens` |
| Animated software-rendered showcases | [Rendered showcases](#rendered-showcases) | `zig build console` and others |
| Etch windows, streams and input replies | [Etch](#etch-compositor-and-transport) | `zig build etch` |
| Swapping running behavior without a restart | [wasm_replacement.md](wasm_replacement.md) and [etch_replacement.md](etch_replacement.md) | `zig build test-replacement -Dsluice=false` |
| Posters, layout repair and a searchable example catalogue | [authoring/README.md](authoring/README.md) | `zig build author test-author -Dsluice=false -j2` |
| Using Burin from another package | [consumer_smoke/build.zig](consumer_smoke/build.zig) and [burin_sluice_smoke/build.zig](burin_sluice_smoke/build.zig) | `zig build test` inside either folder |

## Key

| Label | Meaning |
| --- | --- |
| **Run** | Executable or server that runs directly |
| **Render** | Pure CPU raster that writes PNG frames, and usually an SVG, into `../demo/` |
| **Site** | Component app built into static HTML plus a Wasm navigation bundle, or into a native widget library |
| **Fixture** | Library file with no entry point, imported by a runnable demo or test |
| **Host** | Needs a platform toolkit, a device or a GPU outside the default build |

Render steps overwrite tracked captures in `../demo/` and add untracked `frames_*` folders. Review before committing.

## Live browser demo

Open the [Adversarial Reality Compiler](https://william-bncrocks.github.io/burin/) and change a control in any pane. The desktop, high contrast, narrow mobile and stress views update together. Each view checks its own geometry and contrast. The page uses JavaScript to project one instrument state into four DOM and canvas views.

The source lives on [`gh-pages`](https://github.com/William-BnCRocks/burin/tree/gh-pages). Follow the [shared state](https://github.com/William-BnCRocks/burin/blob/1032350f2049cb953f62abd5013ac60520902a30/app.js#L189), [render loop](https://github.com/William-BnCRocks/burin/blob/1032350f2049cb953f62abd5013ac60520902a30/app.js#L1033), [verification](https://github.com/William-BnCRocks/burin/blob/1032350f2049cb953f62abd5013ac60520902a30/app.js#L1489) and [pointer mirroring](https://github.com/William-BnCRocks/burin/blob/1032350f2049cb953f62abd5013ac60520902a30/app.js#L1622). For multiplayer delivery, use [Etch fanout](#etch-compositor-and-transport). The Pages demo shares its state inside one browser tab.

## Browser previews

| Goal | Entry point | What to inspect |
| --- | --- | --- |
| Click through a self-contained file | `zig build html-preview -Dsluice=false` | Open `zig-out/web/burin-preview.html`. [The generator](../scripts/html_preview_gen.zig) embeds [the Wasm entry point](../src/wasm_preview_api.zig) running [DemoController](../src/web_preview.zig). |
| Check a typed component app | [preview.md](preview.md) | `verify-wasm` compares generated routes. `preview-bundle` packages them. `preview-screenshots` captures a static image of each route at each requested width. |
| Compare one document at two widths | [Site studies](../tests/site_studies.md) | Open `zig-out/web/studies/index.html` after the build above. Each study appears at 1440×960 and 390×844. Try Earth's layers, Stripe's menus or the Can I use browser matrix. |
| Check a breakpoint against reference pixels | [Screen checks](#responsive-screen-checks) | Export a deterministic gallery, then replay a specific profile. |

## Component apps

Each file exports one `pub const app: ui.App`. Pass it with `"-Dcomponent-app=examples/<file>.zig"` to `navigation`, `verify-wasm`, `preview-bundle`, `preview-screenshots` or `components`. [preview.md](preview.md) covers portable folders, ZIP bundles and screenshots.

| Source | Label | What it shows |
| --- | --- | --- |
| [templates/workspace.zig](templates/workspace.zig) | Site | [Copy and rearrange a field journal](templates/workspace.md). Page links above, beside, below or omitted |
| [navigation.zig](navigation.zig) | Site | Postmark mail reader and compose form. The default app |
| [departures.zig](departures.zig) | Site | Departure board with its own colors, type scale and rows |
| [commands.zig](commands.zig) | Site | Command palette, details popover and notice |
| [tracks.zig](tracks.zig) | Site | Fixed rail, constrained queue and scrolling proof pane |
| [visibility.zig](visibility.zig) | Site | [Show or hide groups by width](#viewport-visibility) while keeping one form and its edits |
| [slides.zig](slides.zig) | Site | [Pocket atlas](slides.md) with script-free flag layers, captions and keyboard controls |

Native widget smoke tests for these apps live in [AndroidNavigationSmoke.java](../tests/AndroidNavigationSmoke.java), [AndroidCommandsSmoke.java](../tests/AndroidCommandsSmoke.java) and [AndroidTracksSmoke.java](../tests/AndroidTracksSmoke.java) (Host).

### Etch preview routes and media

The tester starts at `/` when declared, otherwise at the first page. Apps without local media need only `pub const app`. To include local images and fonts, export an optional list alongside it. Use the same root-relative URLs in your image and font declarations.

```zig
pub const preview_assets: []const burin.etch_preview.Media = &.{
    .{ .path = "/images/cover.png", .body = @embedFile("images/cover.png") },
    .{ .path = "/fonts/book.woff2", .body = @embedFile("fonts/book.woff2") },
};
```

`zig build etch-preview` writes these files under `zig-out/etch-preview`. The loopback host serves only registered media at their exact paths. Supported extensions are PNG, JPG, JPEG, GIF, WebP, AVIF, SVG, WOFF, WOFF2, TTF and OTF. Keep paths clear of page outputs and the reserved `/_burin/` directory.

### Viewport visibility

Run `zig build etch-preview-serve "-Dcomponent-app=examples/visibility.zig" -Dsluice=false` and open the printed URL.
At 390 logical pixels the draft stands alone. At 768 the sidebar and Compact option join it.
At 1440 the inspector replaces Compact. Type into the draft or inspector and change viewport sizes.
Each view projects the same edits. Use the [browser test](../tests/component_visibility.py) for actual submissions.

Wrap a row or column once with `ui.arrange(.{ .visible_from = 600, .visible_below = 900 }, group)`.
Both bounds are optional. The lower bound is inclusive and the upper bound exclusive.
A hidden group loses its layout space, focus and shortcuts. Its successful controls still submit in form order,
just as they do in script-free HTML. Keep required, email and password controls visible with their form.
To show those inputs conditionally, put the whole form in the group.
Custom C hosts pass the usable logical width to [burin_ui_set_viewport_width](../include/burin_components.h)
before enumeration and on resize. A zero result can mean unchanged or refused, so compare
`burin_ui_viewport_width()` with the offered width. On a link press, call `burin_ui_activate_at_width(id, width)`
with the actual usable width, because a page that refuses a resize can link to one that fits the new size.
A -3 result leaves the current page intact. `burin_ui_activate(id)` uses the accepted width, so existing hosts
still work. The supplied native hosts handle these steps for apps.

### Live native views

An app whose content changes while it runs mounts a provider. Export `app` as usual for the first view, then call:

```zig
ui.runtime.mountProvider(.{ .context = model, .view = Model.view }); // UI thread
ui.runtime.invalidate(); // any thread, after new content arrives
```

`view` returns a complete `ui.App`, built from storage that stays unchanged until the next call. Pages keep their place by path
and fields keep their edits by ID. A field that leaves the app drops its edit. Mount null to return to `app`.

Name messages, rows and groups that come and go with `ui.keyed(id, &node)`. IDs share one space with controls.
Custom hosts can then call [burin_ui_patches](../include/burin_components.h) and change only the affected widgets, so
text streaming into a bubble never rebuilds the focused composer. Give a group around an editor an ID too when unnamed
siblings of the same kind can appear before it. `burin_ui_set_wake` tells the host when to pull.
Hosts that redraw from `burin_ui_elements` show the same live view. See the [complete example](../tests/components_runtime.zig)
and its [C host](../tests/components_runtime.c), run by `zig build test-components`.

## HTML responses

| Source | Label | Command |
| --- | --- | --- |
| [native_forms.zig](native_forms.zig) | Run | `zig build native-forms -j2` serves http://127.0.0.1:8080/ until Ctrl+C. `zig build check-native-forms` only compiles |
| [response_blocks.zig](response_blocks.zig) | Run | `mkdir -p zig-out && zig run --dep html -Mroot=examples/response_blocks.zig -Mhtml=src/html.zig > zig-out/choices.html` |
| [etch_ssr_demo.zig](etch_ssr_demo.zig) | Run | `zig build` installs `zig-out/bin/burin-ssr-demo`. Server HTML projection and the DOM patch stream |

## Responsive screen checks

`zig build test-screens` checks every case and compares five [reference PNGs](screens) pixel by pixel. Add `-- --out NEW_DIR` to export images and an HTML gallery.

| Source | Label | Role |
| --- | --- | --- |
| [screen_matrix.zig](screen_matrix.zig) | Run | Entry point, test root and named phone, fold, split window, desktop and 4K profiles |
| [responsive_composer.zig](responsive_composer.zig) | Fixture | Message composer with inline, stacked and compact layouts |
| [fixed_toolbar.zig](fixed_toolbar.zig) | Fixture | Toolbar that keeps one geometry at every size |
| [screen_cases.zig](screen_cases.zig) | Fixture | Compact recovery above the keyboard plus height, scale, text size and label cases |
| [screen_sweep.zig](screen_sweep.zig) | Fixture | Width and height sweep that finds each layout transition |
| [screen_reference.zig](screen_reference.zig) | Fixture | Decoder for the embedded reference PNGs |
| [screen_gallery.zig](screen_gallery.zig) | Fixture | Writes the exported gallery around [screen_gallery.html](screen_gallery.html) |

[mobile_abi_demo.zig](mobile_abi_demo.zig) (Run, `zig build mobile-demo`) checks safe areas, fold panes, dynamic type, keyboard insets and input replay through the C ABI.

## Rendered showcases

Each render step writes into the repository's `demo/` directory.

| Source | Step | Capture |
| --- | --- | --- |
| [showcase.zig](showcase.zig) | `showcase` | [liquid_glass_hud.svg](../demo/liquid_glass_hud.svg), [spring_bento.svg](../demo/spring_bento.svg). The step itself writes PNGs |
| [telemetry_console.zig](telemetry_console.zig) | `console` | [telemetry_console.svg](../demo/telemetry_console.svg) |
| [command_deck.zig](command_deck.zig) | `deck` | [command_deck.svg](../demo/command_deck.svg) |
| [node_graph_studio.zig](node_graph_studio.zig) | `graph` | [node_graph_studio.svg](../demo/node_graph_studio.svg) |
| [dock_particle_studio.zig](dock_particle_studio.zig) | `dock` | [dock_particle_studio.svg](../demo/dock_particle_studio.svg) |
| [datagrid_toast_studio.zig](datagrid_toast_studio.zig) | `grid` | [datagrid_toast_studio.svg](../demo/datagrid_toast_studio.svg) |
| [flamegraph_popover_studio.zig](flamegraph_popover_studio.zig) | `flame` | [flamegraph_popover_studio.svg](../demo/flamegraph_popover_studio.svg) |
| [diff_minimap_studio.zig](diff_minimap_studio.zig) | `diff` | [diff_minimap_studio.svg](../demo/diff_minimap_studio.svg) |
| [synth_cockpit.zig](synth_cockpit.zig) | `synth` | [synth_cockpit.svg](../demo/synth_cockpit.svg) |
| [orbital_mission.zig](orbital_mission.zig) | `orbital` | [orbital_mission.svg](../demo/orbital_mission.svg) |
| [fluid_physics_lab.zig](fluid_physics_lab.zig) | `physics` | [fluid_physics_lab.svg](../demo/fluid_physics_lab.svg) |
| [vector_font_drag_studio.zig](vector_font_drag_studio.zig) | `font` | [vector_font_drag_studio.svg](../demo/vector_font_drag_studio.svg) |
| [spring_net_57k.zig](spring_net_57k.zig) | `spring-net` | PNG only |

Other tracked captures are [etch_lab.svg](../demo/etch_lab.svg), [atelier.svg](../demo/atelier.svg), [apex.svg](../demo/apex.svg) and [code_studio.svg](../demo/code_studio.svg). No step in this folder regenerates them. [render_demos.sh](../scripts/render_demos.sh) turns the synth, orbital and physics frames into video and needs ffmpeg.

## Effects and motion checks

These CPU examples report their checks on exit.

| Source | Step |
| --- | --- |
| [glass_scroll_demo.zig](glass_scroll_demo.zig) | `glass-scroll-demo` |
| [store_studio_demo.zig](store_studio_demo.zig) | `store-studio-demo` |
| [shard_burst_demo.zig](shard_burst_demo.zig) | `shard-burst-demo` |
| [audio_cockpit_demo.zig](audio_cockpit_demo.zig) | `audio-cockpit-demo` |
| [refraction_postfx_demo.zig](refraction_postfx_demo.zig) | `refraction-postfx-demo` |
| [floating_dock_demo.zig](floating_dock_demo.zig) | `floating-dock-demo` |
| [mosaic_camera_demo.zig](mosaic_camera_demo.zig) | `mosaic-camera-demo` |
| [recorder_replay.zig](recorder_replay.zig) | `replay` |
| [shader_parity_demo.zig](shader_parity_demo.zig) | `shader-parity` compares generated shaders with `../shaders/` and runs a CPU pixel check |
| [desktop_idioms_demo.zig](desktop_idioms_demo.zig) | `zig build` installs `zig-out/bin/burin-desktop-idioms` |

Real GPU parity against the same CPU fixture is a Host check. See [gpu_parity.md](../tests/gpu_parity.md).

## Etch compositor and transport

| Source | Label | Step | Scope |
| --- | --- | --- | --- |
| [etch_compositor_demo.zig](etch_compositor_demo.zig) | Run | `etch` | Surfaces, an embedded external surface, a remote stream and replay, in one process |
| [etch_dual_track_demo.zig](etch_dual_track_demo.zig) | Run | `etch-v2-demo` | Version 2 capabilities, frame identity and scrolling |
| [etch_windows.zig](etch_windows.zig) | Run | `etch-windows` | One local viewer receives a frame and sends a spatial invoke that resolves to the right button. Also builds for Windows with `etch-windows-compile` |
| [etch_fanout.zig](../src/etch_fanout.zig) | Test | `test-etch -Dsluice=false` | Peer snapshots, lagging readers, disconnects and deterministic replay on one hub |
| [etch_html.zig](../src/etch_html.zig) | Test | `test-etch -Dsluice=false` | [One retained document](etch_preview.md) with per-viewer delivery, shared edits and a single clock. [Chromium checks](../tests/etch_preview.py) compare the visible captions and controls. |
| [apps_etch.zig](../src/apps_etch.zig) | Fixture | [Wasm showcase](../src/wasm_showcase.zig) | Etch Studio demonstrates multiple surfaces, forwarded clicks and time travel |
| [etch_server.zig](../src/etch_server.zig) | Test | `test-etch` with Sluice | Several clients on one hub, cross-client input, backpressure and WebSocket bridging |
| [web_etch_v2_bridge.mjs](../tests/web_etch_v2_bridge.mjs) | Test | `test-web` | Browser bridge packets in Node |

[etch_h264.md](etch_h264.md) describes H.264 delivery over the same fanout.

## Live replacement

A running UI switches to a locally approved Wasm behavior and keeps its state. Only an offer and a reply travel over the wire.

* [wasm_replacement.md](wasm_replacement.md) with [replacement_fixture.zig](../tests/replacement_fixture.zig) and [web_replacement.mjs](../tests/web_replacement.mjs). Run `zig build test-replacement -Dsluice=false`.
* [etch_replacement.md](etch_replacement.md) with the TCP loopback in [etch_replacement_loopback.zig](../tests/etch_replacement_loopback.zig). Run `zig build test-etch-replacement -Dsluice=false`. The loopback runs only when `-Dwasmtime-lib=<absolute path>` is given.
* Native trials (Host) share the [live_refresh](../tests/live_refresh/README.md) fixture with [GTK](../tests/gtk_live/README.md), [Win32](../tests/windows_live/README.md), [Android](../tests/android_live/README.md) and [AppKit and UIKit](../tests/apple_live.md).

## Authoring lab

[authoring/README.md](authoring/README.md) covers the CLI in [main.zig](authoring/main.zig). `zig build author test-author -Dsluice=false -j2` installs and tests it. The paired trial format is in [bench/README.md](authoring/bench/README.md).

Fixtures are [event.zig](authoring/event.zig), [family.zig](authoring/family.zig) with [gallery.zig](authoring/family/gallery.zig) and [instrument.zig](authoring/family/instrument.zig), [layers.zig](authoring/layers.zig) with [weather.zig](authoring/layers/weather.zig), [media.zig](authoring/media.zig), [repair.zig](authoring/repair.zig), [directed.zig](authoring/directed.zig), [bench.zig](authoring/bench.zig), [submission.zig](authoring/submission.zig) and [discover.zig](authoring/discover.zig). The searchable examples behind `find` and `inspect` are in [discover/](authoring/discover).

## Packaging smoke tests

* [consumer_smoke/build.zig](consumer_smoke/build.zig) builds [main.zig](consumer_smoke/src/main.zig), a Wasm entry in [wasm_smoke.zig](consumer_smoke/src/wasm_smoke.zig) and a C header check in [c_header_smoke.c](consumer_smoke/src/c_header_smoke.c).
* [burin_sluice_smoke/build.zig](burin_sluice_smoke/build.zig) builds [main.zig](burin_sluice_smoke/src/main.zig) against Burin and Sluice together. Its `run` and `test` steps need both packages.

## Web benchmarks

[web_workloads](../tests/web_workloads/README.md) replays a market chart and a transit map across semantic HTML, DOM updates and WebGL2. `zig build web-workloads -Dsluice=false -Doptimize=ReleaseFast` builds the fixture and `node tests/web_workloads/replay.mjs` checks it without a browser.

## Keeping the index current

Link every top-level example, package and example guide. Include both the Zig source and the guide for each copyable template. Run `python3 tests/demo_index.py` to check source coverage and local links offline. The hosted demo has its own branch. Check [the deployed page](https://william-bncrocks.github.io/burin/) and [its source](https://github.com/William-BnCRocks/burin/tree/gh-pages) together when updating that entry.
