# Script-free site studies

These are independent visual studies of three specific public views. All generator logic, tests and trace analysis are Zig. Each page runs from disk and uses native HTML, CSS and inline SVG. There is no Wasm loader, JavaScript runtime dependency, external font or network fetch. A content security policy disables scripts. The inspector embeds only local pages in sandboxed frames.

## Run on a build runner

```sh
zig build site-studies -Dsluice=false -Doptimize=ReleaseFast
zig test src/study_pages.zig
zig test scripts/study_trace.zig
```

Open `zig-out/web/studies/index.html` with the three adjacent files intact. Each pair renders the same document at 1440 × 960 and 390 × 844. Use the page title to open a standalone view at the current window size. For performance work, run one standalone page at a time. The inspector deliberately renders six views.

## Reference and scope

| Reference view | Reconstruction and checks |
| --- | --- |
| [Earth, surface wind over the Atlantic](https://earth.nullschool.net/#current/wind/surface/level/orthographic=-25.00,25.00,400) | Orthographic projection with real coastlines. Burin segment geometry contributes to a fixed illustrative wind field. Zig traces the streamlines. CSS animates the dashes. Open **earth** to pause, change color visibility or toggle the graticule. The projection is fixed and the wind is illustrative. |
| [Stripe homepage](https://stripe.com/) | Burin's grid solver positions the header, editorial type, actions and customer strip. The folded ribbon uses layered SVG gradients, masks and textures. Try the navigation menus, mobile menu and local demo links. The copy is adapted. Sign-in and payment processing are outside this study. |
| [Can I use, CSS Grid Level 1](https://caniuse.com/css-grid) | A captured subset of 16 browser families. Burin Etch computes the matrix and emits semantic headings and buttons. Select a browser group, filter to current releases or gaps, open a cell with Enter, dismiss with Escape and change the notes tab. The support and usage figures are frozen. |

The desktop reference captures guided the visual comparisons. Mobile layouts are adaptations. No reference screenshot is embedded in a generated page. These examples exercise the HTML export path. They do not establish WebGL speed or parity with the source sites' applications.

The [Natural Earth coastline dataset](https://github.com/nvkelso/natural-earth-vector/blob/master/geojson/ne_110m_coastline.geojson) is [public domain](https://www.naturalearthdata.com/about/terms-of-use/). Inland linework is approximate. Browser support data is an adapted excerpt from Alexis Deveria and the [Can I use contributors](https://caniuse.com/ciu/about), licensed under [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/).

## Measure browser composition

Use a new browser profile and one window. Set `CHROME` to the browser executable. For example, from the repository root on a Unix runner run

```sh
"$CHROME" --headless --enable-gpu --no-first-run --disable-background-networking \
  --disable-javascript --user-data-dir="$(mktemp -d)" --window-size=1440,960 \
  --trace-startup=viz,cc,benchmark --trace-startup-format=json \
  --trace-startup-duration=7 --trace-startup-file="$PWD/zig-out/earth.trace" \
  "file://$PWD/zig-out/web/studies/earth.html"
```

Close the dedicated browser after the trace finishes. Run `zig run scripts/study_trace.zig -- zig-out/earth.trace`. Repeat with `stripe.html`. Use the renderer metadata to confirm hardware acceleration. Keep the browser, device, window size and motion settings fixed when comparing revisions.

The reader discards the first second of complete Chrome `Display::DrawAndSwap` events, sorts timestamps, reports intervals per elapsed second and computes the nearest-rank 95th percentile interval. It rejects multiple compositor threads and short samples. Swaps measure browser composition, including scheduling. They do not measure physical presentation, GPU shader time or network loading. The static grid page has no continuous animation to time.
