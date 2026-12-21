# Portable component previews

Use Zig 0.17.1 and a component app exporting `pub const app: ui.App`.
These commands default to the navigation example. Add
`-Dcomponent-app=examples/departures.zig` to select another entry point.

```sh
zig build navigation -Dbase-path=./ -Dout-dir=demo -Dsluice=false
zig build verify-wasm preview-bundle -Dsluice=false
zig build preview-screenshots -Dwidths=1280,390 -Dsluice=false
```

* The first command installs static pages in `zig-out/demo`. The default
  options are `-Dbase-path=/` and `-Dout-dir=mail`. Use `--prefix` to change
  the install root. Use a clean directory when switching apps.
* The portable base uses relative asset and route URLs. Open the extracted
  index.html directly for script-free navigation, or mount the directory at
  any HTTP subpath with the WebAssembly MIME type for live Zig navigation.
  Applications that use POST still need their own endpoint. No server is
  needed to read static pages.
* `verify-wasm` requires Node.js and checks the actual Wasm title and main
  content against every generated page, including nested routes.
* `preview-bundle` requires Python 3. It writes `zig-out/preview/preview.zip`
  with the portable site, CSS, runtime, views.wasm, README and **entry point
  source**. Check that source before sharing. Source imports are not bundled.
* `preview-screenshots` renders the portable static pages with Chromium.
  Install Python Playwright and Chromium (`python3 -m pip install playwright`
  and `python3 -m playwright install chromium`), or point `CHROME` at an
  existing Chromium executable. Each route has a full-page PNG under
  `zig-out/preview/screenshots/<width>/`. The viewport is 900 CSS pixels
  tall at device scale 1. The default widths are 1280 and 390.

## Headless app screens

`test-screens` checks the sample matrix by default. With `-Dcomponent-app` it
draws that app's typed pages with `ui.draw` and the CPU rasterizer instead,
with no browser. An app path that does not exist fails to build.

```sh
zig build test-screens -Dsluice=false -Dcomponent-app=examples/visibility.zig -- --profile 12 --capture visibility.png
zig build test-screens -Dsluice=false -Dcomponent-app=examples/visibility.zig -- --profile 12 --expect visibility.png
zig build test-screens -Dsluice=false -Dcomponent-app=examples/departures.zig -- --profile 12 --expect visibility.png --out NEW_DIR
zig build test-screens-control -Dsluice=false
```

* `--route PATH` picks a page (the first page by default). An unknown route
  fails and lists the app's routes. `--profile N` picks one of the matrix
  viewports. Without it every profile is drawn.
* `--width DP` (1 to 8192 at 1×) replaces only the selected profile's logical
  width, keeping its height, scale, type size and insets. Use it on each side
  of a `visible_from` or `visible_below` breakpoint, because the named
  profiles may all fall on the same side. The sidebar in `visibility.zig`
  appears at 600 dp. The action count changes from 3 to 5.

  ```sh
  zig build test-screens -Dsluice=false -Dcomponent-app=examples/visibility.zig -- --profile 12 --width 599
  zig build test-screens -Dsluice=false -Dcomponent-app=examples/visibility.zig -- --profile 12 --width 600
  ```

  Widths that break the profile's insets or exceed the 8192 px framebuffer
  at its scale fail before any output is written.
* Each screen prints one `[component-screens] {json}` line with the source,
  route, title, profile, any `width_override`, viewport, pixel size, scale,
  action count, and SHA-256 digests of the
  pixels and of the published actions. `--out NEW_DIR` also writes
  `screen-N.png` and `report.json`, plus `expected-N.png` and `diff-N.png`
  only when same-size images differ in pixel values. A semantic-only
  failure or incompatible image dimensions produce neither comparison file.
* With no reference the summary says `capture only`. `--expect` compares the
  pixels and dimensions of a PNG written by `--capture` or `--out`.
  Add `--expect-semantics HEX` with the earlier `semantics_sha256` to check
  action state as well. Either mismatch fails the command. References must
  already exist. Capture files and output directories must be new.
  When both outputs are requested, `png` in the report names the file inside
  the output directory. The capture must leave the report and the selected
  profile's screen, expected image and diff filenames free in that directory.
  Create references on the machine that checks them.
  `-Doptimize=ReleaseFast` speeds up a full sweep.
* Every published action must lie inside a usable pane and have a unique
  ID and a label. Only enabled actions must own the hit at their center.
  Declared web fonts and images are not loaded, so text uses the built-in
  faces and images show their descriptions.
* `test-screens-control` captures one app and checks that the capture matches
  itself in a new process, but not another app, an unknown route or a wrong
  action digest.
