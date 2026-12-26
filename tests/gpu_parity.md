# Offscreen pixel parity

From the repository root with Zig 0.17.1, select a **new** evidence
directory for each run.

```sh
# macOS with Xcode and a Metal device
zig run tests/gpu_parity.zig -- metal /tmp/burin-metal

# Linux with EGL and GLES3 headers and libraries
# Ubuntu packages include libegl-dev libgles-dev libgl1-mesa-dri
EGL_PLATFORM=surfaceless zig run tests/gpu_parity.zig -- gles3 /tmp/burin-gles3
```

For the hosted Linux CI path also set `LIBGL_ALWAYS_SOFTWARE=1`. This executes
a native OpenGL ES 3 context and records the Mesa software renderer. For a
device run, inspect the recorded GL vendor, renderer and version. A GLES3
driver run through ANGLE tests its translation layer. It does not test an
Android surface or a WebGL context. On macOS with ANGLE, set `C_INCLUDE_PATH`
to the Khronos header root and set both `LIBRARY_PATH` and `BURIN_ANGLE_DIR`
to the directory containing its EGL and GLESv2 dynamic libraries.

On machines without Zig, copy a target-native build of this driver from
`zig build-exe tests/gpu_parity.zig` with the matching `-target`. Its
`--oracle /path/to/burin-shader-parity` option accepts a target-native
executable built from the same revision. The existing Zig
`--export-metal` and `--compare-metal` commands are shared by both backends.
Each run exports a fresh 160 × 96 scene of nine instances, the glyph and
image atlases, viewport parameters and the CPU RGBA8 oracle. The Zig checker
regenerates and validates those inputs. The GLES3 harness consumes the same
GLSL ES strings checked against Zig exports by `tests/web_parity.mjs`.

CI archives the actual top-down RGBA8 readback and `evidence.json`. The
report includes the input digest, device details, shader or fixture hashes,
pixel metrics and a separate negative control. A pixel mismatches when a
channel differs by more than two. Over 0.5% mismatches fails. Flipping all
160 alpha bytes in the first row of the CPU oracle must trigger that exact pixel rejection.
A failed build, stale fixture or driver error cannot satisfy this control.
`zig test tests/gpu_parity.zig` checks these rules without a renderer.

`--fixture multiply` exports a separate 11-instance scene (`--export-multiply`)
over opaque, semitransparent and transparent destinations. It draws each
multiply image in the same two ordered passes as the macOS, iOS, Android and
web hosts. The premultiplied readback is compared with `reference.rgba`, a
continuous premultiplied reference independent of the two-pass blend. Each
pixel may differ by 1 per channel for each blend operation that touched it.
Untouched pixels must match exactly. The `multiply-gpu` line reports the
maximum delta for pixels with 0, 1 and 2 or more multiply operations. The
`multiply-cpu` and `multiply-two-pass-model` lines report the CPU models
against the same budget. The normal fixture is unchanged.

Without a Metal device the command fails by default. Hosted CI passes
`--allow-missing-metal` to publish a warning and a `no_device` report
without pixel results. Software and virtual runs are identified separately.
Use the recorded device identity when reporting hardware coverage.
