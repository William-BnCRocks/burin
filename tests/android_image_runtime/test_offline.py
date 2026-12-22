"""Offline guards for check.py and run.sh: no device, no SDK, a fake adb only.

python3 -I tests/android_image_runtime/test_offline.py
"""
import contextlib
import gzip
import importlib.util
import io
import json
import os
import random
import signal
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("atlas_check", HERE / "check.py")
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

PKG = "dev.burin.imageatlasruntime"
USB = "usb:1-1"
EMULATOR = {"ro.build.version.sdk": "35", "ro.product.cpu.abi": "x86_64", "ro.kernel.qemu": "1",
            "ro.product.cpu.abilist": "x86_64,arm64-v8a", "ro.hardware": "ranchu",
            "ro.product.model": "sdk_gphone64_x86_64", "ro.product.device": "emu64x"}
PHONE = {"ro.build.version.sdk": "35", "ro.product.cpu.abi": "arm64-v8a", "ro.kernel.qemu": "",
         "ro.boot.qemu": "", "ro.product.cpu.abilist": "arm64-v8a", "ro.hardware": "tensor",
         "ro.product.model": "Lab Phone", "ro.product.device": "labphone", "ro.build.characteristics": "nosdcard"}
GLES = {"vendor": "Qualcomm", "renderer": "Adreno (TM) 740", "version": "OpenGL ES 3.2 V@0676.0"}
# Only tests that provide a synthetic control frame can complete a mode.
FAKE_ADB = """#!/bin/sh
echo "$*" >> "$FAKE_DIR/log"
eval "last=\\${$#}"
pause_operation() {
    trap 'exit 99' INT TERM
    touch "$FAKE_DIR/$1"
    tries=0
    while [ ! -f "$FAKE_DIR/resume" ]; do
        tries=$((tries + 1))
        [ "$tries" -lt 500 ] || exit 98
        sleep 0.02
    done
}
case "$*" in
    *" get-state") echo device; exit 0 ;;
    *" get-devpath") echo "$FAKE_DEVPATH"; exit 0 ;;
    *" shell getprop "*) sed -n "s/^$last=//p" "$FAKE_DIR/props"; exit 0 ;;
    *"pm list packages"*) [ -f "$FAKE_DIR/list_fail" ] && exit 1
        [ -f "$FAKE_DIR/present" ] && echo "package:%s"; exit 0 ;;
    *" install "*) [ -n "$FAKE_INSTALL_FAIL" ] && exit 1
        [ -n "$FAKE_SLOW_INSTALL" ] && pause_operation installing
        touch "$FAKE_DIR/present"
        [ -n "$FAKE_LIST_FAIL_AFTER_INSTALL" ] && touch "$FAKE_DIR/list_fail"; exit 0 ;;
    *" uninstall "*) [ -n "$FAKE_SLOW_UNINSTALL" ] && pause_operation uninstalling
        [ -n "$FAKE_UNINSTALL_FAIL" ] && exit 1; rm -f "$FAKE_DIR/present"; exit 0 ;;
    *" shell am force-stop "*) [ -f "$FAKE_DIR/stop_fail" ] && { echo denied >&2; exit 7; } ;;
    *" shell am start "*) [ -n "$FAKE_HANG_ON_START" ] && { touch "$FAKE_DIR/started"; exec sleep 30; } ;;
esac
if [ -f "$FAKE_DIR/frame" ]; then
    case "$*" in
        *" shell am start "*)
            while [ "$#" -gt 1 ] && [ "$1" != nonce ]; do shift; done
            sed "s/NONCE/$2/g" "$FAKE_DIR/initial" > "$FAKE_DIR/ack"
            echo "Status: ok"; exit 0 ;;
        *" shell am broadcast "*)
            while [ "$#" -gt 1 ] && [ "$1" != nonce ]; do shift; done
            sed "s/NONCE/$2/g" "$FAKE_DIR/finish" > "$FAKE_DIR/ack"
            echo "Broadcast completed"; exit 0 ;;
        *" shell logcat "*) cat "$FAKE_DIR/ack"; exit 0 ;;
        *" exec-out screencap") cat "$FAKE_DIR/frame"; exit 0 ;;
        *" logcat "*|*" shell am force-stop "*) exit 0 ;;
    esac
fi
echo "error: device '$2' refused" >&2
exit 1
""" % PKG
# Prints a badging line naming $FAKE_AAPT_PACKAGE (default the fixture), or $FAKE_AAPT_OUTPUT verbatim.
FAKE_AAPT = """#!/bin/sh
echo "aapt $*" >> "$FAKE_DIR/aapt_log"
[ "$1" = link ] && exit 0
[ "$1 $2" = "dump badging" ] || exit 2
[ -n "$FAKE_AAPT_FAIL" ] && exit 1
if [ -n "$FAKE_AAPT_OUTPUT" ]; then printf '%%s\\n' "$FAKE_AAPT_OUTPUT"; exit 0; fi
echo "package: name='${FAKE_AAPT_PACKAGE:-%s}' versionCode='1' versionName='1'"
echo "sdkVersion:'30'"
""" % PKG
FAKE_ENV = ("FAKE_INSTALL_FAIL", "FAKE_LIST_FAIL_AFTER_INSTALL", "FAKE_UNINSTALL_FAIL", "FAKE_SLOW_INSTALL",
            "FAKE_SLOW_UNINSTALL", "FAKE_HANG_ON_START", "FAKE_AAPT_FAIL", "FAKE_AAPT_OUTPUT", "FAKE_AAPT_PACKAGE")


