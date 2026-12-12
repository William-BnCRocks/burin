# Steward inbox studies

Run from the repository root with Zig 0.17.1 and open the resulting file in
a browser with CSS container queries.

```sh
zig run examples/authoring/studio.zig -j2 > /tmp/steward.html
zig test examples/authoring/studio.zig -j2
```

The standalone entry point uses only the standard library. It bypasses the
repository build graph, so the build option `-Dsluice=false` is unnecessary.
The public `sheet(writer)` function emits the same complete HTML document.
All artwork is inline SVG. The mail, folder counts and saved reply are fixed
examples. Scrolling is native and no account, network or script is involved.

## Reading the sheet

The captions give maximum width and fixed height in CSS pixels. Narrow the
browser to compare how the same conversation adapts inside each frame.

| Study | Maximum frame | What to inspect |
| --- | --- | --- |
| Desktop | 1240 × 684 | Project rail, selected conversation and cover proof |
| Tablet | 828 × 600 | Two panes with shortened preview lines |
| Phone inbox | 384 × 600 | Sender, timestamp and three unread markers |
| Keyboard | 320 × 640 | Saved reply above 300 px of simulated keyboard space |
| Long copy | 384 × 640 | Scroll to the attachment to see the filename wrap |

The desktop rail disappears below 1024 px. Below 680 px both multi-pane
studies keep the conversation. The dedicated phone inbox keeps the list.
The long subject and attachment name can wrap anywhere. Only list previews
and list subjects use ellipses.

## Fit checks

The generator validates the fixtures before writing. The test sweeps each
frame from 280 px through its maximum width, reserving 400 px for paired
reading panes and 280 px for single panes. Vertical budgets include a 64 px
header, 144 px of reading space and 112 px for the reply when present.
Negative cases cover insufficient width, excessive keyboard height and a
fully obscured viewport. A second test compares two renders byte for byte
and checks the specimen count and common active or external markup.

These checks model layout budgets. They do not measure rendered glyphs,
scrollbars or OS keyboard behavior. Review line breaks, zoom and scrolling
with the target browser and system fonts.
