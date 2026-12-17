# Compose responsive tracks in Zig

Run `zig build navigation -Dcomponent-app=examples/tracks.zig` and serve
`zig-out/mail`. The [proof room](tracks.zig) uses a 180-unit rail, a flexible
list, a double-weight detail area, and a nested content-sized editor label.
The list has its own minimum and maximum. At 699 logical pixels the row
becomes a column and all its content flows down the page.

Use `ui.arrange(layout, node)` on any row or column. Each track describes
one child. Use `.{}` for content, `.{ .fixed = 160 }` for a fixed extent, or
`.{ .weight = 2 }` for a share of the remaining space after gaps. Positive
weights are relative to their siblings. Set `.min` and `.max` independently.
For runtime trees, `ui.arrangeRuntime(layout, &node)` borrows the node
and track slice. Keep both valid for the tree's lifetime.

A row divides width. A column divides height, so give it a bounded height
with `.height = .{ .fixed = 420 }` or `.height = .viewport` for a screen.
On the web, `.scroll = true` makes a bounded group scroll independently.
The native draw path keeps overflow reachable through the page scroller.
Set `.collapse_below` on each group that should stack for narrow viewports.
Omit tracks to retain natural sizing. Layout and visual style can wrap
each other. When nested wrappers both specify layout, the outer one wins.

The default workspace takes the available width. A reading column can set
`App.max_width`. A persistent panel stacks below the page unless the app
chooses a `panel_width`, with optional `panel_side = .start` and
`panel_collapse_below`. These settings only govern the persistent page
shell. Compose the rest of the UI from as many rows and columns as needed.
