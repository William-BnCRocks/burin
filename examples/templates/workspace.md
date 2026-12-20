# A workspace you can copy

[workspace.zig](workspace.zig) is an editable field journal with two pages, links,
a checklist and a set of entries. Copy the file into a project that imports
Burin. Its `page` and `controls` functions are ordinary Zig functions. They belong
to the example. You can rename or delete them.

## Run it

From the Burin checkout with Zig 0.17.1, build the website and native library
from the same file.

```sh
zig build navigation components -Dcomponent-app=examples/templates/workspace.zig -Dout-dir=journal -Dsluice=false -j2 --prefix zig-out/field
python3 -m http.server 8765 --bind 127.0.0.1 --directory zig-out/field/journal
```

Open [Today](http://127.0.0.1:8765/) and follow **Sites**. Both pages work on
a static host with scripts disabled. With Wasm loaded, follow a link and use
Back to try client navigation. The native library and C header are in
`zig-out/field/lib` and `zig-out/field/include`. See the [host guide](../navigation.md)
for mounting the same app on desktop or mobile.

## Export a portable copy

```sh
zig build preview-bundle verify-wasm "-Dcomponent-app=examples/templates/workspace.zig" -Dsluice=false
```

This checks both routes against the Wasm renderer and writes
`zig-out/preview/preview.zip`. Extract the entire archive to keep links and
styles together. Open `index.html` to read the static pages or serve that
directory over HTTP to use client navigation. The editable source is in
`source/workspace.zig`. Rebuild after editing it. Other templates that import
local files also need those files copied separately.

## See three widths at once

```sh
zig build etch-preview-serve "-Dcomponent-app=examples/templates/workspace.zig" -Dsluice=false
```

Open the printed address. Expand **Field checklist** in one pane, then choose
**Sites** in another. All three panes share the disclosure state and route.
The 390-pixel pane puts controls above the entries. The 768- and 1440-pixel
panes put them alongside. This [development tool](../etch_preview.md) uses
Wasm and a browser adapter. The ordinary site above still works without them.

The web checklist can collapse. Native widgets and canvas currently keep
the checklist expanded. Use a column of text for an always-open checklist
on every target.

## Move the controls

By default the controls sit beside the entries in a track 240 to 320 units
wide. Below 720 units they stack above the entries. To use a different layout,
replace the `ui.arrange(...)` line inside `page` with one of these expressions.

| Placement | Replacement after the heading |
| --- | --- |
| Above | `controls(here), .{ .column = content },` |
| Below | `.{ .column = content }, controls(here),` |
| Omit | `.{ .column = content },` |

To put the controls on the right, swap both the tracks and the children of
the row. They then follow the entries on narrow screens. Reading and keyboard
order follow the tree. For different layouts on the two pages, write either
`ui.Page` inline. A page without any links still has its own URL.

## Change the design

- Edit the colors and spacing at the top of the file. The hover rule applies
  to web links. Keyboard focus keeps its own outline.
- Replace the `.heading` node with your own row, logo, links or other controls,
  or remove it entirely. The app name supplies metadata.
- To add a page, give its `Route` a free block of IDs such as 30, add a
  `page(...)` to `app.pages`, then add a link with `here.id + 3` in `controls`.
  The existing links use offsets 1 and 2. Burin rejects duplicate control IDs.
- To start with a blank page, keep `name`, `pages`, one page's `path` and
  `title`, and an empty `children = &.{}`. All styles and tokens are optional.
