# Layout and scrolling from one Zig tree

[Proof room](tracks.zig) uses a fixed rail, a constrained queue and a flexible proof. Change the number of children and tracks together. Every row and column can have its own rules.

```zig
ui.arrange(.{
    .height = .viewport,
    .collapse_below = 560,
    .tracks = &.{ .{ .weight = 1, .min = 160, .max = 320 }, .{ .weight = 2 } },
}, .{ .row = &.{
    ui.arrange(.{ .scroll = true, .scroll_id = 10 }, .{ .column = index_items }),
    ui.arrange(.{ .scroll = true, .scroll_id = 20 }, .{ .column = document_items }),
} })
```

Here `index_items` and `document_items` are Zig node slices. Keep the children in reading order. Below 560 logical units the row stacks vertically. Omit the breakpoint to keep the row. Use `.{}` for a content-sized track, `.{ .fixed = 80 }` for a fixed track, or a positive weight for a share of the remaining space. A track that reaches its maximum releases the rest to its siblings.

Give a scrolling region a height budget, either through its parent or directly with `.height = .{ .fixed = 240 }`. A region with room to grow may never overflow. Scroll IDs are optional. Use distinct nonzero IDs when panes can change order. Avoid assigning identity by the current index of a sorted list.

For runtime trees, `ui.arrangeRuntime(layout, &node)` borrows the node and its track slice. Keep both alive for the tree's lifetime. Rows divide width and columns divide height. Omitting tracks keeps natural sizing. Layout and visual style can wrap each other. The outer layout wins when both wrappers specify one.

The workspace uses available width unless you choose `App.max_width`. A persistent panel stacks below the page unless the app sets `panel_width`, with optional `panel_side = .start` and `panel_collapse_below`. These options only affect the persistent page shell.

## Run the same component app

```sh
zig build navigation -Dcomponent-app=examples/tracks.zig -Dout-dir=proofs -Dbase-path=./ -Dsluice=false
zig build components -Dcomponent-app=examples/tracks.zig -Dsluice=false
```

The first command generates HTML and the client navigation bundle. Native HTML scrolling works with scripts disabled. The second builds the widget library. Rebuild it together with the current host. The host reads layout metadata alongside the element stream and measures platform controls before allocating tracks.

For a custom draw loop, keep one `ui.draw.ScrollState` per mounted view alongside the app state. Pass its address to both `ui.input.Input.scroll_state` and the final argument of `ui.draw.drawWithScroll`. Redraw after input and resize. Query `scrolls.get(10)` for the first pane or `scrolls.get(0)` for the page. The older `drawScrolled` entry point accepts a single page offset.
