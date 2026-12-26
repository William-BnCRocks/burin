# One Zig tree for browser and native controls

[Postmark](navigation.zig) builds a mail reader and compose form. [Departures](departures.zig)
builds a departure board with its own colors, type scale, spacing and reusable rows.
Both use `@import("burin").ui`. Each example exports one `pub const app: ui.App`.
Neither needs an application stylesheet, template, script or platform-specific UI.

For local model changes, start with the [task list](tasks.md). It uses the
same packaging commands and adds an optional Zig interaction handler.

## Build

See [portable previews](preview.md) for subpaths, offline ZIPs, screenshots and Wasm verification.

Zig 0.17.1. Serve the contents of `zig-out/mail` at an origin root.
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

## Design in Zig

Build a component as a Zig function returning a node. Use ordinary data and
composition to share styles. For example, a status label can own its colors.

```zig
const ui = @import("burin").ui;

fn status(comptime label: []const u8, comptime active: bool) ui.Node {
    return ui.styled(.{
        .background = if (active) 0xd7ff44ff else 0x222528ff,
        .foreground = if (active) 0x121314ff else 0xe8ecefff,
        .padding = 12,
        .radius = 6,
        .weight = 700,
    }, .{ .caption = label });
}

pub const app: ui.App = .{
    .name = "Station",
    .pages = &.{.{
        .path = "/",
        .title = "Station",
        .children = &.{status("Boarding", true)},
    }},
};
```

Colors use RGBA byte order. Sizes are logical units. A role has defaults,
then `app.styles` applies in order, followed by link styles and per-node
overrides. An outer wrapper wins when two wrappers set the same property.
Zero is an explicit value, including transparent black. Omit `tokens` entirely
for the framework defaults. A partial `ui.Tokens` inherits the omitted fields.
The client owns names, extra tokens and selection. No theme registration is needed.
### Own the entire page

`App.name` supplies host metadata. A page with one text node displays one
text node. The root adds no padding, gap, header, navigation or command
button. Use `.styles` on the `.app` role for outer spacing. The optional
`.navigation` and `.panel` fields still render the content you give them.

For a starting point, copy the [field journal](templates/workspace.md).
A header can be a function in your own file. Use it in `page.children` on
the pages where you want it. Pass a unique control ID for each instance.

```zig
fn masthead(comptime home_id: u32) ui.Node {
    return ui.styled(.{ .padding = 12, .gap = 16 }, .{ .row = &.{
        .{ .heading = "Station" },
        .{ .link = .{
            .id = home_id,
            .label = "Departures",
            .path = "/",
            .style = .{ .underline = false, .hover = .{ .underline = true } },
        } },
    } });
}
```

Use the same primitives for a footer, sidebar or a page with no surrounding
controls. Edit their position directly in the tree. On the web, `.underline`
and `.hover` apply to role, link and node styles. Hover colors and underline
cascade individually. Keyboard focus and the Etch focus outline remain
independent. Native widgets keep their platform pointer behavior.

**Migrating an existing app.** Place a heading wherever you want it.
For a plain text copy of the app name before navigation, set
`.show_name = true`. Set your own padding and gap. If you previously relied
on a generated Commands button, add a [palette button](commands.md)
where it belongs. The keyboard shortcut works without a button.

### Runtime styles

Use `ui.styled(style, .{ .title = "Inbox" })` when the child is known at
compile time. The style can change on every call. For runtime content,
keep the child in your own storage and pass its address.

```zig
fn badge(child: *const ui.Node, selected: bool) ui.Node {
    return ui.styledRuntime(.{
        .foreground = if (selected) 0xffffffff else 0x143f3fff,
        .background = if (selected) 0x143f3fff else 0xffffffff,
        .padding = 8,
        .radius = if (selected) 12 else 0,
        .border = 0x143f3fff,
        .border_width = 1,
        .alignment = .center,
    }, child);
}
```

The wrapper copies the style and borrows the child without allocating.
Keep the child at a stable address and its referenced data alive while the
tree is in use. Rebuild the wrapper when the style changes. When generating
web output, regenerate the stylesheet from the same app value as the HTML.
The static browser sample does not replace stylesheets during navigation.

### Client-owned palettes

An app can keep two palettes, hundreds of palettes, or none. Map the values
you want Burin to use onto semantic defaults. Other values remain ordinary
Zig data for your own components.

