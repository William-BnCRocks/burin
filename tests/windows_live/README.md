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

Both controls paths check window focus, selection and draft text. These are
offscreen software workloads that can run in Session 0. WARP is selected
explicitly. No graphics hardware, interactive desktop, keyboard IME, swapchain
or display timing is required. The CPU draw ends with a synchronous GDI+
flush. The WARP paths wait for a D3D11 completion query. Each CSV records
performance-counter microseconds, with work from tick start through draw
completion, including any blocking exchange. FPS is completed ticks per
elapsed second. Compare these runs only under similar load conditions.
