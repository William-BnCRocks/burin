# Live HTML preview with Etch

A development-only tester that shows one live app at several viewport widths.
Keep it out of production builds.

For a working demonstration, run

    zig build etch-preview-serve "-Dcomponent-app=tests/etch_preview_fixture.zig" -Dsluice=false

Open the printed address. Edit **Title** in the wide pane, **Note** in the middle pane and **Keep**
in the narrow pane. All three views update. Choose a color, then switch to the 859, 860 and 861 pixel
preset. Only the middle pane shows **Boundary**. The title, note, checkbox and selected color survive.
Click **Save** for a single GET navigation. Use **Back** in the tester to return.

[HtmlSession](../src/etch_html.zig) keeps the source bytes, route history, field values and slide
deadline in Zig/Wasm. Each attached viewer consumes its own updates. The browser adapter translates
native events, fetches the next page, updates the addressed DOM and checks the rendered layers.
Each view checks the slide it paints in every visible layer group against what it
mounted, so several caption or image groups can share one clock and damage is
reported for the view that has it.
A failed projection identifies the affected width. The other views keep receiving
updates. On the next delivery Etch remounts the failed view and replays its
current state. It rejects input from that view until delivery succeeds, and
links and form submissions until the view has also received every accepted
edit. The other views and the toolbar keep working. If an edit does not fit
the transfer buffer or Etch refuses it, Etch remounts only that view from the
accepted edits and the status line names the reason. A refused visit reports
whether the view was out of date or the route was rejected.

While a visit is loading, Etch refuses changed field values and restores the
last accepted state in the affected pane. The footer explains when to retry.
Focus and slide selection still work. If the request fails or times out,
the current page keeps its accepted edits and can be edited again immediately.
A response is a new page only with a 2xx status other than 204, 205 or 206
(no content or partial content) and a `text/html` media type.
Any other response, including an HTML error page, fails the visit, Back or
Refresh in the same way and the status line names its HTTP status.
A successful visit starts a new document.

Hosts pass the token from `begin` or `follow` back to `commit` or `cancel`,
even when retrying the same URL. A redirect can commit its final route.
Each `mount` supplies a fresh token alongside the revision. Capture both
with queued input so events from a replaced document cannot act on its successor.

[The Wasm test](../tests/etch_preview_wasm.mjs) exercises this with a failed
field update, a late viewer and a delayed blur from the previous focus owner,
and drives the browser adapter itself through stand-in DOM bindings.
[The Chromium trace](../tests/browser/etch_preview.zig) deliberately changes one caption to confirm that the
tester reports a mismatch. [The hosted four-pane example](README.md#live-browser-demo) is a separate demo.

## Run locally

    zig build etch-preview-serve "-Dcomponent-app=examples/navigation.zig" -Dsluice=false -j1

Omit `-Dcomponent-app` for the same navigation example. Open the printed URL,
normally `http://127.0.0.1:8080/_burin/tester`. Add `-Detch-port=0` for a free
port or specify a port number. Stop with Ctrl+C.

Startup and **Home** use the toolbar's initial path, falling back to `/`.
The tester displays one document in three viewports by default. Relative images
and SVG sprites resolve against the committed page URL after redirects.
Forms with a missing or empty action use that same URL even if the toolbar
contains a draft or a failed destination. Follow a same-origin link or enter `/sent.html` in the tester to
navigate all three together. The loopback host accepts GET only. Query strings
are allowed and do not change which static file is served.

Relative links and form actions in a pane resolve against its committed page
URL, which is the final URL after a redirect. The toolbar resolves from the app
root. A GET form replaces the action's query with its data. A POST keeps the
query. Neither sends a fragment. A link that differs from the committed page
only by its fragment makes no request. A fragment link scrolls only its pane.
The element with that id or anchor name is brought into view, including inside
scrollable containers. `#` and `#top` scroll to the top. A missing target does
nothing. Fragment scrolls are not added to history. The target is aligned to
the top-left edge. The page's `scroll-margin`, `scroll-padding`, smooth
scrolling and `:target` styles are not applied.

## Build files only

    zig build etch-preview "-Dcomponent-app=examples/navigation.zig" -Dsluice=false -j1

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
  Each route including its query is limited to 2,048 UTF-8 bytes. The current
  route plus 64 history entries can retain at most 130 KiB of route data.
- The local host loads generated pages and CSS at startup, up to 16 MiB per file.
- Focusing a field highlights the same control in the linked views. Only the
  originating view has keyboard focus, caret, selection, scroll and unfinished
  IME composition. A new document or a change of viewport preset clears the
  highlight. When a view is remounted, keyboard focus returns to the same
  control only if that view still has focus and the control can take it;
  otherwise the highlight is cleared. Committed text, disclosure state, history and the slideshow clock
  are shared. Radio buttons sharing a form and name are retained as one choice,
  as the browser groups them.
  Reduced motion stops automatic advances.
- An app request times out after five seconds. The current document stays
  mounted and can be used while you retry. Check whether a submitted form
  was processed before submitting it again.

Run the offline session trace with
`zig test src/etch_html.zig --test-filter "retained HTML"`.