```zig
const Brand = struct { stock: u32, mark: u32, stamp_radius: u16 };
const editions = [_]Brand{
    .{ .stock = 0xf5f1e8ff, .mark = 0x143f3fff, .stamp_radius = 14 },
    .{ .stock = 0xffeedfff, .mark = 0x7c3313ff, .stamp_radius = 0 },
    .{ .stock = 0xe9ecffff, .mark = 0x312684ff, .stamp_radius = 22 },
};

fn edition(comptime index: usize, base: ui.App) ui.App {
    const brand = editions[index];
    var result = base;
    result.tokens = .{ .paper = brand.stock, .accent = brand.mark };
    result.styles = &.{.{ .role = .submit, .style = .{ .radius = brand.stamp_radius } }};
    return result;
}
```

The example replaces the base role rules. Pass `edition(1, base)` as the
exported app to select a palette at build time. The renderer also accepts
a new app value when drawing another frame. The packaged web and native
examples each compile one selection. They do not ship a runtime picker.
The optional slots are `paper`, `ink`, `card`, `panel`, `accent`, `on_accent`
and `focus`. An omitted focus color follows the accent. Choose legible pairs.

Run from the Burin checkout with a relative source path. Use a separate
output prefix for each app to avoid retaining pages from a previous one.

```sh
zig build navigation components -Dcomponent-app=examples/departures.zig -Dsluice=false --prefix zig-out/board
zig build components -Dtarget=aarch64-linux-android -Doptimize=ReleaseSmall -Dsluice=false
zig build test-components -Dsluice=false
```

## Native controls

`components` builds a static library and installs [the C header](../include/burin_components.h).
Link the library and one framework adapter into the platform shell. Mount once
on the UI thread. The adapter creates, styles and updates controls. The host
handles external links and data delivery through an effect callback. Copy the
path and URL-encoded body before deferring work. The example has no delivery service.
A custom host reads `burin_ui_max_width()` once it mounts. When the value is
nonzero, center the APP children in the width that remains after APP padding,
limited to that many logical units. Zero means use the full width.

| Platform | Framework entry | Integration |
| --- | --- | --- |
| Linux | [burin_component_view](../hosts/linux/burin_components_gtk.c) | GTK 3, [live test](../tests/components_gtk.c) |
| Windows | [burin_components_create](../hosts/windows/burin_components.c) | User32 and GDI32, [live test](../tests/components_windows.c) |
| macOS | [BurinCreateComponentView](../hosts/macos/BurinComponents.m) | ARC, AppKit and QuartzCore, [live test](../tests/components_macos.m) |
| iOS | [BurinCreateComponentView](../hosts/ios/BurinComponents.m) | ARC, UIKit, QuartzCore and CoreGraphics |
| Android | [BurinComponents](../hosts/android/BurinComponents.java) | Link [JNI](../hosts/android/burin_components_jni.c), load the library, then construct the view with context and effects |

This first control set covers headings, text, captions, cards, rows, columns,
links, forms, multiline fields and submit buttons. Native fonts, wrapping
and appearance vary by platform. It supports one active native tree per
linked library, 64 independent 4096-byte UTF-8 fields, 12 nested groups and
2048 native records including end markers. Style and layout wrappers do not
count as nested groups. Use stable nonzero IDs across the whole app. Their
number has no fixed limit of its own, and duplicates are rejected. The widget
stream owns 512 KiB of string storage. Oversized trees fail instead of
rendering partial controls.

### Keeping a draft open across navigation

Keep an editor that belongs to several routes in a stable place outside the
page, as the compose panel does in [navigation.zig](navigation.zig). Give the
field one ID and keep its parent structure, style and label stable. The native
hosts can then keep the editor and its selection while the page changes.
A page-specific editor can be retired along with its page. An incoming model
value that differs from the committed draft can also require replacement.

Let the platform finish text composition. Some hosts defer navigation until
composition ends. Avoid resetting the model or remounting the application on
each route change. The Apple adapters share
[the projection snapshot](../hosts/apple_component_snapshot.h) and
[command controls](../hosts/apple_component_commands.h). Include both headers alongside the host sources when copying an adapter into a build.

For custom drawing, `ui.draw.drawScrolled` emits a frame into a Burin
DrawBuilder and publishes accessible actions. `ui.input.Input` routes
desktop, touch and committed text events into the same state. Existing GPU
islands and full-surface rendering remain available independently. A native
widget does not automatically turn into a GPU surface.

## Browser execution

* The build generates ordinary documents and an external stylesheet. Use
  `/` and local paths ending in `.html`. The same page nodes compile to
  client Wasm. Burin owns the small browser bridge for DOM updates, forms
  and history. No UI server is required.
