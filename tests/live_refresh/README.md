# Live Etch replacement matrix

Build once from the repository root with Zig 0.17.1 and
`sh tests/live_modules.sh`. The fixture includes four golden Etch v2
offers for locally approved Zig Wasm revisions. Only the offer and
acknowledgement travel over the wire. This measures a change of running
behavior with preserved state, excluding code download and approval.
The fixture fixes a route and schedule for reproducibility. Production
connections must negotiate the stream and use the reliable receiver.

For native targets run `sh tests/live_refresh/native.sh linux` (or
`mac`, `ios`, `android`). Mobile builds require the optional bundled
interpreter backend and WASM3_DIR pointing at wasm3 v0.5.0. Start
`python3 tests/live_refresh/peer.py out 18904` in a second terminal
(18905 for GTK). Windows and Chrome launch their own peers.

- [GTK](../gtk_live/README.md)
- [AppKit and UIKit](../apple_live.md) with LIVE_DIR=out
- [Android](../android_live/README.md)
- [Win32](../windows_live/README.md) includes the Windows build step

The Linux CI smoke test starts its own loopback peer. Run
`python3 -B tests/live_refresh/check.py /absolute/path/to/libwasmtime.so`
after building the Linux library. It checks a damaged offer, both scenes,
all 1,024 control and live ticks, and eight exact replies.

For 120 and 144 Hz, count misses against 8.33 and 6.94 ms respectively.
Report the renderer, resolution, sample count and timing boundary. GPU
completion, a window callback and a submitted canvas measure different
events. Keep the paired controls and avoid inferring scanout from them.

## Chrome

Run the shared fixture builder and ask the Etch peer for four replacement
offers. The browser harness expects `out/workload.wasm`, `out/policy.wasm`,
`out/live-1.wasm` through `live-5.wasm`, and four 96-byte `out/offer-N.bin`
packets. Only the harness uses JavaScript. The application workload and
the five behavior revisions are compiled Zig.

From the project root, on a machine with Chrome and a hardware GPU, use
Python 3.11 or later in an isolated environment.

```sh
sh tests/live_modules.sh
python -m pip install playwright websockets==15.0.1
python tests/live_refresh/run.py --results zig-out/live-refresh
python tests/live_refresh/report.py zig-out/live-refresh > zig-out/paired.json
```

Use a fresh directory per run. For a quick check pass
`--scenes 0 --widths 1920 --rates 0`. Use `--headed` for a windowed run.
The server binds to loopback and serves only the selected fixture assets.
Each live trial uses one WebSocket. The harness asks for the next offer
at ticks 32, 96, 160 and 224. Each binary frame is a real multiplexed
Etch packet. The host validates the route, pre-approves compiled modules
and activates through BurinWasmSession. The peer checks all bytes of the
acknowledgement, including generation and CRC, before confirming the step.
The text requests and confirmations belong to the test harness.

Market tape and transit atlas use the original 256-tick input schedule
shared with the other live trials, with x = 7t mod 1001 and y = 19t mod
1001. Both controls and live trials execute the behavior module. Controls
remain on revision one. The semantic path projects boxes and segments
into retained SVG with Burin DOM labels and button. Hybrid uses the same
semantic controls plus the production WebGL island. GPU-only draws the
same instance stream without DOM patches. At every replacement, the
semantic label must change when present. After timing, the harness also
draws the previous and new selections at the same tick, comparing SVG
markup or full framebuffer bytes. The report checks that proof hashes
match across rates and between both GPU paths on this device.

The manifest identifies the browser, compositor and asset hashes.
The per-case files retain every timing, the offer and acknowledgement
costs and proof hashes. Screenshots capture the last proof frame for
the first requested rate. One sweep gives one sample per configuration.
Repeat sweeps before attributing small differences to a particular mode.

- Work includes Wasm selection, record generation, projection and timer
  submission. It excludes the live exchange. GPU queries cover only the
  draw and upload. The peer exchange includes two socket turns and disk
  persistence of the acknowledgement.
- Rate 0 is uncapped. The paced runs use absolute deadlines and catch up
  without skipping ticks. Late samples measure time from scheduled start
  through submission. Over-budget counts include activation and socket
  waits. Throughput includes a final pixel fence or layout read.
- Display callbacks are sampled separately from submissions. Timers can
  coalesce or run late. Chrome can present fewer frames than the workload
  submits. Neither measure certifies physical presentation.


## Preparing a replacement ahead of its deadline

Use a separate directory for paired live runs. These runs alternate
blocking-first at 120 Hz and staged-first at 144 Hz.

```sh
python tests/live_refresh/run.py --prestage --widths 2560 3840 --rates 120 144 --results zig-out/staged
python tests/live_refresh/compare.py zig-out/staged
```

The staged path asks for one offer 32 ticks ahead and prepares it on
arrival. It still commits at the original tick. An offer that arrives
late blocks that tick. Each acknowledgement is sent immediately after
activation. The next offer waits for peer confirmation, and the final
confirmation must pass before results are accepted. Rendering never
depends on an unconfirmed subsequent offer. The benchmark compares
the labels, record totals and same-tick SVG or GPU hashes across both
variants. The final confirmation drain is outside the timed loop.

In these paired results, `prepareMs` covers packet validation and
candidate preparation. `activationMs` covers activation and encoding the
acknowledgement. `exchangeMs` is time spent on the scheduled boundary,
including any wait for readiness and, in the blocking case, the peer's
confirmation. These timings exclude the draw. `lateSwaps` checks the
entire submission against its deadline at those four ticks.
