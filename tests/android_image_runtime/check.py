"""Drive the Android image atlas runtime fixture on one emulator and judge composited pixels.

Every adb call reads stdin from /dev/null. Exit status is zero only when every requested
mode ran every stage and each stage matched its reference on consecutive screenshots.
--lab-arm64 targets one named USB-attached arm64-v8a lab unit instead, and only with --install of
the fixture package (see README).
"""
import argparse
import contextlib
import gzip
import hashlib
import json
import math
import os
import re
import secrets
import signal
import struct
import subprocess
import sys
import time
from pathlib import Path

TAG = "BurinAtlasRT"
# The only package a lab unit may install, drive, force-stop and uninstall.
PACKAGE = "dev.burin.imageatlasruntime"
ACTION = f"{PACKAGE}.STAGE"
# -R makes pm refuse to replace an existing package, so a racing install is never overwritten.
INSTALL_FLAGS = ("--no-incremental", "-R")
ACTIVITY = ".AtlasRuntimeActivity"
STAGES = ("initial", "regen", "rebind", "unbind", "recover", "hide_show", "resize", "restore_size",
          "resize_again")
SURFACE_STAGES = ("hide_show", "resize", "restore_size", "resize_again")
# Palette each stage must show; None means no atlas is bound.
PALETTE = {"initial": "initial", "regen": "regen", "rebind": "rebind", "unbind": None,
           "recover": "recover", "hide_show": "recover", "resize": "recover", "restore_size": "recover",
           "resize_again": "recover"}
# Fixture-owned atlases (created, live) after each stage, proving retirement really freed.
ATLASES = {"initial": (1, 1), "regen": (1, 1), "rebind": (2, 1), "unbind": (2, 0),
           "recover": (3, 1), "hide_show": (3, 1), "resize": (3, 1), "restore_size": (3, 1),
           "resize_again": (3, 1)}
# Stages that return to a size used before must report exactly the view and Surface dimensions
# that earlier stage captured, not merely any size on which view and Surface agree.
SAME_SIZE_AS = {"restore_size": "hide_show", "resize_again": "resize"}
TOLERANCE = 2
STABLE_CAPTURES = 2
# The host clear color and an unpresented black surface.
BLANK = ((17, 19, 23), (0, 0, 0))
GRID = (0.3, 0.5, 0.7)
# Properties read to accept a target. Missing or unreadable values fail closed.
TARGET_PROPS = ("ro.build.version.sdk", "ro.product.cpu.abi", "ro.product.cpu.abilist", "ro.kernel.qemu",
                "ro.boot.qemu", "ro.hardware", "ro.product.model", "ro.product.device",
                "ro.build.characteristics")
# Substrings in hardware, model, device or characteristics that mark an emulator or virtual device.
EMULATOR_HINTS = ("emulator", "sdk_gphone", "generic", "goldfish", "ranchu", "cutf", "cuttlefish", "vbox",
                  "qemu")
# Substrings in the fixture's GL_VENDOR, GL_RENDERER or GL_VERSION that mark a software rasterizer or
# an emulator's forwarding driver, so GPU mode would not be evidence about the unit's own GPU.
SOFTWARE_GLES_HINTS = ("swiftshader", "llvmpipe", "softpipe", "lavapipe", "android emulator", "translator",
                       "goldfish", "gfxstream", "virgl", "virtio")
# ELF e_machine per packaged ABI, and the page size every PT_LOAD must be aligned to.
ELF_MACHINE = {"x86_64": 62, "arm64-v8a": 183}
PAGE_16K = 16384


class Failure(Exception):
    pass


class AdbTimeout(Failure):
    """The client timed out without confirming the device-side result."""


class LateAck(Failure):
    """A matched ACK retained for diagnostics only."""


class Interrupted(BaseException):
    """SIGTERM or SIGINT. Not a Failure, so run_mode cannot absorb it and every cleanup unwinds."""


class _Signals:
    shield = 0
    pending = None
    raised = False


def _on_signal(signum, frame):
    if _Signals.raised or _Signals.pending:
        return  # Already unwinding: a repeated signal must not cut cleanup short.
    if _Signals.shield:
        _Signals.pending = signum
        return
    _Signals.raised = True
    raise Interrupted(signum)


@contextlib.contextmanager
def shielded():
    """Defers SIGTERM/SIGINT until an install or uninstall has finished and been recorded."""
    _Signals.shield += 1
    try:
        yield
    finally:
        _Signals.shield -= 1
        if not _Signals.shield and _Signals.pending and not _Signals.raised:
            _Signals.raised = True
            raise Interrupted(_Signals.pending)