* Deploy the entire output directory together. Serve `/_burin/views.wasm`
  with MIME type `application/wasm`. Local navigation replaces main and
  updates the title. Place persistent controls in the panel. Use external
  links for full document loads. Oversized views fall back to native loads.
* With scripts disabled or either asset unavailable, the browser follows
  normal URLs. Unsaved values may be lost on a full load. The runtime stores
  no draft or credentials in web storage. Do not put private user data in
  the shared Wasm or the static pages.

## Submissions

The browser handles constraint validation and selects the submit button.
A select with no options skips Tab and contributes no form entry, but still
blocks submission when required.
Component forms opt into local navigation for same-origin URL-encoded
submissions. Use an endpoint that returns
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

With Chromium installed, run
`zig build test-browser-navigation -Dbrowser=true -Dsluice=false`. Set `CHROME`
to use another executable. The fixture uses a loopback-only HTTP server. It
tests the live Wasm path, disabled scripts, missing bridge, and missing Wasm at
phone and desktop widths.


Run `zig run tests/component_contract.zig` to check the reference apps and
framework entry points. It also verifies that intentional violations fail.
The browser step links `tests/components_probe.c` against the native library.
The test compares the native text, control order, IDs, labels and resolved
styles with Chromium before and after navigation, including static fallback.

## Server-rendered pages

For ordinary links and browser form submissions, pass your Zig app and state
to the component renderer. Serve the generated stylesheet at
`/_burin/components.css` with the CSS content type.

```zig
const ui = @import("burin").ui;
try ui.web.documentWithOptions(app, &state, page_writer, .{ .navigation = false });
try ui.web.stylesheet(app, css_writer);
```

