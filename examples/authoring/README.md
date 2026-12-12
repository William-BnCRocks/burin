# Burin authoring lab

Signal Bloom is a single concert listing with three art directions. The author
chooses the family and permitted layouts. Zig emits static HTML and SVG. The
browser handles scrolling and the local reservation preview without JavaScript.
The CLI is opt-in and does not add a runtime dependency to Burin.

From the repository root with Zig 0.17.1, run

```sh
zig build author test-author -Dsluice=false -j2
a=zig-out/bin/burin-author
$a sheet > sheet.html
$a preview instrument prefer_inline 320 640 300 > phone.html
$a pin instrument prefer_inline > examples/authoring/pinned.zig
$a find 'grid layout'
$a inspect grid
```

Open the sheet to compare six views and a simulated weather map. The phone
shows 340 visible pixels after a 300 px keyboard. The tablet comparison uses
a 768 × 576 crop. Generate full-size views with `preview`. The pinned module
exports a normal `ui.Event` and a Zig test. Import it beside `event.zig` in
a module with the `burin` dependency. Pass the value to `ui.preview` with a
writer and a view. You can edit the copy and call `ui.verify` again.

Use `find '*'` to list the catalog. Each `inspect` result contains the source
path, usage guidance and a copyable Zig test. The build compiles these files,
including a separate copy of the two dependencies the blueprint example needs.

## Reproduce a layout failure

```sh
$a diagnose inline_row 320 640 300 140 162 16
$a replay c3v1:inline_row:320:640:300:16:140:162:24:12:44
$a explore
```

The label needs 140 px, the action 162 px, the gap 12 px and both insets
32 px together. At 320 px the row falls short by 26 px. The C3 record
identifies the failing node, reports required and available dimensions and
lists feasible rectangles in x, y, width, height order. The replay key includes
the input and policy. A failed fixed pin or preview writes diagnostics to
stderr and leaves stdout empty. Choose a repair explicitly and rerun.

| Policy | Behavior |
| --- | --- |
| `inline_row` | Keep both items on one line or fail. |
| `compact` | Wrap the label alongside the action. |
| `stacked` | Place the action below the label. |
| `prefer_inline` | Try the row first, then allow stacking. |

`explore` checks each policy at every integer width from 280 through 900 at
height 640 with keyboard heights 0 and 300. Pin verification uses 320 × 640
with and without the keyboard, 768 × 1024 and 1440 × 900. These are geometry
checks. The sample reserves 10 px per printable ASCII cell in the bar and
a minimum 44 px target. The generic diagnostic accepts pixel measurements.
Font substitution, long Unicode poster copy, zoom and browser accessibility
still need visual or platform review. The poster can scroll independently.

## Model trials

```sh
$a brief
$a brief example
$a accept response.txt > examples/authoring/pinned.zig
$a score runs.jsonl
$a brief choice
$a pick 2
```

The paired prompts differ by a worked Zig example. Save one response without
Markdown. The bounded decoder accepts an inferred or typed Event literal in
the requested field order with the exact brief copy. It reads up to 4096 bytes
and emits canonical Zig from known values. It never executes model text.
See the [scoring protocol](bench/README.md) for the JSONL schema.

The separate choice task gives the model only art direction. IDs 1, 2 and 3
select editorial, instrument and gallery with `prefer_inline`. Use `pin`
directly when a family is required. A valid selection alone says nothing about
whether a model followed the brief or made a good design choice.

## Weather layer isolation

`burin-author layers` replays 120 frames with changes to time, data, viewport
and input. Each layer declares its dependencies. The reference renderer
rebuilds all six SVG fragments every frame. The isolated path retains clean
fragments and compares bytes against the reference on every frame.
Inspect the per-layer counts before changing the dependency sets. These counts
measure CPU generation work. They do not measure presentation time or GPU FPS.
