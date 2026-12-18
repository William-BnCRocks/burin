# Pocket atlas

[slides.zig](slides.zig) draws three flags from colored columns. One clock drives
the images, captions and dots in the same order. The array lengths and clock
count come from `images.len`. Only the dots set `.initial = 0`. Keep interactive
content such as **Study tip** outside the overlapping layers.

From the repository root with Zig 0.17.1 and Node available, run

```sh
zig build navigation "-Dcomponent-app=examples/slides.zig" -Dout-dir=slides "-Dbase-path=./" -Dsluice=false -j1
zig build verify-wasm "-Dcomponent-app=examples/slides.zig" -Dsluice=false -j1
zig build components "-Dcomponent-app=examples/slides.zig" -Dsluice=false -j1
```

Open `zig-out/slides/index.html` directly. The generated stylesheet advances
every six seconds with a 400 ms fade. Choose a dot to restart from that flag.
Choosing the same flag again after the show has moved on restarts it too.
Tab reaches the checked dot, arrow keys choose another flag, and the show holds
while a dot has keyboard focus. Reduced motion disables cycling and fades.
Slides never change the URL or claim fragment IDs.

Each slide group carries `data-burin-layer` set to `clock`, `images`,
`captions` or `dots`. The clock also carries `data-burin-clock="count,interval"`.
A host that shows one step sets `animation: none` and `--burin-step` to a
zero-based index on the clock, then checks a dot radio for that index. Radio
values `2n` and `2n + 1` both select step `n`. Visibility, tab order and dot
emphasis then follow that step. `--burin-fade` sets the fade duration.

The slideshow requires a browser with CSS `:has()` support. It works with
scripts disabled. The navigation build also includes the standard Wasm router.
Native hosts render ordinary groups of stripes, titles and labels. They have
no clock, overlapping layers or slide controls. Without styles the document
shows the captions in reading order and the study link still works.

## Chromium check

With Python Playwright and its Chromium available, run

```sh
python3 tests/component_slides.py
```

For an existing system browser use `CHROME=/usr/bin/chromium python3 tests/component_slides.py`.
The test opens the generated file with scripts disabled and serves the same
build through Playwright routing for the Wasm check. It measures layer bounds
and opacity at 390, 768 and 1440 pixels. It seeks just before a clock tick and
lets Chromium advance it, including after a flag is chosen twice. It pins steps
the way a host would and checks keyboard order. The Wasm comparison alone
cannot verify browser layout, motion or keyboard input.
