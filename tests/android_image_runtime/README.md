# Android image atlas runtime smoke

Build a debug APK with the production `BurinHostView`, JNI bridge and Zig
library. The fixture drives the host and checks its composited pixels.
By default the test runs on one explicitly named x86_64 emulator running
API 35 or later. The ARM64 section covers building without a device and
testing on a dedicated physical lab unit.

For a reproducible build, use Zig 0.17.1, JDK 17, Android platform 35,
Build Tools 36.0.0 and matching Kotlin compiler and standard library
versions (2.1.21). This combination lets D8 read and write Kotlin metadata.
Select the Build Tools directory explicitly when several versions coexist.

```sh
ADB_SERVER_SOCKET=tcp:127.0.0.1:5037 \
KOTLIN_COMPILE=/path/to/kotlinc KOTLIN_STDLIB=/path/to/kotlin-stdlib.jar \
sh tests/android_image_runtime/run.sh --serial emulator-5554 --out /tmp/atlas-run \
    --sdk "$ANDROID_HOME" --build-tools "$ANDROID_HOME/build-tools/36.0.0" \
    --java-home /path/to/jdk-17 --zig /path/to/zig
```

`sh tests/android_image_runtime/run.sh --help` lists every option. The script
refuses a non-empty `--out`, and `check.py --preflight` (the only place target
rules live) requires API 35 or above and defaults to an x86_64 emulator.
It never selects a device, starts or stops an emulator, or restarts adb. It
refuses to run if the test package is already installed (including for
another user or with data kept). Every install is
`adb install --no-incremental -R`, so `pm` refuses to replace a package that
appeared after the absence check. Only an install that this run completed is
uninstalled. Cleanup also covers a failed post-install presence check.
`evidence.json` records `installed_by_run`, `uninstalled` and any
`uninstall_error`, and a failed uninstall fails the run.
If install times out, `install_result` is `unknown` and `install_error`
records the timeout. Inspect the package manually. Its presence alone cannot
establish ownership, so the checker leaves it untouched.
A failed or timed-out final force-stop fails the mode and records
`force_stop_error` alongside stage evidence and any primary error.
The checker still removes a confirmed install.

Before installing, the checker reads the signed APK with `aapt dump badging`.
The build passes the same `aapt2` or `aapt` executable it used to package
the fixture. The check requires exactly one manifest package matching
`--package`. Missing tools, malformed output and mismatches fail the run.

During the device run, `run.sh` forwards SIGTERM sent only to its PID and
waits for the checker to exit before removing scratch and returning its status.
On SIGTERM or Ctrl-C the checker finishes any active installation or
uninstallation, cleans up its fixture and records the interruption in
`evidence.json`. It returns 143 for SIGTERM or 130 for SIGINT. Forced
termination with SIGKILL prevents cleanup.

Scratch files live in `OUT/tmp` and are removed unless `--keep-build` is set.
Calling `check.py --apk` without `--install` drives an emulator whose fixture
was installed externally. It leaves the installation in place and needs no
`--aapt`.

## ABIs, build-only and physical lab units

`--abi x86_64` (default) or `--abi arm64-v8a` selects the Zig target
(`x86_64-linux-android` / `aarch64-linux-android`), the NDK
`<triple>30-clang` and the APK path `lib/<abi>/`. The JNI library is linked
with `-Wl,-z,max-page-size=16384`, and the build fails unless every `PT_LOAD`
segment is 16 KiB aligned and the ELF machine matches the ABI
(`check.py --check-elf`). The library is stored compressed and extracted
(`extractNativeLibs="true"`), so the APK needs no 16 KiB zip alignment.

```sh
# Device-free arm64 APK, signed without contacting adb.
sh tests/android_image_runtime/run.sh --build-only --abi arm64-v8a --out /tmp/atlas-arm64
# OUT/burin-atlas-runtime-arm64-v8a.apk

# One approved, dedicated lab unit, named explicitly.
sh tests/android_image_runtime/run.sh --lab-arm64 --abi arm64-v8a --serial SERIAL --out /tmp/atlas-lab
```

