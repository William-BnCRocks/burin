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

## Remote native delivery

For remote trials build the same five Zig variants on a trusted runner.
Run these commands instead of the resident build above.

```sh
LIVE_REMOTE=1 sh tests/live_modules.sh
sh tests/live_refresh/native.sh linux
```

Use the desired native target in the second command. Rebuild the library
when changing modes. The remote library embeds revision one and four
SHA-256 digests. Only the sender needs the four replacement files at
runtime. Do not ship the entire build folder to the receiver.

On a second runner with the matching fixture output, run
`python3 tests/live_refresh/peer.py out 19301 --remote`. Forward the
receiver's loopback port to this listener through SSH. Follow the host
instructions above, using one peer log per matrix. Check the expected
number of complete four-ACK sessions against the output of the sender.
The forward, proxy hops and any queueing contribute to transfer time.

The fixture uses a dedicated Etch v2 reliable stream. A one-byte harness
request elicits a single record with a 32-byte BUR1 offer followed by
1–65536 bytes of Wasm. The length and CRC cover the extended payload.
The receiver checks the route, sequence, offer and local pin before
loading the bytes. Each reply is the standard 96-byte BUA1 packet.
The extended payload is specific to this benchmark. Existing production
selection-only channels keep their original contract. The workload
modules are tiny, about 460 bytes each. Larger download times, module
authorisation and production distribution are outside this experiment.

For a native Zig sender instead of Python use the two-session smoke trial.
Build it with `zig build etch-replacement-peer -Dsluice=false` on the sender
and run `zig-out/bin/etch-replacement-peer deliver out 19301`. Connect from
the Linux receiver with the forward in place.

```sh
cc -O2 -Iout tests/live_refresh/smoke.c out/live_socket.c out/x86_64-linux-gnu.a \
    -lm -ldl -pthread -o out/dual
out/dual "$WASMTIME_LIB" 19301
```

The sender must report both scenes at generation five. This proves direct
exchange between two native processes with the same fixed workload.

### Recovery under delayed delivery

Run `python3 -B tests/live_refresh/recovery.py ci "$WASMTIME_LIB"` after
the remote Linux build. To include real network traffic use
`python3 tests/live_refresh/recovery.py serve 19304` on the peer and
`python3 tests/live_refresh/recovery.py run 19304 "$WASMTIME_LIB"` on
the receiver through a separate forward. Start with a fresh peer.

Each session rejects a truncated record, invalid CRC and the wrong module
with valid CRC, reconnecting without resetting the VM. The peer then
delays the first good response by 350 ms. From the scheduled swap tick
onward the receiver polls once per tick, continuing to execute the
previous generation until the bytes arrive. It verifies all 256 calls,
generation transitions and four acknowledgements. This test times CPU
scene generation only. A deferred update can still meet its frame deadline.
The strict rendering trials separately measure fixed-tick activation.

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

`late`, `lateSwaps` and GPU queries end at submission or draw completion.
`minCallbackRatio` is the smallest ratio of observed browser callback
frequency to requested tick rate across the trials in each group. For
example, 60 Hz callbacks at 120 ticks per second give 0.5. Even a ratio
of 1 or higher cannot establish physical presentation. The `presentation` entry records `measured: false`, the headed
flag and renderers. Headless callbacks are not tied to a display. Run
`python3 -B tests/live_refresh/compare_offline.py` to check this summary
on synthetic 1440p and 2160p results without a browser.

In these paired results, `prepareMs` covers packet validation and
candidate preparation. `activationMs` covers activation and encoding the
acknowledgement. `exchangeMs` is time spent on the scheduled boundary,
including any wait for readiness and, in the blocking case, the peer's
confirmation. These timings exclude the draw. `lateSwaps` checks the
entire submission against its deadline at those four ticks.

## Delivering the Wasm over a separate connection

Build the fixture once on a trusted runner. Provision digests through
the build artifact channel before opening any update connection. Do
not obtain the allowlist from the running peer. Python websockets 15
is needed on both runners. In the trusted build directory run

```sh
python tests/live_refresh/web_peer.py out --pins > out/pins.json
```

Copy only pins.json, policy.wasm, workload.wasm and live-1.wasm into
a clean client output directory. Use the same repository revision on
both hosts. The sender needs the four offers and live-2.wasm through
live-5.wasm in its output directory. Start the sender with

```sh
python tests/live_refresh/web_peer.py out
```

Forward loopback port 27381 from the client to the sender with SSH.
The browser runner uses a separate local HTTP origin on port 27382.
Both listeners are restricted to IPv4 loopback. Then run on the client

```sh
python tests/live_refresh/run.py --prestage --remote-port 27381 --widths 2560 3840 --rates 120 144 --results zig-out/delivery
python tests/live_refresh/compare.py zig-out/delivery
```

In this mode each offer contains the 32-byte selector followed by
the actual Wasm module. The receiver bounds the module at 64 KiB and
checks the CRC, exact route, sequence, selector and independent SHA-256
pin before compiling. Only the known view slot is replaced. Every
96-byte receipt is checked at the peer. Each event reports the module
size, digest, verification and asynchronous compilation time, including
browser scheduling. Chrome can reuse compiled code across trials.

The blocking case fetches, prepares and confirms each change on its
scheduled tick. The staged case primes the first update before the
timed loop and requests later revisions immediately after the previous
receipt is confirmed. An unready candidate invalidates the run, never
delaying the scheduled commit or substituting a different tick. The
final receipt is checked after timing. The results compare render-loop
costs. Include the first delivery's arrival and preparation times when
assessing startup. This is a benchmark for a fixed set of trusted,
terminating fixtures. It does not authorize arbitrary remote modules.

The summary reports p95 startup from session creation through the
first scheduled tick, including socket connection, warm-up draws and
initial priming. Priming covers transfer, validation, compilation and
preparation of revision two in the staged trial. The final receipt drain
is separate. Revisions three through five arrive while earlier revisions
continue rendering. Record the connection topology alongside these
numbers because a forwarded connection can add multiple transport hops.

### Paired full-scene preparation trial (Linux)

Run `sh tests/live_refresh/scene.sh /path/to/libwasmtime.so` from the root.
This replaces the generated files in `out/`. Regenerate the normal fixtures
with `sh tests/live_modules.sh` before other trials. Only this mode raises
the artifact cap to 128 KiB. It includes the market and transit scene
generator in each revision and verifies every 128-byte draw record against
native Zig, as well as checking state continuity and all peer ACKs.

Both lanes prefetch identical pinned modules over loopback TCP. The control
prepares on the owner at the target tick. The worker lane snapshots on the
owner, prepares on the socket thread and consumes the job after READY.
A late preparation leaves the old generation live until the next eligible
tick. In `out/scene.csv`, worker 0 is the control, worker 1 is background
preparation. The lanes alternate order by rate across 1440p and 2160p.
The summary counts absolute CPU deadline misses on the first 256 ticks of
each trial, deferred activations, target deadlines met and p95 owner time in
the successful exchange call. A swap meets its target when the new generation
runs on the requested tick and that tick finishes by its deadline.
A synchronous swap can start on its target
tick and still stall later ticks. Draw verification counts toward the CPU
deadline. The trial measures neither display scanout nor GPU time.