# Run the actual callback and ACK serializer with a stand-in for the JNI string sink.
JNI = """
#define JNIEXPORT
#define JNICALL
typedef long long jlong;
typedef int jint;
typedef unsigned char jboolean;
typedef float jfloat;
typedef void *jobject, *jstring;
typedef const struct Methods *JNIEnv;
struct Methods { jstring (*NewStringUTF)(JNIEnv *, const char *); };
"""
PROBE = """
#include "atlas_runtime.c"
static BurinMobileRuntime rt;
const BurinMobileRuntime *burin_android_session_runtime_state(const BurinAndroidSession *s) { return &rt; }
uint8_t burin_android_session_is_gpu_mode(const BurinAndroidSession *s) { return 1; }
const uint8_t *burin_image_atlas_pixels_rgba(const BurinImageAtlasHandle *a, uint32_t *w,
                                            uint32_t *h, uint32_t *gen) { abort(); }
static jstring report(JNIEnv *env, const char *json) { puts(json); return NULL; }
int main(void) {
    struct Methods methods = {report};
    JNIEnv env = &methods;
    Fixture f = {0};
    unsigned width, height;
    while (scanf("%u%u%f%d", &width, &height, &rt.scale_factor, &f.has_regions) == 4) {
        rt.width = (uint32_t)((float)width / rt.scale_factor);
        rt.height = (uint32_t)((float)height / rt.scale_factor);
        FIXTURE(info)(&env, NULL, (jlong)(intptr_t)&f);
        const BurinInstance *draw = NULL;
        uint32_t n = 0;
        atlas_on_frame(&f, 0, rt.width, rt.height, rt.scale_factor, 0, NULL, &draw, &n);
        if (n != (f.has_regions ? 4U : 2U)) return 1;
        for (uint32_t i = 0; i < n; i++) {
            const float *r = draw[i].rect;
            printf("[%g,%g,%g,%g]\\n", r[0], r[1], r[2], r[3]);
        }
    }
}
"""


