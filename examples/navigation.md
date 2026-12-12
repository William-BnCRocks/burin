# One Zig renderer, static pages and local navigation

Build with Zig 0.17.1. Serve the contents of `zig-out/mail` at an origin root.
Any static file host with the HTML, CSS, JavaScript and WebAssembly MIME types
works. No Burin process runs at request time.

```sh
zig build navigation -Dsluice=false -j2
python3 -m http.server 8765 --bind 127.0.0.1 --directory zig-out/mail
```

Visit http://127.0.0.1:8765/. Enter a draft, wait for the initial download,
then disconnect the network. Switch between Inbox and Sent and use Back and
Forward. The same textarea stays mounted. Reloading, Account, and opening
new tabs are ordinary document loads and need the static host. The sample
doesn't persist messages. A static file server can't save or send them.

## What runs where

* [navigation.zig](navigation.zig) uses the same `render` function to write
  the two initial HTML documents at build time and to compute the local view
  in the browser. Links and forms remain real HTML controls.
* [mail_wasm.zig](mail_wasm.zig) calls `html.exportViews(render, 8192)` at
  comptime. The app gets the local path and query and writes the contents of
  main to a fixed buffer. Return a title, or return an error for native navigation.
  The example exposes a 2,048-byte route buffer and 512-byte title buffer.
  Generate trusted markup only. Escape any user content before embedding it.
* `html.Document{ .title = title, .navigation = true }` emits the external
  script from `begin`. Finish with `end`. The default emits no script.
  Supply exactly one `<main data-burin-view>`. Keep persistent controls
  outside it, and mark local links with `data-burin-nav`. Only the main
  content and document title change. Keep head metadata and shell consistent.
  Unsupported routes, external destinations, downloads and modified clicks
  use the browser. Use plain links or `data-burin-reload` for checkout and
  account changes.
* Install the two files under `/_burin/` together. Serve `views.wasm` as
  `application/wasm`. A Zig file handler can also use `html.navigationAsset`
  for an exact GET of the bundled script. Revalidate both files on deployment.
  There is no app-authored JS, framework, bundler or callback registration.
  For live Etch patch streams and WebGL islands see the separate web host.
* With scripts disabled or either asset unavailable, the browser follows
  normal URLs. Unsaved values may be lost on a full load. The runtime stores
  no draft or credentials in web storage. Do not put private user data in
  the shared Wasm or the static pages.

## Submissions

The browser handles constraint validation and selects the submit button.
Use `html.Form` normally for native POST. Opt in with `.navigation = true`
only for same-origin URL-encoded forms where the server always returns
**303 See Other** to a local URL. This preserves the shell on successful
submission. Never use 307 or 308 here because browsers can repeat the POST.
Unsupported forms use native submission. Authentication and checkout should
always use full loads. When a request fails, the runtime announces uncertainty
and does not retry it. A real endpoint owns validation, persistence and delivery.

The example expects POST to `/messages` with `body` and `intent=draft` or
`intent=send`. A server can redirect to `/sent.html?intent=draft` or
`/sent.html?intent=send`. The browser tests supply this endpoint separately
and discard all data. Use fictitious examples.

Example policy for this static deployment

```http
Content-Security-Policy: default-src 'self'; script-src 'self' 'wasm-unsafe-eval'; base-uri 'none'; form-action 'self'
```

## Verify

With Python Playwright and Chromium installed, run `python3 tests/navigation.py`
after building. Set `CHROME` to select a local Chromium executable. The fixture
uses a loopback-only HTTP server. It tests the live Wasm path, disabled scripts,
missing bridge, and missing Wasm at phone and desktop widths.