Device runs with `--abi arm64-v8a` require `--lab-arm64`, and `--lab-arm64`
requires `--abi arm64-v8a` and `--serial`. The emulator path stays x86_64.
`check.py` (`target_problem`) accepts a lab unit only when the serial is not
`emulator-*` or `host:port`, `adb -s SERIAL get-devpath` starts with `usb:`,
the API is 35 or later, `ro.product.cpu.abi` is
`arm64-v8a` and listed in `abilist`, both qemu properties are empty or `0`,
hardware, model and device are readable, and none of hardware, model, device
or characteristics names an emulator or virtual board (`generic`, `ranchu`,
`cuttlefish`, ...). Unreadable properties or adb errors fail closed. The target
is checked by `check.py --preflight` before the build and again before install
and before each mode.

Use a dedicated, authorized lab unit with the screen already on and unlocked.
The test leaves power, lock state and system settings alone. Lab mode accepts
only the fixture package `dev.burin.imageatlasruntime` and requires `--install`.
It refuses an existing installation and cleans up the one it creates.

The checker evaluates captures in memory. It keeps the sampled pixels,
acknowledgements, model, ABI, API level and build fingerprint. It saves no
screenshots or logcat on lab units. It replaces the serial with `<lab-unit>`
in output strings without altering JSON numbers, including when the serial
contains only digits.

Run the offline guards with a host C compiler and Zig 0.17.1 on Linux.

```sh
ZIG=/path/to/zig python3 -IB tests/android_image_runtime/test_offline.py
```

The geometry test links the Zig callback to the fixture's C emitter with a
stand-in JNI string sink. It compares the emitted rectangles and ACK JSON
against synthetic pixel samples across resize cycles, densities and both
orientations. A fake clock exercises stage deadlines. These tests require
no Android SDK or device and cannot verify Android presentation.

The fake adb tests cover target
selection including `get-devpath`, `run.sh` argument refusals before any adb
call, lab argument refusals, refusal of a preexisting package, the literal
`-R` install, cleanup after a faulting presence check, failed cleanup failing
the run, lab evidence without serial, logcat or screenshots for a digits-only
serial, the 16 KiB ELF check, and refusal of a wrong, unreadable or
ambiguous APK manifest package (fake aapt) before any adb call. They also
send SIGTERM and SIGINT to a separate `check.py` process during a hanging fake
`am start`, and SIGTERM during a slow fake install. The wrapper tests also cover PID-only SIGTERM and
group SIGINT during installation with stub build tools. Each case must exit
unsuccessfully and uninstall exactly once.
The script fails up front if the tree lacks `BurinHostView.setImageAtlas` or
`burin_android_session_set_image_atlas`.

## Stages

CPU and GPU each run in a fresh process, Activity and Surface. The embedder
creates the session, attaches it with `takeOwnership = false` and forwards
`onLifecycle`. The callback always emits a background rectangle, a footer bar,
a normal image quad and a multiply image quad (kind 6, flag 32), including
after unbinding. Stages are broadcast to the UI thread and acknowledged on
logcat tag `BurinAtlasRT`.

| Stage | Action | Expected quads |
|---|---|---|
| initial | create atlas A, upload red and translucent red, bind | initial palette |
| regen | reset A and upload blue and green at the same regions, no invalidation | regen palette |
| rebind | bind atlas B with A's operation history, then poison and free A | rebind palette |
| unbind | bind 0, then poison and free B | per-mode fallback below |
| recover | bind atlas C | recover palette |
| hide_show | `GONE` then `VISIBLE` until the Surface is destroyed and recreated | recover palette |
| resize | shrink the view to 70% height | recover palette, new geometry |
| restore_size | return the view to full height (`MATCH_PARENT`) | recover palette, hide_show's size |
| resize_again | shrink the view to 70% height again | recover palette, resize's size |
| finish | `TERMINATED`, `destroy()`, then free the session and atlases | no leaked atlases |

`regen` keeps instance bytes identical, so only the atlas generation can
signal the change. B normally has the same regions and generation as A, so
only handle identity distinguishes them. Retired atlases are overwritten with
magenta before being freed, so a host still sampling them shows poison.

The height thus goes 100% → 70% → 100% → 70%. `restore_size` and
`resize_again` return to sizes already used, so agreement between view and
Surface is not enough: the view and Surface width and height must equal
exactly those captured by `hide_show` and `resize` respectively. They must
also differ in height from the previous stage, come from the same foreground
process with one live Surface, and pass the same atlas, binding and pixel
checks as `resize`. `--skip-surface` omits `hide_show` and all three resize
stages; the no-atlas control runs none of them.

Fallback after unbinding: GPU samples an empty texture, so both quads show
the background. CPU may do that too, or keep the legacy no-atlas path in which
the white tint stands in for the texel: the normal quad is white and the
multiply quad still equals the background. Either CPU result passes, and the
evidence records which one occurred. Stale or poison colors fail.