class Geometry(unittest.TestCase):
    def test_callback_and_oracle(self):
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            (tmp / "jni.h").write_text(JNI)
            (tmp / "probe.c").write_text(PROBE)
            subprocess.run([os.getenv("ZIG", "zig"), "build-obj", "-j2", HERE / "frame.zig", "-O", "ReleaseSafe",
                            "-fPIC", "-femit-bin=frame.o", "--cache-dir", "cache"], cwd=tmp, check=True)
            subprocess.run(["cc", "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wno-unused-parameter",
                            "-ffunction-sections", "-Wl,--gc-sections", "-I.", "-I", HERE,
                            "-I", HERE.parents[1] / "hosts/android", "-I", HERE.parents[1] / "include",
                            "probe.c", "frame.o", "-o", "probe"], cwd=tmp, check=True)
            rng = random.Random(197)
            sizes = [(400, 800, 1), (1081, 2101, 2.625), (800, 360, 1), (641, 321, 1.5),
                     (48, 64, 1), (72, 96, 1.5), (24, 32, 1), (1050, 2100, 2.625),
                     (352, 880, 1.1), (1080, 1920, 2.4)]
            sizes += [(rng.randrange(120, 2400), rng.randrange(160, 2400),
                       rng.choice((1, 1.25, 1.5, 2.625, 3.5))) for _ in range(20)]
            cases = [(w, h, density, control, full)
                     for w, full, density in sizes
                     for h in (full, full * 7 // 10, full, full * 7 // 10)
                     for control in (False, True)]
            data = "".join(f"{w} {h} {d} {int(not c)}\n" for w, h, d, c, _ in cases)
            lines = iter(subprocess.check_output([tmp / "probe"], input=data, text=True).splitlines())
            previous = {}
            for w, h, d, control, full in cases:
                native = json.loads(next(lines))
                rects = [json.loads(next(lines)) for _ in range(2 if control else 4)]
                for mode in (("gpu",) if control else ("cpu", "gpu")):
                    with self.subTest(width=w, height=h, density=d, control=control, mode=mode):
                        native["gpu"] = int(mode == "gpu")
                        key = w, full, d, control, mode
                        self.check_frame(native, rects, w, h, d, control, mode, previous.get(key))
                        previous[key] = rects, h
            self.assertIsNone(next(lines, None))

    def check_frame(self, native, rects, w, h, d, control, mode, previous):
        ack = dict(native=native, view=dict(width=w, height=h, left=7, top=13))
        d = struct.unpack("f", struct.pack("f", d))[0]
        self.assertEqual(rects[0], [0, 0, native["width"], native["height"]])
        if (w, h) == (352, 880):
            self.assertEqual(rects[0], [0, 0, 320, 800])
        if (w, h) == (1080, 1920):
            self.assertEqual(rects[0], [0, 0, 449, 799])
        layout = native["layout"]
        self.assertEqual(rects[1], [0, layout["footerTop"], native["width"], layout["footerHeight"]])
        for name, rect in zip(("normal", "multiply"), rects[2:]):
            x, width = layout[name]
            self.assertEqual(rect, [x, layout["quadTop"], width, layout["quadHeight"]])
        points = check.sample_points(ack)
        self.assertEqual(len(set((x, y) for _, x, y in points)), 26)
        self.assertCountEqual([r for r, _, _ in points],
                              ["normal"] * 9 + ["multiply"] * 9 + ["background"] * 5 + ["footer"] * 3)
        # Classify pixel centers against the emitted boxes, independently of sampling.
        colors = check.expectations("initial", mode, native, control)

        class Synthetic:
            def __init__(self, boxes, height, stretch=1):
                self.boxes = boxes
                self.sx = w / boxes[0][2] if mode == "gpu" else d
                self.sy = (height / boxes[0][3] if mode == "gpu" else d) * stretch

            def rgb(self, x, y):
                lx, ly = (x - 7 + 0.5) / self.sx, (y - 13 + 0.5) / self.sy
                color = (0, 0, 0)
                for name, (a, b, rw, rh) in zip(("background", "footer", "normal", "multiply"), self.boxes):
                    if a < lx < a + rw and b < ly < b + rh:
                        color = colors[name][0][1]
                return color

        frame = Synthetic(rects, h)
        self.assertTrue(check.evaluate(frame, ack, "initial", mode, control)[0])
        self.assertEqual(points[-1], ("footer", 7 + int(native["width"] * 0.75 * frame.sx),
                                      13 + int((rects[1][1] + rects[1][3] / 2) * frame.sy)))
        for _, x, y in points:
            self.assertTrue(7 <= x < w + 7 and 13 <= y < h + 13)
        if previous:
            old, old_h = previous
            for stretch in (1, h / old_h):
                stale = Synthetic(old, old_h, stretch)
                self.assertFalse(check.evaluate(stale, ack, "initial", mode, control)[0])
        bad = dict(native, layout=dict(layout, footerTop=layout["quadTop"] + layout["quadHeight"]))
        with self.assertRaises(check.Failure):
            check.sample_points(dict(ack, native=bad))


def control_frame(nonce):
    ack = dict(nonce=nonce, mode="gpu", seq=0, ok=True, boundAtlas=False, noAtlasControl=True, gles=GLES,
               view=dict(width=48, height=64, top=0, left=0),
               native=dict(width=48, height=64, scale=1, gpu=1, lastError=None, created=0,
                           destroyed=0, generations=[], background=[200, 180, 150, 255],
                           footer=[60, 90, 120, 255], tint=[1]*4, palettes={},
                           layout=dict(width=48, height=64, normal=[4, 18], multiply=[26, 18],
                                       quadTop=12, quadHeight=21, footerTop=43, footerHeight=5)))
    native = ack["native"]
    raw = struct.pack("<III", 48, 64, 1) + b"".join(
        bytes(native["footer" if 43 <= row < 48 else "background"]) * 48 for row in range(64))
    return ack, raw


class Deadlines(unittest.TestCase):
    def setUp(self):
        self.now = 0
        self.dev = mock.Mock()
        clock = mock.Mock(monotonic=lambda: self.now, sleep=self.advance)
        stack = contextlib.ExitStack()
        self.addCleanup(stack.close)
        stack.enter_context(mock.patch.object(check, "time", clock))
        self.screens = Path(stack.enter_context(tempfile.TemporaryDirectory()))
        self.ack, self.raw = control_frame("n")

    def advance(self, seconds):
        self.now += seconds

    def pixels(self, durations, screens=None):
        times = iter(durations)

        def capture(*args, timeout):
            self.assertEqual(timeout, 1 - self.now)
            duration = next(times)
            if isinstance(duration, Exception):
                raise duration
            self.advance(duration)
            return self.raw

        self.dev.run.side_effect = capture
        return check.verify_pixels(self.dev, self.ack, "initial", "gpu", 1, screens, True)

    def test_insufficient_space_and_stale_size_fail_explicitly(self):
        layout = self.ack["native"]["layout"]
        layout["quadHeight"] = 2
        with self.assertRaisesRegex(check.Failure, "distinct"):
            check.sample_points(self.ack)
        self.ack["view"]["height"] = 80
        with self.assertRaisesRegex(check.Failure, "inconsistent"):
            check.sample_points(self.ack)

    def test_capture_boundary(self):
        self.assertTrue(self.pixels([0.25, 0.75])["pass"])
        with self.assertRaisesRegex(check.Failure, "deadline"):
            self.pixels([])
        self.assertEqual(self.dev.run.call_count, 2)

    def test_late_match_keeps_evidence(self):
        with self.assertRaisesRegex(check.Failure, "deadline") as caught:
            self.pixels([0.25, 0.751], self.screens)
        detail = caught.exception.args[1]
        self.assertFalse(detail["pass"])
        self.assertEqual((detail["captures"], len(detail["samples"]), len(detail["history"])), (2, 26, 2))
        self.assertTrue(all(r["matched"] for r in detail["regions"].values()))
        self.assertEqual(detail["screenshot"], "gpu-control-initial-fail.screencap.gz")
        self.assertEqual(gzip.decompress((self.screens / detail["screenshot"]).read_bytes()), self.raw)

    def test_single_match_at_deadline_cannot_start_second_capture(self):
        with self.assertRaisesRegex(check.Failure, "deadline") as caught:
            self.pixels([1])
        self.assertEqual(caught.exception.args[1]["captures"], 1)
        self.assertFalse(caught.exception.args[1]["pass"])
        self.dev.run.assert_called_once()

    def test_timeout_retains_previous_frame(self):
        with self.assertRaisesRegex(check.Failure, "timed out") as caught:
            self.pixels([0.75, check.Failure("capture timed out")], self.screens)
        detail = caught.exception.args[1]
        self.assertEqual(detail["captures"], 1)
        self.assertTrue((self.screens / detail["screenshot"]).exists())

    def test_evaluation_counts_and_lab_has_no_screenshot(self):
        evaluate = check.evaluate

        def slow(*args):
            self.advance(0.125)
            return evaluate(*args)

        with mock.patch.object(check, "evaluate", slow), self.assertRaises(check.Failure) as caught:
            self.pixels([0.25, 0.625])
        self.assertIsNone(caught.exception.args[1]["screenshot"])
        self.assertEqual(caught.exception.args[1]["captures"], 2)

    def wait(self):
        return check.wait_ack(self.dev, PKG, "n", "gpu", 0, 1)

    def test_ack_boundary_and_late_exit_race(self):
        for retry in (True, False):
            for end in (1, 1.001):
                with self.subTest(retry=retry, end=end):
                    self.now = 0
                    steps = iter([("logcat", 0.25), ("pidof", 0.5)] * retry + [("logcat", end)])

                    def shell(command, *args, timeout, **kwargs):
                        expected, done = next(steps)
                        self.assertEqual(command, expected)
                        self.assertEqual(timeout, 1 - self.now)
                        self.now = done
                        return "ACK " + json.dumps(self.ack) if done == end else ""

                    self.dev.shell.side_effect = shell
                    if end == 1:
                        self.assertEqual(self.wait(), self.ack)
                    else:
                        with self.assertRaisesRegex(check.Failure, "late acknowledgement") as caught:
                            self.wait()
                        self.assertEqual(caught.exception.args[1], self.ack)

    def test_poll_sleep_cannot_start_another_call(self):
        self.now = 0.875
        self.dev.shell.side_effect = ["", "12"]
        with self.assertRaisesRegex(check.Failure, "deadline"):
            self.wait()
        self.assertEqual(self.now, 1)
        self.assertEqual(self.dev.shell.call_count, 2)

    def test_broadcast_at_deadline_leaves_no_time_for_ack(self):
        def shell(*args, timeout):
            self.advance(timeout)
            return "Broadcast completed"
        self.dev.shell.side_effect = shell
        check.broadcast(self.dev, PKG, "n", "resize", 6, 1)
        with self.assertRaisesRegex(check.Failure, "logcat.*deadline"):
            check.wait_ack(self.dev, PKG, "n", "gpu", 6, 1)
        self.dev.shell.assert_called_once()

    def test_broadcast_completion(self):
        def shell(*args, timeout):
            self.assertEqual(timeout, 0.25)
            self.advance(0.5)
            return "Broadcast completed"
        self.now = 0.75
        self.dev.shell.side_effect = shell
        with self.assertRaisesRegex(check.Failure, "deadline"):
            check.broadcast(self.dev, PKG, "n", "resize", 6, 1)

    def run_control(self, replies, stop_error=None):
        args = mock.Mock(control_no_atlas=True, package=PKG, lab_arm64=True, stage_timeout=1)
        replies = iter(replies)

        def shell(command, *args, timeout=None, **kwargs):
            if args[0] == "force-stop":
                if stop_error:
                    raise check.Failure(stop_error)
                return ""
            name, budget, elapsed, reply = next(replies)
            self.assertEqual((command, timeout), (name, budget))
            self.advance(elapsed)
            return reply

        self.dev.shell.side_effect = shell
        self.dev.run.return_value = self.raw
        return check.run_mode(self.dev, args, "gpu", "n", self.screens)

    def test_late_ack_fails_stage_and_cleanup_has_own_budget(self):
        cleanup = dict(self.ack, seq=101)
        record = self.run_control([
            ("am", 1, 0.25, "Status: ok"),
            ("logcat", 0.75, 1, "ACK " + json.dumps(self.ack)),
            ("am", 10, 0.25, "Broadcast completed"),
            ("logcat", 9.75, 0, "ACK " + json.dumps(cleanup)),
        ])
        self.assertEqual(record["result"], "fail")
        self.assertEqual(record["stages_executed"], 0)
        self.assertEqual(record["stages"][0]["late_ack"], self.ack)
        self.assertEqual(record["finish"], cleanup)
        self.dev.run.assert_not_called()
        self.dev.shell.assert_called_with("am", "force-stop", PKG)

    def test_stop_timeout_keeps_late_ack_and_primary_failure(self):
        record = self.run_control([
            ("am", 1, 0.25, "Status: ok"),
            ("logcat", 0.75, 1, "ACK " + json.dumps(self.ack)),
            ("am", 10, 0, "Broadcast completed"),
            ("logcat", 10, 0, "ACK " + json.dumps(dict(self.ack, seq=101))),
        ], "adb shell am force-stop timed out")
        self.assertEqual(record["result"], "fail")
        self.assertIn("late acknowledgement", record["error"])
        self.assertEqual(record["stages"][0]["late_ack"], self.ack)
        self.assertIn("force-stop timed out", record["force_stop_error"])

    def test_launch_and_finish_share_each_stage_budget(self):
        finish = dict(self.ack, seq=1, result=dict(created=0, destroyed=0, liveAtCleanup=0))
        record = self.run_control([
            ("am", 1, 0.25, "Status: ok"),
            ("logcat", 0.75, 0.25, "ACK " + json.dumps(self.ack)),
            ("am", 1, 0.25, "Broadcast completed"),
            ("logcat", 0.75, 0.25, "ACK " + json.dumps(finish)),
        ])
        self.assertEqual(record["result"], "pass")
        self.assertEqual([c.kwargs["timeout"] for c in self.dev.run.call_args_list], [0.5, 0.5])
        self.assertEqual(record["stages_executed"], 1)
        self.assertEqual(record["finish"], finish)
        self.assertEqual(record["gles"], GLES)

    def test_lab_gpu_needs_hardware_gles_before_pixels(self):
        software = dict(GLES, vendor="Google (NVIDIA)", renderer="Android Emulator OpenGL ES Translator")
        for gles, error in ((software, "software or emulated"), (None, "unreadable")):
            with self.subTest(gles=gles):
                self.now = 0
                self.dev.reset_mock()
                ack = dict(self.ack, gles=gles)
                record = self.run_control([
                    ("am", 1, 0.25, "Status: ok"),
                    ("logcat", 0.75, 0.25, "ACK " + json.dumps(ack)),
                    ("am", 10, 0.25, "Broadcast completed"),
                    ("logcat", 9.75, 0, "ACK " + json.dumps(dict(ack, seq=101))),
                ])
                self.assertEqual((record["result"], record["stages_executed"]), ("fail", 0))
                self.assertIn(error, record["error"])
                self.assertEqual(record["gles"], gles)
                self.dev.run.assert_not_called()


class Target(unittest.TestCase):
    def test_emulator_default(self):
        self.assertIsNone(check.target_problem("emulator-5554", EMULATOR, False))
        self.assertIsNotNone(check.target_problem("emulator-5554", {**EMULATOR, "ro.kernel.qemu": ""}, False))
        self.assertIsNotNone(check.target_problem("emulator-5554", {**EMULATOR, "ro.product.cpu.abi": "arm64-v8a"},
                                                  False))
        # Without the lab opt-in a physical phone is never a target.
        self.assertIsNotNone(check.target_problem("LAB123", PHONE, False, USB))

    def test_lab_unit(self):
        self.assertIsNone(check.target_problem("LAB123", PHONE, True, USB))
        refused = [("emulator-5554", {}, USB), ("10.0.0.2:5555", {}, USB), ("", {}, USB),
                   ("LAB123", {}, ""), ("LAB123", {}, "unknown"), ("LAB123", {}, "pci:0"),
                   ("LAB123", {"ro.build.version.sdk": "34"}, USB), ("LAB123", {"ro.build.version.sdk": ""}, USB),
                   ("LAB123", {"ro.product.cpu.abi": "armeabi-v7a"}, USB),
                   ("LAB123", {"ro.product.cpu.abilist": ""}, USB),
                   ("LAB123", {"ro.boot.qemu": "1"}, USB), ("LAB123", {"ro.kernel.qemu": "?"}, USB),
                   ("LAB123", {"ro.hardware": ""}, USB), ("LAB123", {"ro.product.model": ""}, USB),
                   ("LAB123", {"ro.hardware": "ranchu"}, USB), ("LAB123", {"ro.product.device": "generic_arm64"}, USB),
                   ("LAB123", {"ro.build.characteristics": "emulator"}, USB)]
        for serial, change, devpath in refused:
            with self.subTest(serial=serial, change=change, devpath=devpath):
                self.assertIsNotNone(check.target_problem(serial, {**PHONE, **change}, True, devpath))
        self.assertIsNotNone(check.target_problem("LAB123", EMULATOR, True, USB))

    def test_gles_identity(self):
        angle = dict(GLES, vendor="Google Inc. (ARM)", renderer="ANGLE (ARM, Vulkan 1.3.0 (Mali-G715 (0x92020010)))")
        for gles in (GLES, angle):
            self.assertIsNone(check.gles_problem(gles, True))
        # An emulator records any readable driver; software GPU mode is already not hardware evidence.
        swiftshader = dict(GLES, renderer="ANGLE (Google, Vulkan 1.3.0 (SwiftShader Device (Subzero)))")
        self.assertIsNone(check.gles_problem(swiftshader, False))
        refused = [None, {}, {"error": "eglInitialize failed"}, dict(GLES, renderer=""), dict(GLES, version=None),
                   swiftshader, dict(GLES, renderer="llvmpipe (LLVM 15.0.7, 256 bits)"),
                   dict(GLES, renderer="Android Emulator OpenGL ES Translator (Apple M2)"),
                   dict(GLES, vendor="Mesa", renderer="virgl (Mali-G78)")]
        for gles in refused:
            with self.subTest(gles=gles):
                self.assertIsNotNone(check.gles_problem(gles, True))
        for gles in refused[:5]:
            self.assertIsNotNone(check.gles_problem(gles, False))

    def test_scrub_keeps_json_numbers_for_digit_serial(self):
        value = {"tolerance": 2, "timeout": 2.0, "msg": "device '2' gone", "nonce": "a2b2", "list": ["2", 22]}
        self.assertEqual(check.scrub(value, "2"), {"tolerance": 2, "timeout": 2.0, "msg": "device '<lab-unit>' gone",
                                                   "nonce": "a2b2", "list": ["<lab-unit>", 22]})


def elf(machine, aligns):
    header = bytearray(64)
    header[:6] = b"\x7fELF\x02\x01"
    struct.pack_into("<H", header, 18, machine)
    struct.pack_into("<Q", header, 32, 64)
    struct.pack_into("<HH", header, 54, 56, len(aligns))
    phdrs = b"".join(struct.pack("<IIQQQQQQ", 1, 5, 0, 0, 0, 0, 0, a) for a in aligns)
    return bytes(header) + phdrs


class Elf(unittest.TestCase):
    def test_alignment_and_machine(self):
        self.assertIsNone(check.elf_problem(elf(183, [16384, 65536]), "arm64-v8a"))
        self.assertIsNone(check.elf_problem(elf(62, [16384]), "x86_64"))
        self.assertIsNotNone(check.elf_problem(elf(183, [16384, 4096]), "arm64-v8a"))
        self.assertIsNotNone(check.elf_problem(elf(62, [16384]), "arm64-v8a"))
        self.assertIsNotNone(check.elf_problem(b"not elf", "x86_64"))


@unittest.skipIf(os.name == "nt", "fake adb is a POSIX shell script")
class FakeAdb(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.dir = Path(scratch.name)
        environment = mock.patch.dict(os.environ)
        environment.start()
        self.addCleanup(environment.stop)
        self.adb = self.dir / "adb"
        self.adb.write_text(FAKE_ADB)
        self.adb.chmod(0o755)
        self.aapt = self.dir / "aapt2"
        self.aapt.write_text(FAKE_AAPT)
        self.aapt.chmod(0o755)
        self.apk = self.dir / "x.apk"
        self.apk.write_bytes(b"apk")
        os.environ["FAKE_DIR"] = str(self.dir)
        os.environ["FAKE_DEVPATH"] = USB
        for k in FAKE_ENV:
            os.environ.pop(k, None)
        self.props(PHONE)
        self.dev = check.Device(str(self.adb), "LAB123")

    def props(self, props):
        (self.dir / "props").write_text("".join(f"{k}={v}\n" for k, v in props.items()))

    def calls(self):
        log = self.dir / "log"
        return log.read_text().splitlines() if log.exists() else []

    def touched(self, *words):
        return [c for c in self.calls() if any(w in c.split() for w in words)]

    def argv(self, serial, *args, lab=True, aapt=True, stage_timeout=1):
        return ["--adb", str(self.adb), "--serial", serial, "--out", str(self.dir / "out"), "--apk", str(self.apk),
                "--modes", "gpu", "--stage-timeout", str(stage_timeout), *(["--lab-arm64"] if lab else []),
                *(["--aapt", str(self.aapt)] if aapt else []), *args]

    def main(self, serial, *args, lab=True, aapt=True, stage_timeout=1):
        out = self.dir / "out"
        argv = ["check.py", *self.argv(serial, *args, lab=lab, aapt=aapt, stage_timeout=stage_timeout)]
        with mock.patch.object(sys, "argv", argv), contextlib.redirect_stdout(io.StringIO()), \
                contextlib.redirect_stderr(io.StringIO()):
            status = check.main()
        text = (out / "evidence.json").read_text() if (out / "evidence.json").exists() else None
        return status, out, text

    def test_refuses_preexisting_package(self):
        (self.dir / "present").touch()
        with self.assertRaises(check.Failure):
            with check.fresh_install(self.dev, PKG, "x.apk", {}):
                self.fail("must not run")
        self.assertFalse(self.touched("install", "uninstall"))
        self.assertTrue((self.dir / "present").exists())

    def test_install_uses_literal_R_then_cleans_up(self):
        record = {}
        with check.fresh_install(self.dev, PKG, "x.apk", record):
            self.assertTrue((self.dir / "present").exists())
        self.assertIn("-s LAB123 install --no-incremental -R x.apk", self.calls())
        self.assertFalse([c for c in self.calls() if c == "help" or "--no-replace" in c])
        self.assertEqual(record, {"install_flags": ["--no-incremental", "-R"],
                                  "installed_by_run": True, "uninstalled": True})

    def test_shielded_calls_keep_timeouts_and_restore_normal_launch(self):
        with mock.patch.object(subprocess, "run", wraps=subprocess.run) as run:
            with check.fresh_install(self.dev, PKG, "x.apk", {}):
                self.assertTrue(check.package_present(self.dev, PKG))
            self.assertFalse(check.package_present(self.dev, PKG))
        self.assertEqual([(call.args[0][3], call.kwargs["timeout"], call.kwargs["start_new_session"])
                          for call in run.call_args_list], [
            ("shell", 60, False), ("install", 300, True),
            ("shell", 60, False), ("shell", 60, False),
            ("uninstall", 120, True), ("shell", 60, True), ("shell", 60, False),
        ])

    def test_failed_install_is_not_uninstalled(self):
        os.environ["FAKE_INSTALL_FAIL"] = "1"
        record = {}
        with self.assertRaises(check.Failure):
            with check.fresh_install(self.dev, PKG, "x.apk", record):
                self.fail("must not run")
        self.assertFalse(self.touched("uninstall"))
        self.assertNotIn("installed_by_run", record)

    def test_install_timeout_leaves_unknown_package_alone(self):
        run = subprocess.run

        def timeout_install(cmd, **kwargs):
            if cmd[3:4] == ["install"]:
                (self.dir / "present").touch()
                raise subprocess.TimeoutExpired(cmd, kwargs["timeout"])
            return run(cmd, **kwargs)

        with mock.patch.object(subprocess, "run", timeout_install):
            status, _, text = self.main("LAB123", "--package", PKG, "--install")
        evidence = json.loads(text)
        self.assertEqual(status, 1)
        self.assertIn("timed out", evidence["error"])
        self.assertEqual(evidence["install_result"], "unknown")
        self.assertNotIn("installed_by_run", evidence)
        self.assertNotIn("uninstalled", evidence)
        self.assertTrue((self.dir / "present").exists())
        self.assertFalse(self.touched("uninstall", "start", "force-stop"))

    def test_faulting_presence_check_still_uninstalls(self):
        os.environ["FAKE_LIST_FAIL_AFTER_INSTALL"] = "1"
        record = {}
        with self.assertRaises(check.Failure):
            with check.fresh_install(self.dev, PKG, "x.apk", record):
                self.fail("must not run")
        self.assertEqual(len(self.touched("uninstall")), 1)
        self.assertFalse((self.dir / "present").exists())
        # The removal could not be confirmed, so it is not claimed.
        self.assertTrue(record["installed_by_run"])
        self.assertFalse(record["uninstalled"])
        self.assertIn("uninstall_error", record)

    def passing_control(self):
        initial, frame = control_frame("NONCE")
        finish = dict(initial, seq=1, result=dict(created=0, destroyed=0, liveAtCleanup=0))
        for name, ack in (("initial", initial), ("finish", finish)):
            (self.dir / name).write_text("ACK " + json.dumps(dict(ack, stage=name)) + "\n")
        (self.dir / "frame").write_bytes(frame)

    def test_force_stop_failure_after_passing_and_failing_stage(self):
        self.passing_control()
        (self.dir / "stop_fail").touch()
        for ok in (True, False):
            with self.subTest(ok=ok):
                if not ok:
                    initial = self.dir / "initial"
                    ack = json.loads(initial.read_text()[4:])
                    ack.update(ok=False, error="stage failed")
                    finish = self.dir / "finish"
                    finish.write_text("ACK " + json.dumps(dict(ack, seq=101)))
                    initial.write_text("ACK " + json.dumps(ack))
                status, _, text = self.main("LAB123", "--package", PKG, "--install", "--control-no-atlas")
                evidence = json.loads(text)
                mode = evidence["modes"]["gpu"]
                self.assertEqual((status, mode["result"]), (1, "fail"))
                self.assertIn(f"force-stop {PKG} exited 7: denied", mode["force_stop_error"])
                self.assertEqual(mode["stages_executed"], int(ok))
                if ok:
                    self.assertTrue(mode["stages"][0]["pixels"]["pass"])
                    self.assertTrue(mode["finish"]["ok"])
                else:
                    self.assertIn("stage failed", mode["error"])
                self.assertTrue(evidence["uninstalled"])

    def test_failed_cleanup_fails_emulator_run(self):
        self.props(EMULATOR)
        self.passing_control()
        for fail in (False, True):
            with self.subTest(fail=fail), mock.patch.dict(os.environ, FAKE_UNINSTALL_FAIL="1" if fail else ""):
                (self.dir / "log").unlink(missing_ok=True)
                status, _, text = self.main("emulator-5554", "--package", PKG, "--install",
                                            "--control-no-atlas", lab=False, stage_timeout=10)
                evidence = json.loads(text)
                mode = evidence["modes"]["gpu"]
                self.assertEqual(mode["result"], "pass")
                self.assertEqual((mode["stages_executed"], mode["stages_planned"]), (1, 1))
                self.assertTrue(mode["stages"][0]["pixels"]["pass"])
                self.assertTrue(mode["finish"]["ok"])
                self.assertTrue(evidence["installed_by_run"])
                self.assertEqual(self.touched("install", "uninstall"), [
                    f"-s emulator-5554 install --no-incremental -R {self.apk}",
                    f"-s emulator-5554 uninstall {PKG}",
                ])
                self.assertEqual((self.dir / "present").exists(), fail)
                self.assertEqual(evidence["uninstalled"], not fail)
                if fail:
                    self.assertEqual((status, evidence["result"]), (1, "fail"))
                    self.assertIn(f"adb uninstall {PKG} exited 1", evidence["uninstall_error"])
                    self.assertEqual(evidence["error"], f"could not uninstall {PKG} after the run")
                else:
                    self.assertEqual((status, evidence["result"]), (0, "pass"))
                    self.assertNotIn("uninstall_error", evidence)
                    self.assertNotIn("error", evidence)

    def test_direct_emulator_mode_without_install(self):
        self.props(EMULATOR)
        status, out, text = self.main("emulator-5554", "--package", PKG, lab=False)
        self.assertEqual(status, 1)
        self.assertNotIn("installed_by_run", json.loads(text))
        self.assertFalse(self.touched("install", "uninstall"))

    def test_lab_arguments_refused_before_any_adb_call(self):
        for args in (["--package", PKG], ["--package", "com.example.other", "--install"],
                     ["--install"]):
            with self.subTest(args=args), self.assertRaises(SystemExit):
                self.main("LAB123", *args)
        self.assertEqual(self.calls(), [])

    def test_lab_refuses_non_usb_and_preinstalled_untouched(self):
        os.environ["FAKE_DEVPATH"] = "unknown"
        self.assertEqual(self.main("LAB123", "--package", PKG, "--install")[0], 1)
        os.environ["FAKE_DEVPATH"] = USB
        (self.dir / "present").touch()
        self.assertEqual(self.main("LAB124", "--package", PKG, "--install")[0], 1)
        self.assertFalse(self.touched("install", "uninstall", "force-stop", "start"))
        self.assertTrue((self.dir / "present").exists())

    def test_lab_proof_output_with_digit_serial(self):
        status, out, text = self.main("2", "--package", PKG, "--install")
        evidence = json.loads(text)
        self.assertEqual(status, 1)
        self.assertEqual((evidence["tolerance_lsb"], evidence["stage_timeout_s"]), (2, 1.0))
        self.assertEqual(evidence["serial"], "<lab-unit>")
        self.assertIn("'<lab-unit>'", evidence["modes"]["gpu"]["error"])
        self.assertNotIn("'2'", text)
        self.assertTrue(evidence["installed_by_run"] and evidence["uninstalled"])
        self.assertEqual(evidence["apk_package"], PKG)
        self.assertFalse((out / "screens").exists())
        self.assertFalse(list((out / "logs").glob("*logcat*")))
        self.assertFalse([c for c in self.calls() if "logcat" in c and "threadtime" in c])
        calls = self.calls()
        install = calls.index(f"-s 2 install --no-incremental -R {self.apk}")
        self.assertFalse([c for c in calls[:install] if "force-stop" in c or " am " in f" {c} "])

    def test_install_needs_fixture_manifest_before_any_adb_call(self):
        self.props(EMULATOR)
        with self.assertRaises(SystemExit):
            self.main("emulator-5554", "--package", PKG, "--install", lab=False, aapt=False)
        cases = [({"FAKE_AAPT_PACKAGE": "com.example.other"}, "manifest package 'com.example.other'"),
                 ({"FAKE_AAPT_FAIL": "1"}, "exited 1"),
                 ({"FAKE_AAPT_OUTPUT": "sdkVersion:'30'"}, "0 package names"),
                 ({"FAKE_AAPT_OUTPUT": f"package: name='{PKG}'\npackage: name='x'"}, "2 package names"),
                 ({"missing": "1"}, "dump badging failed")]
        for env, error in cases:
            for lab, serial in ((False, "emulator-5554"), (True, "LAB123")):
                with self.subTest(env=env, lab=lab), mock.patch.dict(os.environ, env):
                    if "missing" in env:
                        self.aapt.rename(self.dir / "gone")
                    try:
                        status, out, text = self.main(serial, "--package", PKG, "--install", lab=lab)
                    finally:
                        if "missing" in env:
                            (self.dir / "gone").rename(self.aapt)
                    self.assertEqual(status, 1)
                    self.assertIn(error, json.loads(text)["error"])
        self.assertEqual(self.calls(), [])

    def wrapper_command(self):
        # Stub every build tool. Exercise the actual shell, checker and ELF gate.
        sdk = self.dir
        jar = sdk / "platforms/android-35/android.jar"
        jar.parent.mkdir(parents=True)
        jar.touch()
        (sdk / "lib.so").write_bytes(elf(62, [16384]))
        for name in ("zig", "d8", "apksigner", "zipalign", "kotlinc", "bin/java", "bin/keytool",
                     "toolchains/llvm/prebuilt/linux-x86_64/bin/x86_64-linux-android30-clang"):
            tool = sdk / name
            tool.parent.mkdir(parents=True, exist_ok=True)
            tool.write_text("""#!/bin/sh
case "$1" in version) echo 0.17.1 ;; esac
while [ "$#" -gt 1 ]; do
    case "$1" in
        --prefix) mkdir -p "$2/lib"; touch "$2/lib/libburin.a" ;;
        --output) touch "$2/classes.dex" ;;
        --out) touch "$2" ;;
        -o) cp "$FAKE_DIR/lib.so" "$2" ;;
    esac
    shift
done
""")
            tool.chmod(0o755)
        os.environ.update(KOTLIN_COMPILE=str(sdk / "kotlinc"), KOTLIN_STDLIB=str(jar))
        return ["sh", str(HERE / "run.sh"), "--sdk", str(sdk), "--ndk", str(sdk),
                "--build-tools", str(sdk), "--java-home", str(sdk), "--zig", str(sdk / "zig"),
                "--python", sys.executable, "--adb", str(self.adb), "--serial", "emulator-5554",
                "--out", str(sdk / "out"), "--modes", "gpu", "--control-no-atlas", "--stage-timeout", "5"]

    def terminate_during(self, marker, signum=signal.SIGTERM, *, group=False, wrapper=False):
        """Signal only the new checker process or its private foreground group."""
        (self.dir / "resume").unlink(missing_ok=True)
        extras = ["--control-no-atlas"] if (self.dir / "frame").exists() else []
        self.props(EMULATOR)
        (self.dir / "log").unlink(missing_ok=True)
        cmd = self.wrapper_command() if wrapper else [
            sys.executable, "-I", "-B", str(HERE / "check.py"),
            *self.argv("emulator-5554", "--package", PKG, "--install", *extras, lab=False)]
        proc = subprocess.Popen(cmd,
                                start_new_session=True,
                                stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            deadline = time.monotonic() + 20
            while not (self.dir / marker).exists():
                self.assertIsNone(proc.poll(), f"check.py exited before {marker}")
                self.assertLess(time.monotonic(), deadline, f"no {marker} within 20 s")
                time.sleep(0.02)
            if group:
                self.assertEqual(os.getsid(proc.pid), proc.pid)
                self.assertEqual(os.getpgid(proc.pid), proc.pid)
                self.assertNotEqual(os.getpgrp(), proc.pid)
                os.killpg(proc.pid, signum)
            else:
                proc.send_signal(signum)
            (self.dir / "resume").touch()
            # Inherited pipes can stay open after an early wrapper exit.
            proc.wait(timeout=30)
            self.assertTrue((self.dir / "out/evidence.json").is_file())
        finally:
            (self.dir / "resume").touch()
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=10)
        (self.dir / marker).unlink()
        return proc.returncode, json.loads((self.dir / "out" / "evidence.json").read_text())

    def check_wrapper_interrupt(self, marker, sig):
        self.passing_control()
        status, evidence = self.terminate_during(marker, sig, group=sig == signal.SIGINT, wrapper=True)
        self.assertEqual(status, 128 + sig)
        self.assertEqual(evidence["error"], f"interrupted by {sig.name}")
        self.assertTrue(evidence["installed_by_run"] and evidence["uninstalled"])
        self.assertEqual(len(self.touched("uninstall")), 1)
        self.assertFalse((self.dir / "out/tmp").exists())

    def test_wrapper_returns_checker_failure_and_keeps_requested_scratch(self):
        self.props(EMULATOR)
        self.passing_control()
        (self.dir / "stop_fail").touch()
        result = subprocess.run([*self.wrapper_command(), "--keep-build"], capture_output=True,
                                stdin=subprocess.DEVNULL, timeout=30)
        self.assertEqual(result.returncode, 1, result.stderr)
        out = self.dir / "out"
        evidence = json.loads((out / "evidence.json").read_text())
        self.assertIn("denied", evidence["modes"]["gpu"]["force_stop_error"])
        self.assertTrue(evidence["uninstalled"])
        self.assertTrue((out / "tmp/signed.apk").exists())

    def test_wrapper_pid_term(self):
        os.environ["FAKE_HANG_ON_START"] = "1"
        self.check_wrapper_interrupt("started", signal.SIGTERM)

    def test_wrapper_group_interrupt_during_install(self):
        os.environ["FAKE_SLOW_INSTALL"] = "1"
        self.check_wrapper_interrupt("installing", signal.SIGINT)
        self.assertFalse(self.touched("start"))

    def test_signal_during_active_run_unwinds_through_cleanup(self):
        os.environ["FAKE_HANG_ON_START"] = "1"
        for signum in (signal.SIGTERM, signal.SIGINT):
            with self.subTest(signal=signum.name):
                status, evidence = self.terminate_during("started", signum)
                self.assertEqual(status, 128 + signum)
                self.assertEqual(evidence["error"], f"interrupted by {signum.name}")
                self.assertEqual(evidence["result"], "fail")
                self.assertTrue(evidence["installed_by_run"] and evidence["uninstalled"])
                self.assertEqual(len(self.touched("uninstall")), 1)
                self.assertFalse((self.dir / "present").exists())

    def test_sigterm_while_installing_still_uninstalls(self):
        os.environ["FAKE_SLOW_INSTALL"] = "1"
        status, evidence = self.terminate_during("installing")
        self.assertEqual(status, 128 + signal.SIGTERM)
        self.assertTrue(evidence["installed_by_run"] and evidence["uninstalled"])
        self.assertEqual(len(self.touched("uninstall")), 1)
        self.assertFalse(self.touched("start"))
        self.assertFalse((self.dir / "present").exists())

    def test_group_sigint_during_protected_operations(self):
        self.passing_control()
        for marker, flag in (("installing", "FAKE_SLOW_INSTALL"), ("uninstalling", "FAKE_SLOW_UNINSTALL")):
            with self.subTest(marker=marker), mock.patch.dict(os.environ, {flag: "1"}):
                status, evidence = self.terminate_during(marker, signal.SIGINT, group=True)
                self.assertEqual(status, 130)
                self.assertEqual(evidence["error"], "interrupted by SIGINT")
                self.assertEqual(evidence["result"], "fail")
                self.assertTrue(evidence.get("installed_by_run"))
                self.assertTrue(evidence["uninstalled"])
                self.assertNotIn("uninstall_error", evidence)
                self.assertEqual(len(self.touched("uninstall")), 1)
                self.assertFalse((self.dir / "present").exists())
                if marker == "installing":
                    self.assertFalse(self.touched("start"))
                else:
                    self.assertEqual(evidence["modes"]["gpu"]["result"], "pass")
        status, _, text = self.main("emulator-5554", "--package", PKG, "--install",
                                    "--control-no-atlas", lab=False)
        self.assertEqual(status, 0)
        self.assertTrue(json.loads(text)["uninstalled"])

    def run_sh(self, *args):
        return subprocess.run(["sh", str(HERE / "run.sh"), "--adb", str(self.adb),
                               "--sdk", str(self.dir / "missing-sdk"), *args],
                              stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10)

    def test_run_sh_refuses_before_any_adb_call(self):
        out = str(self.dir / "out")
        build_only = "--build-only takes no --serial or --lab-arm64"
        cases = [
            (["--lab-arm64", "--serial", "LAB123"], "--lab-arm64 requires --abi arm64-v8a"),
            (["--abi", "arm64-v8a", "--serial", "LAB123"],
             "device runs with --abi arm64-v8a need --lab-arm64 (or use --build-only)"),
            (["--build-only", "--serial", "LAB123"], build_only),
            (["--build-only", "--lab-arm64", "--abi", "arm64-v8a"], build_only),
            (["--abi", "mips", "--build-only"], "--abi takes x86_64 or arm64-v8a"),
        ]
        for args, diagnostic in cases:
            with self.subTest(args=args):
                result = self.run_sh(*args, "--out", out)
                self.assertEqual(result.returncode, 1)
                self.assertEqual(result.stderr.strip(), "android_image_runtime: " + diagnostic)
        missing_serial = self.run_sh("--lab-arm64", "--abi", "arm64-v8a", "--out", out)
        self.assertEqual(missing_serial.returncode, 2)
        self.assertTrue(missing_serial.stderr.startswith("usage: sh tests/android_image_runtime/run.sh "))
        self.assertIn("--lab-arm64 --abi arm64-v8a --serial S --out DIR", missing_serial.stderr)
        self.assertEqual(self.calls(), [])
        self.assertFalse(Path(out).exists())


if __name__ == "__main__":
    unittest.main()
