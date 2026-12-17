# Android live refresh probe

Use a dedicated x86_64 emulator with API 30 or later. Run the shared
Wasm fixture and Android library build first. The harness consumes
`out/live.h`, `out/live_socket.c` and `out/liblive-android.a` from the
same source as the other mobile trials. Run the shared TCP peer with
the four generated offers on loopback port 18904.

From the repository root, set ANDROID_SERIAL and ANDROID_HOME. Put JDK,
Android build-tools 35, platform-tools, NDK 27 LLVM tools and zip on PATH.
Set DEBUG_KEYSTORE to a standard Android debug keystore. The script
installs the isolated test package, routes TCP 18904 to the host peer
with adb reverse, and launches each renderer in its own process.

```sh
sh tests/android_live/run.sh
python3 tests/android_live/report.py out/android-live/refresh.jsonl
```

The default surface is 640×360 pixels. Set SURFACE_WIDTH and
SURFACE_HEIGHT to change it. Both the surface and the window viewport
are recorded. There is one process per rendering path because connecting
a software Canvas producer to the same Surface as HWUI can fail.

1. Mode 0 uses a native TextView and a software Canvas on the Surface.
2. Mode 1 keeps the TextView but submits the scene via lockHardwareCanvas.
3. Mode 2 puts both scene and labels on the hardware Canvas.

The platform hardware Canvas API can run on a software graphics driver.
Record the actual renderer with `adb shell dumpsys SurfaceFlinger` and
inspect the GLES line. A submitted canvas does not prove display scanout.
Tests are paced by Choreographer. Each scene runs the 256-tick control
then the matched replacement schedule, so the first trial includes
startup and can have a higher cost. Offers run synchronously inside
the measured slot. This loopback blocking policy is for the benchmark
only. Check the peer log for six complete acknowledgement sequences.

Each sample in refresh.jsonl contains tick, generation, instance count,
callback interval, dispatch delay from frame timestamp, exchange cost
(zero without offer), behavior and scene step plus JNI text transfer,
Canvas lock/draw/post and native text assignment, slot from frame timestamp
to post, and the changed label on offer ticks. Durations are nanoseconds.
The report emits p50, p95, p99 and max in milliseconds, excluding the
absent first interval and non-offer exchanges. TextView layout and
composition happen later. Callback rates describe the emulator as run.
