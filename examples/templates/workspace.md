# Workspace template

[workspace.zig](workspace.zig) is a two-page field journal: a heading, page links and a
note form, then the page's entries. It uses only `@import("burin").ui`, so you can copy
the file into any project that depends on Burin and own it from then on. It needs no
HTML, CSS or JavaScript of your own.

## Build and serve

From a Burin checkout with Zig 0.17.1:

```sh
zig build navigation components -Dcomponent-app=examples/templates/workspace.zig -Dsluice=false -j2 --prefix zig-out/journal
python3 -m http.server 8765 --bind 127.0.0.1 --directory zig-out/journal/mail
```

Visit http://127.0.0.1:8765/ and http://127.0.0.1:8765/sites.html. The same command
installs the native library in `zig-out/journal/lib` and its header in `zig-out/journal/include`.
Use a fresh `--prefix` for each app. The form posts to `/notes`, which a
static host can't save. Point `action` at your own endpoint.

## Copy

1. Copy `workspace.zig` into your project and import Burin as the `burin` module.
2. Rename `app.name`, the routes, the palette constants and the entries.
3. Keep `pub const app: ui.App`. The build reads only that declaration.

## Change

Everything is ordinary Zig data in the file:

* **Palette and spacing.** `moss`, `bark`, `lichen` and `space` are plain constants. `app.tokens`
  and `app.styles` set the outer padding, gaps, minimum heights and radii explicitly, so
  changes to Burin's defaults don't move the layout.
* **Pages.** Add a `Route` with its own `id` block, for example `.id = 30`, and add a
  `page(...)` call. Then give `controls` a third link at `here.id + 5`. Each page derives
  IDs from its own block, so the controls are declared once and still get distinct IDs.
  A clash fails the build with `error: InvalidId` before any pages are written.
* **Placement.** `page` places the controls beside the content in a start track of
  240 to 320 units. Below 720 units the row collapses into a single column with the
  controls on top. To move them, replace the `ui.arrange(...)` line in `page`:

  | Placement | Line after `.{ .heading = heading },` |
  | --- | --- |
  | Beside (as shipped) | `ui.arrange(.{ .collapse_below = 720, .tracks = ... }, .{ .row = &.{ controls(here), .{ .column = content } } }),` |
  | Above | `controls(here), .{ .column = content },` |
  | Below | `.{ .column = content }, controls(here),` |
  | Omitted | `.{ .column = content },` |

  To put them beside the content on the end side, swap both the row children and the two
  tracks. On narrow screens they then stack below the content.
  Keyboard and reading order follow source order: heading, links, note field,
  button, then entries. In "below" the entries come first.
  You can lay out each page differently by giving `page` a second composition or building its `ui.Page` inline.

## Remove

* Delete a page by removing its `Route`, its `page(...)` call and its link in `controls`.
* Drop the form by deleting the `.form` node. The links stay.
* Drop all controls with the "Omitted" line above. `controls` and `link` then go unused
  and can be deleted.

## Limits

* Each page owns its own note field, so a draft does not carry over when you switch pages.
* `app.name` is still shown above the page in this Burin version. It is expected to become
  metadata only, which would leave the page heading as the top visible heading.
