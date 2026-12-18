# Android image atlas runtime smoke

Builds a debug APK (`dev.burin.imageatlasruntime`) from the production
`hosts/android/BurinHostView.kt`, `hosts/android/burin_android_jni.c` and the
real `libburin.a` (`zig build lib -Dtarget=x86_64-linux-android -Dsluice=false`),
plus the fixture Activity and JNI helper in this directory. It runs on one
explicitly named x86_64 API 35 emulator and judges composited screenshots.
Nothing is rendered by the test itself: every pixel comes from the host view.

```sh
ADB_SERVER_SOCKET=tcp:127.0.0.1:5037 \
KOTLIN_COMPILE=/path/to/kotlinc KOTLIN_STDLIB=/path/to/kotlin-stdlib.jar \
sh tests/android_image_runtime/run.sh --serial emulator-5554 --out /tmp/atlas-run \
    --sdk "$ANDROID_HOME" --java-home /path/to/jdk-17 --zig /path/to/zig
```

`sh tests/android_image_runtime/run.sh --help` lists every option. The script
refuses a non-empty `--out`, a device without an emulator property, or an
API below 35. It never selects a device, starts or stops an emulator, or
restarts adb. It installs only the test package and uninstalls it on exit.
Scratch files live in `OUT/tmp` and are removed unless `--keep-build` is set.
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
mapped from logical coordinates through the view bounds the Activity
reports, so system bars never shift them. Each quad has a 3 × 3 grid
inside its center. Five background points and three footer points detect
blank frames and a stretched or cropped pre-resize buffer. References are
straight texel × tint source-over, and W3C multiply over the opaque
background, with a 2 LSB tolerance. A stage passes after two consecutive
matching captures before its deadline. Failing regions are labelled `blank`,
`poison`, `stale:<palette>`, `nonuniform` or `mismatch`. A failed
acknowledgement, `presentationError`, a renderer that fell back from GPU, a
timeout or zero executed stages fails the run.

`OUT/evidence.json` holds acknowledgements, samples and verdicts.
`OUT/logs/` has per-mode logcat from the test process and per-stage JSONL.
`OUT/screens/` keeps the last raw capture of each stage, gzip-compressed.

## Limitations

- Emulator composition only. GPU mode may run on a software GLES driver.
  Elapsed times are diagnostic, not frame-rate measurements.
- Solid 16 × 16 images are sampled at their centers. Filtering, edges and
  rounded corners are not checked.
- A freed atlas read after `free` is undefined behaviour. Poisoning makes it
  visible in most cases, but only a sanitizer build would prove it absent.
- `KOTLIN_COMPILE` must accept `kotlinc` arguments (`-classpath`,
  `-jvm-target`, `-no-reflect`, `-d`). The classpath passed is
  `android.jar:KOTLIN_STDLIB`, so wrappers that use `-no-stdlib` still resolve
  the standard library.