When your server builds a different app per page, set `.styles` to a
[path per app or an embedded stylesheet](surface.md#queries-and-styles).

The options default to script-free output. The existing `ui.web.document`
entry point keeps client navigation enabled. Both use the same component tree.
The server handles POST requests, validates submitted values and persists changes.

The same options set the page's `icon`, `color_scheme` and opaque `theme_color`.
An app module can export them for its generated site. The build writes the
stylesheet to the path in `.styles.linked`.

```zig
pub const document_options: ui.web.DocumentOptions = .{
    .navigation = true,
    .icon = "/icon.svg",
    .color_scheme = .light_dark,
    .theme_color = 0x165d53ff,
};
```

See the public [consumer test](consumer_smoke/src/main.zig) for a complete form.
Use `.input` with `.text`, `.email` or `.search`, `.select` for a single choice,
and `.checkbox` for an optional value. Unchecked boxes are omitted from the POST.
Give each option in a select a distinct value. Input defaults, option values and checkbox values
must fit `ui.max_value_bytes` (4096 bytes). A select without options is omitted
from submission. For a required select, an empty first option is a placeholder.
An empty value later in the list is a valid choice.
Use one typed tree for HTML, native widgets and canvas. Give each
`.disclosure.id` a stable, unique nonzero control ID for a toggle on all
three targets. For example, put this node in a page's `.children`.

```zig
const ui = @import("burin").ui;
const settings: ui.Node = .{ .form = .{ .action = "/save", .children = &.{
    .{ .disclosure = .{ .id = 1, .summary = "Display", .children = &.{
        .{ .checkbox = .{ .id = 2, .name = "grid", .label = "Show grid" } },
        .{ .select = .{ .id = 3, .name = "size", .label = "Grid size", .options = &.{
            .{ .value = "s", .label = "Small" },
            .{ .value = "l", .label = "Large" },
        } } },
    } } },
    .{ .submit = .{ .id = 4, .label = "Save", .name = "intent", .value = "save" } },
} } };
```

`.open` sets the initial state. Script-free HTML keeps the children in
`<details>` and the browser toggles them through `<summary>`. On canvas and
widgets, closing a disclosure hides descendant controls and their actions
while retaining edits for submission. Toggling never submits the form.
Each nonzero disclosure ID shares the app's `ui.max_fields` budget (64)
with inputs, textareas, checkboxes and selects. Omit the ID or use zero for
browser-owned details that stay expanded on canvas and widgets.

After `burin_ui_elements`, widget hosts can query `burin_ui_choice` for the
original label and checked or selected state. Read option labels with
`burin_ui_option_label`, select by zero-based index with `burin_ui_select`
and toggle a checkbox with `burin_ui_activate`. Rebuild the projection after
visibility changes. Hosts using only the legacy submit buttons cycle through
options. Canvas publishes toggle and select actions. The widget ABI exposes
image descriptions as text. Canvas needs a matching image atlas entry.

Use `.alert` for urgent messages and `.status` for routine updates. Browser
email validation and live-region announcements are HTML features. Validate
data in the receiving application on every target.

### Media, code and local buttons

```zig
const ui = @import("burin").ui;
const report = [_]ui.Node{
    .{ .image = .{ .src = "/plan-small.png", .alt = "Floor plan", .lazy = true, .href = "/plan.png" } },
    .{ .video = .{ .src = "/tour.mp4", .label = "Tour", .poster = "/tour.jpg", .caption = "Two minutes" } },
    .{ .code = .{ .label = "Response", .text = "{\"ok\": true}" } },
    .{ .action = .{ .id = 1, .label = "Copy link", .active_label = "Copied", .does = .{ .copy = .{ .text = "https://example.org/plan" } } } },
    .{ .action = .{ .id = 2, .label = "Show filters", .active_label = "Hide filters", .does = .{ .toggle = .{ .disclosure = 3 } } } },
    .{ .disclosure = .{ .id = 3, .summary = "Filters", .overlay = true, .children = &.{.{ .text = "Every filter" }} } },
};
```

- An image with `.href` opens that address in a new tab and needs an `.alt`.
  `.lazy` waits until the reader comes near.
- Addresses in `.href`, `.video` and `.audio` are local paths or `https://` with
  a host and a path or query. Anything else returns `error.InvalidPath`.
- `.code` keeps spaces and line breaks. Long lines scroll sideways.
- `.copy` puts its text on the clipboard and shows `.active_label` for two
  seconds. The label stays as it was when the browser refuses.
- `.toggle` opens or closes the disclosure with that ID on the same page or in
  the panel. An unknown ID returns `error.UnknownDisclosure`.
- `.overlay` shows an open disclosure in a box above the page. Escape or a
  press outside closes it, and the press also works without scripts. Escape
  skips an overlay that the current width hides.

An app with either button links `/_burin/navigation-v1.js` on every page, even
without `.navigation`. It then loads no Wasm. Serve it through
`burin.html.navigationAsset`. Without scripts these buttons are hidden, and the
summary still opens its disclosure. Native widgets and canvas omit the buttons,
show media as its label and caption, and open an overlay in place.

### Dense content, forms and choices

Use `.list` and `.list_row` for compact groups, `.badge` for a short label,
and `.divider` between sections. Set `.active = true` on the current link to
emit `aria-current="page"`. Submit buttons accept `.primary`, `.secondary`
and `.danger` variants. Wrap a node in `ui.styled` for local overrides.

```zig
const ui = @import("burin").ui;
const search: ui.Node = .{ .form = .{
    .action = "/search",
    .method = .get,
    .children = &.{
        .{ .hidden = .{ .name = "scope", .value = "all" } },
        .{ .input = .{ .id = 1, .label = "Query", .name = "q", .kind = .search } },
        .{ .submit = .{ .id = 2, .label = "Search", .name = "intent", .value = "search" } },
    },
} };
const choice = ui.responseBlock(10, .{ .options = .{
    .action = "/choose",
    .prompt = "Choose a view",
    .fragment = "choices",
    .options = &.{
        .{ .key = "agenda", .label = "Agenda" },
        .{ .key = "month", .label = "Month" },
    },
} });
```

A GET submission reports native action 2 with a query string. POST remains
the default and reports action 3 with a body. Hidden data is part of the
submission and must be validated by the destination. A textarea accepts
`.value` and `.placeholder`. For sensitive input use `.kind = .password`
inside a POST form. Password defaults and GET passwords fail validation.
The HTML renderer omits edited passwords. Keep credentials out of logs.

`ui.optionCards(first_id, cards)` and `ui.responseBlock(first_id, block)`
take compile-time declarations from `burin.html`. IDs start at `first_id`
and advance through the optional note and each choice button. Radio mode
uses a required select and a separate confirmation control on every target.
A fragment ID wraps the choices in a matching region. For a custom region,
use `.fragment = .{ .id = "choices", .children = ... }`. Use
`ui.web.documentWithOptions` with `.{ .fragments = true }` for server
fragment updates and serve the asset through `burin.html.navigationAsset`.
The Wasm navigation and fragment routers are mutually exclusive.

The application module can raise the default 64 KiB Wasm view capacity by
exporting `pub const views_capacity: usize = 256 * 1024;`. A response larger
than this buffer falls back to a browser navigation. This setting does not
change the per-control edit limit.

See [commands](commands.md) for shared keyboard actions, search, popovers and notifications.
