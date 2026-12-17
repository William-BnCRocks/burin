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
