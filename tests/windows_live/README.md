# Win32 live replacement trial

Build on a Zig 0.17.1 runner from the repository root.

```sh
sh tests/live_modules.sh
sh tests/windows_live/cross-build.sh
```

On an x64 Windows machine, keep the shared `tests/live_refresh/peer.py`,
the Windows test scripts, and the resulting `out/live.dll`, `out/windows-live.exe`
and `out/offer-1.bin` through `out/offer-4.bin`. Supply the local Wasmtime C
API library, with Python 3.11 or newer available. Run from the repository
root and choose an unused results directory.

```powershell
python tests/windows_live/run.py C:\path\to\_wasmtime.dll --results out/trial
```

The harness starts a dedicated TCP peer on loopback port 18906 and validates
six sessions with four replies each. The 1920×1080 scene uses the shared
256-tick input schedule and real Zig behavior modules. Market is scene 0,
transit is scene 1. Controls remain on version 1. Live runs replace behavior
at ticks 32, 96, 160 and 224. Every tick checks generation, migrated call
count and record count. The report also compares record counts across paths.

1. Mode 0 draws records via GDI+ to a bitmap, with Win32 STATIC and EDIT
   controls drawn separately using WM_PRINT.
2. Mode 1 keeps those controls and draws the scene via Direct2D to a D3D11
   WARP texture.
3. Mode 2 renders scene and DirectWrite text together via Direct2D on WARP.

Both controls paths check window focus, selection and draft text. In the default configuration, these are
offscreen software workloads that can run in Session 0. WARP is selected
explicitly. No graphics hardware, interactive desktop, keyboard IME, swapchain
or display timing is required. The CPU draw ends with a synchronous GDI+
flush. The WARP paths wait for a D3D11 completion query. Each CSV records
performance-counter microseconds, with work from tick start through draw
completion, including any blocking exchange. FPS is completed ticks per
elapsed second. Compare these runs only under similar load conditions.

## Remote delivery and hardware trial

Build the pinned fixtures with `LIVE_REMOTE=1 sh tests/live_modules.sh`
and rerun `sh tests/windows_live/cross-build.sh`. On a separate runner
with the same fixture files, start
`zig run tests/live_refresh/peer.zig -- serve out 19301 --remote`. Forward the
Windows loopback port to that peer. Select the DXGI adapter by its
one-based enumeration index (zero selects WARP). For example:

```powershell
python tests/windows_live/run.py C:\path\to\_wasmtime.dll --remote-port 19301 --adapter 1 --results out/remote
python tests/windows_live/report.py out/remote --remote
```

This runs both scenes at 2560×1440 and 3840×2160 across all three modes,
each with control, staged and blocking delivery. Check the peer log for
24 successful four-ack sessions. Check windows.log for the selected adapter.
A requested hardware adapter cannot silently fall back to WARP. Mode 0
always uses GDI+. None of the modes measure display presentation.

Delivery 1 fetches the module on each offer tick. Delivery 2 starts a
worker 32 ticks earlier and fails the trial if the response is late.
The worker only receives the offer and Wasm bytes. Installation and the
96-byte acknowledgement send run on the owner thread in both cases.
Network time includes request and receipt. In staged runs it overlaps
drawing, so never add it to the swap cost. The report counts work over
the 120 and 144 Hz budgets among all 256 ticks. For comparison across
runs, inspect interval and work distributions too. A D3D completion
wait can be affected by driver scheduling and host load.
