# Live HTML preview with Etch

A development-only tester that shows one live app at several viewport widths.
Keep it out of production builds.

## Build

    zig build etch-preview -Dcomponent-app=examples/navigation.zig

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

## Serve

Serve the tree from a loopback origin. Map each path above to its file and
content type, and send `Cache-Control: no-store` with the policy from
`burin.etch_preview.Asset`. To embed the assets in your own development
host instead, call `burin.etch_preview.asset(path, wasm_bytes)`. Open
`/_burin/tester`. The tester loads the app root first.

## Limits

- Accepted: same-origin, script-free Burin HTML, ordinary links and
  URL-encoded forms.
- Not supported: file uploads, cross-origin flows and pages that run their
  own scripts. The tester rejects documents that contain `script`, `base`,
  `iframe`, `object` or `embed`.
- A document and its route can be at most 4 MiB.
- Scrolling, focus and IME composition stay local to each viewport.
  Edits, history and the slideshow clock are shared, and reduced motion
  stops automatic advances.

Run the offline session trace with
`zig test src/etch_html.zig --test-filter "retained HTML"`.