## No-atlas GPU control

`--control-no-atlas --modes gpu` is a diagnostic, not the atlas test. It
launches the same Activity with `noAtlasControl=true`. It creates a GPU
session through the production host, but never creates, binds or draws an
image atlas. The callback emits only the background and footer rectangles.
Only `initial` and `finish` run. The run requires every acknowledgement to
report the control flag, GPU mode, no bound atlas, and zero atlases created
or destroyed. It applies the same pixel tolerance and stability rule to the
background and footer points. The former quad grids must show plain
background.

No image instance and no atlas upload takes part, so a pass shows that the
stock GPU rectangle path (EGL presenter, scheduling, watchdog and the
emulator's GLES driver) presents correctly on that device. A GPU failure in
the full test with a passing control points at the image upload or image
fragment path. A failing control points at GPU presentation itself. A control
pass does not pass the atlas test. Evidence files carry a `-control` suffix.

## Pixel checks

Screenshots come from raw `adb exec-out screencap`: a 12- or 16-byte header,
then width × height RGBA. The actual dimensions are used. Sample points are
computed from the same logical rectangles as the Zig frame callback.
The CPU path uses display density and the GPU path maps the integer logical
viewport to the full Surface. Both add the view's screen offset. The
footer inset stays fixed or halves on a 70% resize so a stretched frame
moves the bar away from its expected center. Each quad has a 3 × 3 grid
inside its center. Five background points and three footer points detect
blank frames and a stretched or cropped pre-resize buffer. References are
straight texel × tint source-over, and W3C multiply over the opaque
background, with a 2 LSB tolerance. A stage passes after two consecutive
matching captures evaluated by its deadline. All 26 samples must be distinct
and inside their regions, including in the no-atlas control.

Each stage shares one monotonic deadline across launch or broadcast, ACK
polling and pixel checks. A result completed exactly at the deadline counts.
Starting another operation, including polling for an ACK after broadcast,
requires positive time remaining.
Late matches fail and retain the
late ACK or last evaluated frame in the evidence, subject to the lab privacy
rules. Cleanup has a separate budget. Failing regions are labelled `blank`,
`poison`, `stale:<palette>`, `nonuniform` or `mismatch`. A failed
acknowledgement, `presentationError`, a renderer that fell back from GPU, a
timeout or zero executed stages fails the run.

In GPU mode (including the control), the fixture queues a read of
`GL_VENDOR`, `GL_RENDERER` and `GL_VERSION` on the presenter's EGL worker
using its current context. The initial acknowledgement includes these
strings as `gles` within the existing surface deadline. If
any of the three is missing or empty, the stage fails before pixels are
checked. A lab unit also fails if the strings name a software or emulated
driver (SwiftShader, llvmpipe, the emulator's GLES translator, gfxstream,
virgl and similar).

`OUT/evidence.json` holds acknowledgements, samples and verdicts.
`OUT/logs/` has per-mode logcat from the test process (emulator only) and
per-stage JSONL. `OUT/screens/` (emulator only) keeps the last raw capture of
each stage, gzip-compressed.

## Limitations

- By default, emulator composition only. GPU mode may run on a software GLES driver.
  Elapsed times are diagnostic, not frame-rate measurements. Neither an emulator
  property nor the GPU mode is evidence about hardware performance, and a lab
  pass shows pixel correctness on that unit only, not performance.
- No physical lab unit has run the arm64-v8a path yet, so no hardware result
  exists. A `--build-only` APK shows only that it builds, links and signs.
- Emulator detection by properties is a heuristic. Lab mode refuses anything
  that looks virtual, including GSI builds named `generic`. Whether a unit is a
  dedicated lab unit is up to the operator; properties cannot show it.
- Matching driver names is a heuristic. The initial probe identifies the
  presenter at startup. A later surface can create a different presenter.
- Solid 16 × 16 images are sampled at their centers. Filtering, edges and
  rounded corners are not checked.
- A freed atlas read after `free` is undefined behaviour. Poisoning makes it
  visible in most cases, but only a sanitizer build would prove it absent.
- `KOTLIN_COMPILE` must accept `kotlinc` arguments (`-classpath`,
  `-jvm-target`, `-no-reflect`, `-d`). The classpath passed is
  `android.jar:KOTLIN_STDLIB`, so wrappers that use `-no-stdlib` still resolve
  the standard library.