@contextlib.contextmanager
def interruptible():
    """Turns SIGTERM and SIGINT into Interrupted for the duration, then restores the handlers."""
    _Signals.shield, _Signals.pending, _Signals.raised = 0, None, False
    previous = {s: signal.signal(s, _on_signal) for s in (signal.SIGTERM, signal.SIGINT)}
    try:
        yield
    finally:
        for s, handler in previous.items():
            signal.signal(s, handler)


def apk_package(aapt, apk):
    """The manifest package of apk from `aapt dump badging` (aapt or aapt2). Fails closed."""
    try:
        p = subprocess.run([aapt, "dump", "badging", apk], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise Failure(f"aapt dump badging failed: {e}") from None
    if p.returncode != 0:
        raise Failure(f"aapt dump badging exited {p.returncode}: {p.stderr.decode(errors='replace').strip()}")
    names = re.findall(r"^package: name='([^']+)'", p.stdout.decode(errors="replace"), re.M)
    if len(names) != 1:
        raise Failure(f"aapt dump badging reported {len(names)} package names, expected one")
    return names[0]


def target_problem(serial, props, lab, devpath=""):
    """None when props (and, for a lab unit, adb get-devpath) describe an acceptable target, else
    the reason. Pure, so tested offline."""
    try:
        api = int(props.get("ro.build.version.sdk", ""))
    except ValueError:
        return "unreadable API level"
    if api < 35:
        return f"API {api}, API 35 or later required"
    abi = props.get("ro.product.cpu.abi", "")
    qemu = "1" in (props.get("ro.kernel.qemu"), props.get("ro.boot.qemu"))
    if not lab:
        if not qemu:
            return "no emulator property"
        if abi != "x86_64":
            return f"ABI {abi!r}, an x86_64 emulator is required"
        return None
    if not serial or serial.startswith("emulator-") or ":" in serial:
        return "lab mode needs the serial of a USB-attached unit, not an emulator or network device"
    if not devpath.startswith("usb:"):
        return "lab mode needs a USB-attached unit (adb get-devpath does not start with usb:)"
    if abi != "arm64-v8a" or "arm64-v8a" not in props.get("ro.product.cpu.abilist", "").split(","):
        return f"ABI {abi!r}, arm64-v8a required"
    if any(props.get(k, "") not in ("", "0") for k in ("ro.kernel.qemu", "ro.boot.qemu")):
        return "reports an emulator property"
    if not all(props.get(k) for k in ("ro.hardware", "ro.product.model", "ro.product.device")):
        return "hardware, model or device property unreadable"
    text = " ".join(props.get(k, "") for k in ("ro.hardware", "ro.product.model", "ro.product.device",
                                                "ro.build.characteristics")).lower()
    if any(h in text for h in EMULATOR_HINTS):
        return "reports emulator or virtual hardware"
    return None


def gles_problem(gles, lab):
    """None when the GPU initial ACK names the GLES driver its process loaded (and, for a lab unit,
    that driver is not software or emulated), else the reason. Pure, so tested offline."""
    if not isinstance(gles, dict) or gles.get("error") or not all(
            isinstance(gles.get(k), str) and gles[k].strip() for k in ("vendor", "renderer", "version")):
        return f"GLES identity unreadable: {gles}"
    text = " ".join(gles[k] for k in ("vendor", "renderer", "version")).lower()
    if lab and any(h in text for h in SOFTWARE_GLES_HINTS):
        return f"GLES renderer {gles['renderer']!r} is software or emulated, not the unit's GPU"
    return None


def elf_problem(data, abi):
    """None when a shared object matches abi and every PT_LOAD is aligned to at least 16 KiB."""
    if data[:6] != b"\x7fELF\x02\x01":
        return "not a little-endian ELF64 file"
    machine, = struct.unpack_from("<H", data, 18)
    if machine != ELF_MACHINE[abi]:
        return f"e_machine {machine}, {abi} needs {ELF_MACHINE[abi]}"
    phoff, = struct.unpack_from("<Q", data, 32)
    phentsize, phnum = struct.unpack_from("<HH", data, 54)
    aligns = [struct.unpack_from("<Q", data, phoff + i * phentsize + 48)[0] for i in range(phnum)
              if struct.unpack_from("<I", data, phoff + i * phentsize)[0] == 1]
    if not aligns or min(aligns) < PAGE_16K:
        return f"PT_LOAD alignments {aligns}, 16 KiB pages need {PAGE_16K}"
    return None


def verify_target(dev, lab):
    """Re-reads the target; raises without naming the serial so lab evidence never records it."""
    if dev.run("get-state", timeout=15).decode(errors="replace").strip() != "device":
        raise Failure("target is not an attached device")
    devpath = dev.run("get-devpath", timeout=15).decode(errors="replace").strip() if lab else ""
    problem = target_problem(dev.serial, {k: dev.prop(k) for k in TARGET_PROPS}, lab, devpath)
    if problem:
        raise Failure(f"target refused: {problem}")


def package_present(dev, package):
    """Includes packages kept for another user or with data retained; adb errors raise."""
    out = dev.shell("pm", "list", "packages", "-u", package)
    return f"package:{package}" in out.split()


@contextlib.contextmanager
def fresh_install(dev, package, apk, record):
    """Installs only when package is absent, never replacing (-R), and uninstalls exactly an
    install this call completed, even when the following presence check faults. A signal during
    install or uninstall is deferred until that call returns, then unwinds through the cleanup."""
    if package_present(dev, package):
        raise Failure(f"{package} is already installed; refusing to replace it (remove it by hand)")
    record["install_flags"] = list(INSTALL_FLAGS)
    installed = False
    try:
        with shielded():
            try:
                dev.run("install", *INSTALL_FLAGS, apk, timeout=300)
            except AdbTimeout as e:
                record["install_result"] = "unknown"
                record["install_error"] = f"{e} (outcome unknown, inspect {package} manually)"
                raise Failure(record["install_error"]) from None
            installed = True
            record["installed_by_run"], record["uninstalled"] = True, False
        if not package_present(dev, package):
            raise Failure(f"install reported success but {package} is absent")
        yield
    finally:
        if installed:
            with shielded():
                try:
                    dev.run("uninstall", package, timeout=120)
                    record["uninstalled"] = not package_present(dev, package)
                except Failure as e:
                    record["uninstall_error"] = e.args[0]


def scrub(value, serial):
    """Replaces serial as a whole token inside strings only, so JSON numbers, keys and structure
    survive even a digits-only serial."""
    if isinstance(value, str):
        return re.sub(rf"(?<![0-9A-Za-z]){re.escape(serial)}(?![0-9A-Za-z])", "<lab-unit>", value)
    if isinstance(value, dict):
        return {k: scrub(v, serial) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [scrub(v, serial) for v in value]
    return value


class Device:
    def __init__(self, adb, serial):
        self.adb = adb
        self.serial = serial

    def run(self, *args, check=True, timeout=60):
        try:
            # Terminal SIGINT reaches the entire foreground group. While the parent
            # defers it, let the bounded package operation finish independently.
            isolated = os.name == "posix" and _Signals.shield > 0
            p = subprocess.run([self.adb, "-s", self.serial, *args], stdin=subprocess.DEVNULL,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout,
                               start_new_session=isolated)
        except subprocess.TimeoutExpired:
            raise AdbTimeout(f"adb {' '.join(args)} timed out after {timeout}s") from None
        if check and p.returncode != 0:
            raise Failure(f"adb {' '.join(args)} exited {p.returncode}: "
                          f"{p.stderr.decode(errors='replace').strip()}")
        return p.stdout

    def shell(self, *args, check=True, timeout=60):
        return self.run("shell", *args, check=check, timeout=timeout).decode(errors="replace")

    def prop(self, name):
        return self.shell("getprop", name).strip()


class Frame:
    def __init__(self, raw):
        if len(raw) < 12:
            raise Failure(f"screencap returned {len(raw)} bytes")
        self.width, self.height, self.format = struct.unpack_from("<III", raw)
        self.header = len(raw) - self.width * self.height * 4
        if not self.width or not self.height or self.header not in (12, 16):
            raise Failure(f"screencap size {len(raw)} does not fit {self.width}x{self.height} RGBA")
        if self.format not in (1, 2):
            raise Failure(f"screencap pixel format {self.format} is not RGBA_8888 or RGBX_8888")
        self.raw = raw

    def rgb(self, x, y):
        if not (0 <= x < self.width and 0 <= y < self.height):
            raise Failure(f"sample ({x}, {y}) lies outside the {self.width}x{self.height} screenshot")
        o = self.header + (y * self.width + x) * 4
        return tuple(self.raw[o:o + 3])


def composite(texel, tint, background, multiply):
    """Straight texel times tint over an opaque background: source-over or W3C multiply."""
    s = [texel[i] / 255 * tint[i] for i in range(4)]
    a = s[3]
    b = [c / 255 for c in background[:3]]
    if multiply:
        out = [s[i] * b[i] * a + b[i] * (1 - a) for i in range(3)]
    else:
        out = [s[i] * a + b[i] * (1 - a) for i in range(3)]
    return tuple(round(c * 255) for c in out)


def close(observed, expected):
    return all(abs(o - e) <= TOLERANCE for o, e in zip(observed, expected))


def expectations(stage, mode, native, control=False):
    background = tuple(native["background"][:3])
    if native["background"][3] != 255:
        raise Failure("fixture background must be opaque for the reference")
    tint = native["tint"]
    want = {"background": [("background", background)], "footer": [("footer", tuple(native["footer"][:3]))]}
    if control:
        # No image instance exists, so the former quad positions must show plain background.
        want["normal"] = [("background", background)]
        want["multiply"] = [("background", background)]
        return want
    palette = PALETTE[stage]
    if palette:
        normal, multiply = native["palettes"][palette]
        want["normal"] = [(palette, composite(normal, tint, background, False))]
        want["multiply"] = [(palette, composite(multiply, tint, background, True))]
        return want
    # Unbound: the GPU host samples an empty texture and the quads vanish. The CPU rasterizer may
    # instead keep its legacy no-atlas path, which paints the tint (white here) as the texel.
    want["normal"] = [("empty", background)]
    want["multiply"] = [("empty", background)]
    if mode == "cpu":
        white = (255, 255, 255, 255)
        want["normal"].append(("tint-fallback", composite(white, tint, background, False)))
        want["multiply"].append(("tint-fallback", composite(white, tint, background, True)))
    return want


def sample_points(ack):
    native, view, layout = ack["native"], ack["view"], ack["native"]["layout"]
    w, h = native["width"], native["height"]

    # Match the host's Float division and truncation, including aligned edges.
    def f32(value):
        return struct.unpack("f", struct.pack("f", value))[0]

    scale = f32(native["scale"])
    if not math.isfinite(scale) or scale < 1 or any(
            size <= 0 or layout[axis] != size or size != int(f32(view[axis] / scale))
            for axis, size in (("width", w), ("height", h))):
        raise Failure(f"inconsistent viewport: native {w}x{h} at {scale}, view {view}")
    # GLES maps the logical viewport to the entire Surface. CPU presentation
    # clamps leftover edge pixels without stretching the interior.
    sx, sy = (view["width"] / w, view["height"] / h) if native["gpu"] else (scale, scale)
    top, height = layout["quadTop"], layout["quadHeight"]
    footer, bar = layout["footerTop"], layout["footerHeight"]
    left, first = layout["normal"]
    right, second = layout["multiply"]
    if not (0 < left < left + first < right < right + second < w and
            0 < top < top + height < footer < footer + bar <= h):
        raise Failure(f"invalid fixture layout: {layout}")

    points = []

    def sample(region, x, y, width, height, fx, fy):
        # Require the actual pixel center to be strictly inside the intended box.
        px, py = int((x + width * fx) * sx), int((y + height * fy) * sy)
        if not (x * sx < px + 0.5 < (x + width) * sx and
                y * sy < py + 0.5 < (y + height) * sy and
                0 <= px < view["width"] and 0 <= py < view["height"]):
            raise Failure(f"no interior {region} sample at {w}x{h} scale {scale}")
        points.append((region, view["left"] + px, view["top"] + py))

    for region in ("normal", "multiply"):
        x, width = layout[region]
        for gx in GRID:
            for gy in GRID:
                sample(region, x, top, width, height, gx, gy)
    for start, end in ((left + first, right), (0, left), (right + second, w)):
        sample("background", start, top, end - start, height, 0.5, 0.5)
    for start, end in ((0, top), (top + height, footer)):
        sample("background", 0, start, w, end - start, 0.5, 0.5)
    for fx in (0.25, 0.5, 0.75):
        sample("footer", 0, footer, w, bar, fx, 0.5)
    if len({(x, y) for _, x, y in points}) != len(points):
        raise Failure(f"viewport {w}x{h} too small for distinct samples")
    return points


def describe(values, region, native):
    """Names what a failing region shows instead: blank, poison, a stale palette, or neither."""
    if all(any(close(v, b) for b in BLANK) for v in values):
        return "blank"
    if region in ("normal", "multiply"):
        half = 0 if region == "normal" else 1
        background = native["background"]
        for name, pair in native["palettes"].items():
            c = composite(pair[half], native["tint"], background, region == "multiply")
            if all(close(v, c) for v in values):
                return "poison" if name == "poison" else f"stale:{name}"
    if len(set(values)) > 1:
        return f"nonuniform:{sorted(set(values))[:4]}"
    return f"mismatch:{values[0]}"


def evaluate(frame, ack, stage, mode, control=False):
    want = expectations(stage, mode, ack["native"], control)
    groups, samples = {}, []
    for region, x, y in sample_points(ack):
        rgb = frame.rgb(x, y)
        groups.setdefault(region, []).append(rgb)
        samples.append({"region": region, "x": x, "y": y, "rgb": list(rgb)})
    regions = {}
    for region, values in groups.items():
        match = next((name for name, c in want[region] if all(close(v, c) for v in values)), None)
        regions[region] = {"matched": match,
                           "expected": {name: list(c) for name, c in want[region]},
                           "observed": describe(values, region, ack["native"]) if match is None else match}
    return all(r["matched"] is not None for r in regions.values()), regions, samples


def save_frame(frame, path):
    with gzip.open(path, "wb", compresslevel=6) as f:
        f.write(frame.raw)
    return path.name


def remaining(deadline, operation, limit=60):
    seconds = deadline - time.monotonic()
    if seconds <= 0:
        raise Failure(f"{operation}: stage deadline reached")
    return min(limit, seconds)


def verify_pixels(dev, ack, stage, mode, deadline, screens, control=False):
    """Keep the last evaluated frame even if the next capture times out."""
    started = time.monotonic()
    captures, stable, history = 0, 0, []
    while True:
        try:
            frame = Frame(dev.run("exec-out", "screencap", timeout=remaining(deadline, stage, 30)))
        except Failure as exc:
            if not captures:
                raise
            error = exc.args[0]
            completed = time.monotonic()
            break
        captures += 1
        ok, regions, samples = evaluate(frame, ack, stage, mode, control)
        history.append({r: v["observed"] for r, v in regions.items()})
        history = history[-8:]
        stable = stable + 1 if ok else 0
        completed = time.monotonic()
        if completed > deadline:
            error = f"{stage}: pixels evaluated after stage deadline"
            break
        if stable >= STABLE_CAPTURES:
            error = None
            break

    label = f"{mode}-control" if control else mode
    name = f"{label}-{stage}{'-fail' if error else ''}.screencap.gz"
    result = {"pass": error is None, "captures": captures,
              "elapsed_s": round(completed - started, 3),
              "screen": [frame.width, frame.height], "regions": regions, "samples": samples,
              "history": history,
              "screenshot": save_frame(frame, screens / name) if screens else None}
    if error:
        seen = ", ".join(f"{r}={v['observed']}" for r, v in regions.items() if v["matched"] is None)
        raise Failure(f"{error} ({seen})" if seen else error, result)
    return result


def check_size(ack, stage, previous, earlier):
    """A return to an earlier size: same view and Surface dimensions, same live process and Surface."""
    name = SAME_SIZE_AS[stage]
    reference = earlier.get(name)
    if reference is None:
        raise Failure(f"{stage}: no {name} capture to compare the size against")
    view, surface = ack["view"], ack["surface"]

    def size(d):
        return d["width"], d["height"]

    if view["height"] == previous["view"]["height"]:
        raise Failure(f"{stage}: view height stayed {view['height']}")
    if size(view) != size(reference["view"]) or size(surface) != size(reference["surface"]):
        raise Failure(f"{stage}: view {size(view)} and surface {size(surface)} differ from {name}'s "
                      f"view {size(reference['view'])} and surface {size(reference['surface'])}")
    if size(surface) != size(view):
        raise Failure(f"{stage}: surface {size(surface)} does not match view {size(view)}")
    if ack["pid"] != reference["pid"] or not ack["foreground"]:
        raise Failure(f"{stage}: process {ack['pid']} (foreground {ack['foreground']}) is not "
                      f"{name}'s foreground process {reference['pid']}")
    if surface["creates"] - surface["destroys"] != 1:
        raise Failure(f"{stage}: no single live surface ({surface})")


def check_ack(ack, stage, mode, previous, earlier=None):
    if not ack["ok"]:
        raise Failure(f"{stage}: fixture reported {ack['error']}")
    if ack.get("presentationError"):
        raise Failure(f"{stage}: BurinHostView presentationError {ack['presentationError']}")
    native = ack.get("native")
    if not native or "error" in native:
        raise Failure(f"{stage}: no fixture state in acknowledgement")
    if native["lastError"]:
        raise Failure(f"{stage}: fixture error {native['lastError']}")
    if native["gpu"] != (1 if mode == "gpu" else 0):
        raise Failure(f"{stage}: session gpu mode {native['gpu']} does not match {mode}")
    created, live = ATLASES[stage]
    if native["created"] != created or native["created"] - native["destroyed"] != live:
        raise Failure(f"{stage}: fixture atlases created/destroyed {native['created']}/"
                      f"{native['destroyed']}, expected {created} created and {live} live")
    if ack["boundAtlas"] != (PALETTE[stage] is not None):
        raise Failure(f"{stage}: unexpected binding state {ack['boundAtlas']}")
    if stage == "hide_show" and not (ack["surface"]["destroys"] > previous["surface"]["destroys"]
                                     and ack["surface"]["creates"] > previous["surface"]["creates"]):
        raise Failure(f"{stage}: surface was not recreated ({previous['surface']} -> {ack['surface']})")
    if stage == "resize" and (ack["view"]["height"] == previous["view"]["height"]
                              or ack["surface"]["height"] != ack["view"]["height"]):
        raise Failure(f"{stage}: view/surface not resized ({previous['view']} -> {ack['view']}, "
                      f"surface {ack['surface']})")
    if stage in SAME_SIZE_AS:
        check_size(ack, stage, previous, earlier or {})
    if stage == "regen" and native["generations"] == previous["native"]["generations"]:
        raise Failure(f"{stage}: atlas generation did not advance")


def check_control_ack(ack, stage):
    """The no-atlas control: a GPU session that never created, bound or drew an image atlas."""
    if ack.get("noAtlasControl") is not True:
        raise Failure(f"{stage}: fixture did not run as the no-atlas control")
    if not ack["ok"]:
        raise Failure(f"{stage}: fixture reported {ack['error']}")
    if ack.get("presentationError"):
        raise Failure(f"{stage}: BurinHostView presentationError {ack['presentationError']}")
    native = ack.get("native")
    if not native or "error" in native:
        raise Failure(f"{stage}: no fixture state in acknowledgement")
    if native["lastError"]:
        raise Failure(f"{stage}: fixture error {native['lastError']}")
    if native["gpu"] != 1:
        raise Failure(f"{stage}: session gpu mode {native['gpu']}, control requires 1")
    if native["created"] != 0 or native["destroyed"] != 0 or native["generations"]:
        raise Failure(f"{stage}: control touched image atlases (created {native['created']}, "
                      f"destroyed {native['destroyed']})")
    if ack["boundAtlas"]:
        raise Failure(f"{stage}: control reports a bound atlas")


def find_ack(dev, nonce, mode, seq, deadline):
    out = dev.shell("logcat", "-d", "-v", "raw", "-s", f"{TAG}:I",
                    timeout=remaining(deadline, "logcat"))
    for line in out.splitlines():
        if not line.startswith("ACK "):
            continue
        try:
            ack = json.loads(line[4:])
        except ValueError:
            continue
        if ack.get("nonce") == nonce and ack.get("mode") == mode and ack.get("seq") == seq:
            if time.monotonic() > deadline:
                raise LateAck(f"late acknowledgement for sequence {seq} after deadline", ack)
            return ack
    return None


def wait_ack(dev, package, nonce, mode, seq, deadline):
    while True:
        ack = find_ack(dev, nonce, mode, seq, deadline)
        if ack is not None:
            return ack
        if not dev.shell("pidof", package, check=False, timeout=remaining(deadline, "pidof")).strip():
            ack = find_ack(dev, nonce, mode, seq, deadline)
            if ack is not None:
                return ack
            raise Failure(f"test process exited before acknowledging sequence {seq}")
        time.sleep(remaining(deadline, "ACK poll", 0.2))


def broadcast(dev, package, nonce, stage, seq, deadline):
    out = dev.shell("am", "broadcast", "-a", ACTION, "-p", package, "--es", "nonce", nonce,
                    "--es", "stage", stage, "--ei", "seq", str(seq),
                    timeout=remaining(deadline, stage))
    if time.monotonic() > deadline:
        raise Failure(f"{stage}: broadcast completed after stage deadline")
    if "Broadcast completed" not in out:
        raise Failure(f"{stage}: broadcast not delivered: {out.strip()}")


def run_mode(dev, args, mode, nonce, out):
    control = args.control_no_atlas
    record = {"mode": mode, "control_no_atlas": control, "stages": [], "result": "fail"}
    if control:
        stages = ["initial"]
    else:
        stages = [s for s in STAGES if not (args.skip_surface and s in SURFACE_STAGES)]
    extras = ["--ez", "noAtlasControl", "true"] if control else []
    pid = None
    finished = False
    try:
        deadline = time.monotonic() + args.stage_timeout
        start = dev.shell("am", "start", "-W", "-S", "-n", f"{args.package}/{ACTIVITY}",
                          "--es", "mode", mode, "--es", "nonce", nonce, *extras,
                          timeout=remaining(deadline, "initial"))
        record["start"] = start.strip().splitlines()
        if "Error" in start or "Status: ok" not in start:
            raise Failure(f"activity did not start: {start.strip()}")
        previous, earlier = None, {}
        for seq, stage in enumerate(stages):
            entry = {"stage": stage, "seq": seq}
            record["stages"].append(entry)
            if seq:
                deadline = time.monotonic() + args.stage_timeout
                broadcast(dev, args.package, nonce, stage, seq, deadline)
            ack = wait_ack(dev, args.package, nonce, mode, seq, deadline)
            entry["ack"] = ack
            pid = ack.get("pid", pid)
            if control:
                check_control_ack(ack, stage)
            else:
                check_ack(ack, stage, mode, previous, earlier)
            if stage == "initial" and mode == "gpu":
                # Recorded before judging, so a refused driver still names itself in the evidence.
                record["gles"] = ack.get("gles")
                problem = gles_problem(record["gles"], args.lab_arm64)
                if problem:
                    raise Failure(f"{stage}: {problem}")
            if stage == "rebind":
                entry["generation_matches_replaced_atlas"] = \
                    ack["native"]["generations"] == previous["native"]["generations"]
            try:
                screens = None if args.lab_arm64 else out / "screens"
                entry["pixels"] = verify_pixels(dev, ack, stage, mode, deadline, screens, control)
            except Failure as e:
                if len(e.args) > 1:
                    entry["pixels"] = e.args[1]
                raise
            entry["result"] = "pass"
            previous = earlier[stage] = ack
        seq = len(stages)
        deadline = time.monotonic() + args.stage_timeout
        broadcast(dev, args.package, nonce, "finish", seq, deadline)
        ack = wait_ack(dev, args.package, nonce, mode, seq, deadline)
        finished = True
        record["finish"] = ack
        if not ack["ok"]:
            raise Failure(f"finish: {ack['error']}")
        if control:
            result = ack.get("result", {})
            if (ack.get("noAtlasControl") is not True or result.get("created") != 0 or
                    result.get("destroyed") != 0 or result.get("liveAtCleanup") != 0):
                raise Failure(f"finish: control cleanup touched image atlases: {result}")
        record["result"] = "pass"
    except Failure as e:
        record["error"] = e.args[0]
        failed = record
        if record["stages"] and "result" not in record["stages"][-1]:
            failed = record["stages"][-1]
            failed["result"] = "fail"
        if isinstance(e, LateAck):
            failed["late_ack"] = e.args[1]
        if not finished:
            try:
                seq = len(record["stages"]) + 100
                deadline = time.monotonic() + 10
                broadcast(dev, args.package, nonce, "finish", seq, deadline)
                record["finish"] = wait_ack(dev, args.package, nonce, mode, seq, deadline)
            except Failure as cleanup:
                record["finish_error"] = cleanup.args[0]
    finally:
        record["stages_executed"] = sum(1 for s in record["stages"] if s.get("result") == "pass")
        record["stages_planned"] = len(stages)
        log = out / "logs" / f"{mode}{'-control' if control else ''}-logcat.txt"
        if args.lab_arm64:
            # Tag filters and reused pids can catch other apps: a lab unit keeps no logcat at all.
            record["log_error"] = "lab unit: logcat not kept"
        else:
            try:
                selector = [f"--pid={pid}"] if pid else ["-s", f"{TAG}:V", "Burin:V", "AndroidRuntime:E"]
                log.write_bytes(dev.run("logcat", "-d", "-v", "threadtime", *selector, check=False))
            except Failure as e:
                record["log_error"] = e.args[0]
        try:
            dev.shell("am", "force-stop", args.package)
        except Failure as e:
            record["force_stop_error"] = e.args[0]
            record["result"] = "fail"
    return record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check-elf", metavar="SO", help="only check SO against --abi, no device")
    parser.add_argument("--abi", choices=sorted(ELF_MACHINE), default="x86_64")
    parser.add_argument("--adb")
    parser.add_argument("--serial")
    parser.add_argument("--out")
    parser.add_argument("--package")
    parser.add_argument("--apk")
    parser.add_argument("--aapt", help="aapt or aapt2 used to read the --apk manifest package before --install")
    parser.add_argument("--lab-arm64", action="store_true",
                        help="target a named physical arm64-v8a lab unit instead of an emulator")
    parser.add_argument("--preflight", action="store_true",
                        help="only check the target and that --package is absent")
    parser.add_argument("--install", action="store_true",
                        help="install --apk only if --package is absent; uninstall it afterwards")
    parser.add_argument("--modes", default="cpu,gpu")
    parser.add_argument("--stage-timeout", type=float, default=30.0)
    parser.add_argument("--skip-surface", action="store_true")
    parser.add_argument("--control-no-atlas", action="store_true",
                        help="GPU session without any image atlas: initial and finish only")
    args = parser.parse_args()
    if not math.isfinite(args.stage_timeout) or args.stage_timeout <= 0:
        parser.error("--stage-timeout must be finite and positive")
    if args.check_elf:
        problem = elf_problem(Path(args.check_elf).read_bytes(), args.abi)
        if problem:
            print(f"{args.check_elf}: {problem}", file=sys.stderr)
        return 1 if problem else 0
    if not (args.adb and args.serial and args.package and (args.out or args.preflight)):
        parser.error("--adb, --serial, --package and --out are required")
    if args.install and not (args.apk and args.aapt):
        parser.error("--install requires --apk and --aapt")
    if args.lab_arm64 and (args.package != PACKAGE or not (args.install or args.preflight)):
        # Only a fixture install made by this run may be started, force-stopped or removed.
        parser.error(f"--lab-arm64 requires --package {PACKAGE} and --install")
    modes = [m for m in args.modes.split(",") if m]
    if not modes or any(m not in ("cpu", "gpu") for m in modes) or len(set(modes)) != len(modes):
        parser.error("--modes takes cpu, gpu or cpu,gpu")
    if args.control_no_atlas and modes != ["gpu"]:
        parser.error("--control-no-atlas requires --modes gpu")
    dev = Device(args.adb, args.serial)

    def redact(value):
        return scrub(value, args.serial) if args.lab_arm64 else value

    if args.preflight:
        try:
            verify_target(dev, args.lab_arm64)
            if package_present(dev, args.package):
                raise Failure(f"{args.package} is already installed; refusing to replace it")
        except Failure as e:
            print(redact(f"preflight: {e.args[0]}"), file=sys.stderr)
            return 1
        return 0
    out = Path(args.out)
    (out / "logs").mkdir(parents=True, exist_ok=True)
    if not args.lab_arm64:
        (out / "screens").mkdir(parents=True, exist_ok=True)
    nonce = secrets.token_hex(8)
    evidence = {"serial": "<lab-unit>" if args.lab_arm64 else args.serial, "package": args.package,
                "nonce": nonce, "modes": {},
                "tolerance_lsb": TOLERANCE, "stable_captures": STABLE_CAPTURES,
                "stage_timeout_s": args.stage_timeout, "control_no_atlas": args.control_no_atlas,
                "target": {"kind": "physical-lab-arm64" if args.lab_arm64 else "emulator-x86_64",
                           "note": "pixel correctness only; elapsed times are not performance data"
                                   + ("" if args.lab_arm64 else "; emulator GPU mode is not hardware evidence")},
                "result": "fail"}
    if args.apk:
        evidence["apk_sha256"] = hashlib.sha256(Path(args.apk).read_bytes()).hexdigest()
    status = 1
    with interruptible():
        try:
            if args.install:
                # Only the package that cleanup will remove may be installed: check the manifest first.
                evidence["apk_package"] = apk_package(args.aapt, args.apk)
                if evidence["apk_package"] != args.package:
                    raise Failure(f"APK manifest package {evidence['apk_package']!r} is not {args.package}")
            verify_target(dev, args.lab_arm64)
            evidence["device"] = {k: dev.prop(k) for k in
                                  ("ro.build.version.sdk", "ro.product.model", "ro.product.cpu.abi",
                                   "ro.build.fingerprint")}
            with contextlib.ExitStack() as stack:
                if args.install:
                    stack.enter_context(fresh_install(dev, args.package, args.apk, evidence))
                for mode in modes:
                    verify_target(dev, args.lab_arm64)
                    record = run_mode(dev, args, mode, nonce, out)
                    evidence["modes"][mode] = record
                    label = f"{mode}-control" if args.control_no_atlas else mode
                    with open(out / "logs" / f"{label}-stages.jsonl", "w") as f:
                        for entry in record["stages"]:
                            f.write(json.dumps(redact(entry)) + "\n")
            if args.install and not evidence.get("uninstalled"):
                raise Failure(f"could not uninstall {args.package} after the run")
            planned = sum(r["stages_planned"] for r in evidence["modes"].values())
            executed = sum(r["stages_executed"] for r in evidence["modes"].values())
            evidence["checks_planned"], evidence["checks_executed"] = planned, executed
            passed = (len(evidence["modes"]) == len(modes) and executed > 0 and executed == planned and
                      all(r["result"] == "pass" for r in evidence["modes"].values()))
            evidence["result"] = "pass" if passed else "fail"
            status = 0 if passed else 1
        except Failure as e:
            evidence["error"] = e.args[0]
        except Interrupted as e:
            evidence["error"] = f"interrupted by {signal.Signals(e.args[0]).name}"
            status = 128 + e.args[0]
        finally:
            (out / "evidence.json").write_text(json.dumps(redact(evidence), indent=2) + "\n")
    for mode, record in evidence["modes"].items():
        print(redact(f"{mode}: {record['result']} ({record['stages_executed']}/{record['stages_planned']} "
                     f"stages)" + (f" - {record['error']}" if "error" in record else "")))
        if "force_stop_error" in record:
            print(redact(f"{mode}: {record['force_stop_error']}"), file=sys.stderr)
    if "error" in evidence:
        print(redact(f"error: {evidence['error']}"), file=sys.stderr)
    kind = " (no-atlas GPU control, not the atlas test)" if args.control_no_atlas else ""
    print(f"overall{kind}: {evidence['result']} - evidence in {out / 'evidence.json'}")
    return status


if __name__ == "__main__":
    sys.exit(main())
