# Live HTML preview with Etch

A development-only tester that shows one live app at several viewport widths.
Keep it out of production builds.

## Run locally

    zig build etch-preview-serve -Dcomponent-app=examples/navigation.zig -Dsluice=false -j1

Omit `-Dcomponent-app` for the same navigation example. Open the printed URL,
normally `http://127.0.0.1:8080/_burin/tester`. Add `-Detch-port=0` for a free
port or specify a port number. Stop with Ctrl+C.

The tester fetches one document from `/` and displays it in three viewports
by default. Follow a same-origin link or enter `/sent.html` in the tester to
navigate all three together. The loopback host accepts GET only. Query strings
are allowed and do not change which static file is served.

## Build files only

    zig build etch-preview -Dcomponent-app=examples/navigation.zig -Dsluice=false -j1

`-Dcomponent-app` accepts any Zig source exporting a `ui.App` and defaults to
`examples/navigation.zig`. The step writes `zig-out/etch-preview`:

| Path | Content type | Content |
| --- | --- | --- |
| `/_burin/tester` | `text/html; charset=utf-8` | Tester page |
| `/_burin/tester.js` | `text/javascript` | Browser adapter |
| `/_burin/tester.css` | `text/css` | Tester styles |
| `/_burin/tester.wasm` | `application/wasm` | Etch session, built from `src/etch_preview_wasm.zig` |
| `/_burin/components.css` | `text/css` | App styles |
| `/index.html`, other page paths | `text/html; charset=utf-8` | Script-free app pages |

The Wasm module is a freestanding wasm32 executable with no entry point,
exported symbols and a 2 MiB stack. App pages are generated without the
navigation or fragment loaders, so they contain no scripts. The app sources are
used as written.

## Forms with POST handlers

For a standalone example of handling a URL-encoded POST, run

    zig build native-forms -Dsluice=false -j1

Open `http://127.0.0.1:8080/` after stopping any preview on that port.
This separate demo does not host the tester. To test POST flows in Etch,
serve the four tester assets alongside your own app and POST handlers on
one loopback origin. Use `burin.etch_preview.asset(path, wasm_bytes)` with
the generated Wasm, its returned content type and policy, and
`Cache-Control: no-store`. Return script-free Burin HTML from the handlers.

## Limits

- Accepted: same-origin, script-free Burin HTML, ordinary links and
  URL-encoded forms.
- Not supported: file uploads, cross-origin flows and pages that run their
  own scripts. The tester rejects documents that contain `script`, `base`,
  `iframe`, `object` or `embed`.
- The browser and Wasm share a 4 MiB transfer buffer. The UTF-8 bytes of
  the path (including query) and HTML must fit together. The same combined
  limit applies to a path and form body or a field key and value.
- The local host loads generated pages and CSS at startup, up to 16 MiB per file.
- Scrolling, focus and IME composition stay local to each viewport.
  Edits, history and the slideshow clock are shared, and reduced motion
  stops automatic advances.

Run the offline session trace with
`zig test src/etch_html.zig --test-filter "retained HTML"`.
