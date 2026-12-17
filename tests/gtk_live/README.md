# GTK live replacement trial

Use the shared desktop fixture build to generate `out/live.h`,
`out/live_socket.c` and `out/x86_64-linux-gnu.a`. Start a dedicated
copy of the shared offer peer on loopback port 18905 with the same four
offers. Use a dedicated GTK 3 display with at least 1920×1152 pixels, scale
1, OpenGL 3.3 or later and development packages for GTK 3 and libepoxy.
Set WASMTIME_LIB to the absolute path of the Wasmtime shared library.

```sh
sh tests/gtk_live/run.sh
python3 tests/gtk_live/report.py out/gtk-live
```

The 1920×1080 scene runs for 256 frame-clock ticks per process. Scene 0
is market and scene 1 is transit. Each rendering path has an unchanged
control and a live variant with four real TCP offers at ticks 32, 96, 160
and 224. Check the peer log for six sessions with four verified replies
each. Each frame checks its generation, draw count and migrated call count.

* Mode 0 uses GTK labels, a selected entry and a Cairo drawing area.
* Mode 1 retains GTK controls and draws the scene inside a GtkGLArea.
* Mode 2 draws both scene and labels in the GL surface. Cairo rasterizes
  label text into a texture. No GTK entry is present in this path.

The two GTK control paths check selected text, selection range and GTK
window focus target on every tick. Use a dedicated display to avoid losing
the primary selection to another window. These checks do not drive an IME.

Times use a monotonic clock in microseconds. The work interval starts at the
GTK tick and ends at after-paint, including the complete blocking exchange
when applicable. The GL paths call glFinish before returning from render.
Throughput is 256 divided by elapsed seconds from first tick to final
after-paint. Frame intervals exclude the first sample. Neither measurement
establishes hardware scanout or input-to-photon latency. Record the renderer
reported on stderr, especially on Xvfb where Mesa may use a software backend.

## Remote matrix

With the remote Linux library built and port forwarded as described in
[the shared guide](../live_refresh/README.md), run on a display at least
3840×2232 with scale 1. The peer owes twelve verified sessions.

```sh
LIVE_PORT=19301 sh tests/gtk_live/remote.sh
```

Both resolutions use the GTK frame clock with matched resident controls
and staged deliveries. The worker starts each request 32 ticks early.
An unavailable offer at its scheduled tick fails this strict comparison.
Callback misses count the 255 intervals against both target budgets.
