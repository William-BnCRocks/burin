# Embedded pages and browser controls

[surface.zig](surface.zig) puts one page of a site inside another, under a bar
of ordinary controls. Burin adds no bar. The app places each button.

```sh
zig build navigation "-Dcomponent-app=examples/surface.zig" -Dout-dir=surface -Dsluice=false
python3 -m http.server 8765 --bind 127.0.0.1 --directory zig-out/surface
```

Open `http://127.0.0.1:8765/console.html?band=7#dial`.

## Embed

`.embed` shows a same-origin page in a frame that fills its track. Outside a
track it is 240 units tall unless a style sets `min_height`.

| Field | Effect |
| --- | --- |
| `src`, `title` | Root-relative path without a query, and the accessible name |
| `forward_location` | Opens `src` with the query and hash of the outer page and passes on later hash changes. Without scripts the page shows a link |
| `focus` | Takes the keyboard after loading, unless a control already has it. On by default |
| `allow` | Grants `fullscreen`, `microphone`, `gamepad` and `autoplay`. The page is denied each one left off |

Native widgets and canvas show a link labeled with the title. Activating it
returns `.external` with `src`, or result 2 in the C ABI.

## Action

`.fullscreen` and `.pointer_lock` make an `.action` a push button for its
`embed`, which must be on the same page or in the panel. It is hidden until the
browser reports support, and other hosts omit it. `aria-pressed` and
`active_label` follow browser events, so Escape and the embedded page's own
requests update the button too. Set `enabled = false` to show it greyed out. For
`.copy` and `.toggle` see [local buttons](navigation.md#media-code-and-local-buttons).

- `.fullscreen` gives the embed the whole screen without the rest of the page.
  `hint` appears for three seconds and fades. Devices with a coarse pointer get
  a button labeled `touch_hint` instead. Leaving brings the page back and
  returns the keyboard to the embed. Browsers without element fullscreen, such
  as Safari on iPhone, hide the button.
- `.pointer_lock` locks the element the embedded page last locked itself, or
  else its largest canvas. It is hidden without a mouse or similar pointer.
  Disable it for pages that read absolute pointer positions, since a lock
  freezes those. Browsers can refuse a new lock for about a second after Escape.

## Serving

A page with an embed or its buttons links `/_burin/surface-v1.js`. Serve it
through `burin.html.navigationAsset`. The generated site includes it.
Other pages never mention it, and an app without these nodes has none of their
styles.

The client router visits such a page as a full document. `ui.web.view` returns
`error.NativeRoute` for it. A document with `.session = true` cannot hold these
nodes, because a local update would reload the embed, and neither can a
fragment. They return `error.SurfaceInSession` and `error.SurfaceInFragment`.

A strict content security policy needs `frame-src 'self'`. For shared memory in
the embedded page, send the same COOP and COEP headers with both pages.

## Queries and styles

`Link.query` adds a percent-encoded query to a local path, without the `?`. A
character that needs encoding returns `error.InvalidQuery`.

Selectors in the generated stylesheet count the nodes of one app. A server that
builds a different `ui.App` per page needs a stylesheet for each one.

```zig
// Serve the output of ui.web.stylesheet(app, writer) at your own path.
.{ .styles = .{ .linked = "/styles/console-4f1c.css" } }
// Or write it into the document. The policy must allow inline styles.
.{ .styles = .embedded }
```

## Chromium check

```sh
zig build test-browser-surface -Dbrowser=true -Dsluice=false
```
