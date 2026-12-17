# Apple live update trials

Run these tests on a Mac with Metal and Xcode. Use an isolated loopback peer
with the four offers configured for this benchmark. Collect its output in a
fresh log per invocation so the auditor can check every acknowledgement.

The harness expects a directory containing `live.h`, `live_socket.c` and either
`liblive.a` for arm64 macOS or `liblive-wasm-ios.a` for the arm64 simulator. The
desktop trial loads Wasmtime from a path supplied by the operator. The
simulator uses the wasm3 interpreter linked into the target archive. It does not load a
desktop runtime.

From the root of the checkout, set `LIVE_DIR` to that directory and `LIVE_PORT`
to the loopback peer port. The default port is 18904. Set `RESULT_DIR` to a
writable directory outside the source tree for the compiled probe.

```sh
export WASMTIME_LIBRARY=/absolute/path/to/libwasmtime.dylib
bash tests/apple_live.sh mac full >mac.csv
python3 tests/apple_live.py mac.csv mac-peer.log >mac-summary.csv

# Supply the UDID of a dedicated booted iPhone Simulator.
export SIMULATOR_ID=...
bash tests/apple_live.sh ios full >ios.csv
python3 tests/apple_live.py ios.csv ios-peer.log >ios-summary.csv
```

For a short check, substitute `pilot` for `full`. This runs a single uncapped
baseline/live pair. The audit script expects the full matrix.

## What is measured

Each trial runs 256 deterministic frames. Scene 0 is the market and 1 is the
transit map. The current desktop targets are 1920×1080, 2560×1440 and
3840×2160. The simulator uses the device's native pixel dimensions in landscape.
The same record stream is drawn in each tier.

* Tier 0 draws Burin rectangles and segments through Core Graphics and uses
  real AppKit or UIKit labels for the current selection and value.
* Tier 1 draws the canvas with Burin's Metal shader and draws the same native
  labels into the completed frame.
* Tier 2 draws just the canvas with Metal. It omits the native label overlay.

The GPU path waits for completion. Desktop uses shared linear backing. The
simulator requires a private texture and includes the extra readback blit.
The simulator runs on the host GPU and does not measure an iPhone's hardware.
All paths render **offscreen**. Display refresh, scanout, network conditions
outside loopback, and user input latency are outside this measurement.

The no-offer trial starts the same runtime and advances all ticks without
sending offers. The live trial includes a synchronous loopback exchange at
ticks 32, 96, 160 and 224. Each invocation validates the call count and current
generation. The Python audit verifies the peer log if supplied, compares
instance counts across tiers, checks sampled pixels across request rates and
requires a visible change on the first offer. Samples are a deterministic
subset, not full-frame comparison. Only use peer logs from the same run.

Raw times are monotonic nanoseconds relative to the trial start, except for
`wall` and `gpu`, which are durations. A rate of 0 means uncapped. Service time
spans the start of the tick through the completed render, including the live
exchange. Wall throughput includes sampling and pacing. At 120 or 144 Hz,
`work_miss` counts service times longer than a frame budget and `slot_miss`
counts draws completed after the next scheduled slot. The latter includes
scheduler jitter and backlog. The harness retains every frame for comparison.
A late frame can therefore affect more than one slot. Compare the two counts
before attributing a miss to the renderer.
