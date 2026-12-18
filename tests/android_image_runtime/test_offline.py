"""Offline guards for check.py and run.sh: no device, no SDK, a fake adb only.

python3 -I tests/android_image_runtime/test_offline.py
"""
import contextlib
import importlib.util
import io
import json
import os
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
# Answers target, package and install queries; everything else (am, screencap) fails naming the serial.
FAKE_ADB = """#!/bin/sh
echo "$*" >> "$FAKE_DIR/log"
eval "last=\\${$#}"
case "$*" in
    *" get-state") echo device; exit 0 ;;
    *" get-devpath") echo "$FAKE_DEVPATH"; exit 0 ;;
    *" shell getprop "*) sed -n "s/^$last=//p" "$FAKE_DIR/props"; exit 0 ;;
    *"pm list packages"*) [ -f "$FAKE_DIR/list_fail" ] && exit 1
        [ -f "$FAKE_DIR/present" ] && echo "package:%s"; exit 0 ;;
    *" install "*) [ -n "$FAKE_INSTALL_FAIL" ] && exit 1
        [ -n "$FAKE_SLOW_INSTALL" ] && { touch "$FAKE_DIR/installing"; sleep 1; }; touch "$FAKE_DIR/present"
        [ -n "$FAKE_LIST_FAIL_AFTER_INSTALL" ] && touch "$FAKE_DIR/list_fail"; exit 0 ;;
    *" uninstall "*) [ -n "$FAKE_UNINSTALL_FAIL" ] && exit 1; rm -f "$FAKE_DIR/present"; exit 0 ;;
    *" shell am start "*) [ -n "$FAKE_HANG_ON_START" ] && { touch "$FAKE_DIR/started"; exec sleep 30; } ;;
esac
echo "error: device '$2' refused" >&2
exit 1
""" % PKG
# Prints a badging line naming $FAKE_AAPT_PACKAGE (default the fixture), or $FAKE_AAPT_OUTPUT verbatim.
FAKE_AAPT = """#!/bin/sh
echo "aapt $*" >> "$FAKE_DIR/aapt_log"
[ "$1 $2" = "dump badging" ] || exit 2
[ -n "$FAKE_AAPT_FAIL" ] && exit 1
if [ -n "$FAKE_AAPT_OUTPUT" ]; then printf '%%s\\n' "$FAKE_AAPT_OUTPUT"; exit 0; fi
echo "package: name='${FAKE_AAPT_PACKAGE:-%s}' versionCode='1' versionName='1'"
echo "sdkVersion:'30'"
""" % PKG
FAKE_ENV = ("FAKE_INSTALL_FAIL", "FAKE_LIST_FAIL_AFTER_INSTALL", "FAKE_UNINSTALL_FAIL", "FAKE_SLOW_INSTALL",
            "FAKE_HANG_ON_START", "FAKE_AAPT_FAIL", "FAKE_AAPT_OUTPUT", "FAKE_AAPT_PACKAGE")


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

    def argv(self, serial, *args, lab=True, aapt=True):
        return ["--adb", str(self.adb), "--serial", serial, "--out", str(self.dir / "out"), "--apk", str(self.apk),
                "--modes", "gpu", "--stage-timeout", "1", *(["--lab-arm64"] if lab else []),
                *(["--aapt", str(self.aapt)] if aapt else []), *args]

    def main(self, serial, *args, lab=True, aapt=True):
        out = self.dir / "out"
        argv = ["check.py", *self.argv(serial, *args, lab=lab, aapt=aapt)]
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

    def test_failed_install_is_not_uninstalled(self):
        os.environ["FAKE_INSTALL_FAIL"] = "1"
        record = {}
        with self.assertRaises(check.Failure):
            with check.fresh_install(self.dev, PKG, "x.apk", record):
                self.fail("must not run")
        self.assertFalse(self.touched("uninstall"))
        self.assertNotIn("installed_by_run", record)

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

    def test_failed_cleanup_fails_emulator_run(self):
        os.environ["FAKE_UNINSTALL_FAIL"] = "1"
        self.props(EMULATOR)
        status, out, text = self.main("emulator-5554", "--package", PKG, "--install", lab=False)
        evidence = json.loads(text)
        self.assertEqual(status, 1)
        self.assertEqual(evidence["result"], "fail")
        self.assertTrue(evidence["installed_by_run"])
        self.assertFalse(evidence["uninstalled"])
        self.assertIn("uninstall_error", evidence)
        self.assertIn("-s emulator-5554 install --no-incremental -R " + str(self.apk), self.calls())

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

    def terminate_during(self, marker, signum=signal.SIGTERM):
        """Runs check.py in its own process, signals only that process once marker appears."""
        self.props(EMULATOR)
        (self.dir / "log").unlink(missing_ok=True)
        proc = subprocess.Popen([sys.executable, "-I", "-B", str(HERE / "check.py"),
                                 *self.argv("emulator-5554", "--package", PKG, "--install", lab=False)],
                                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            deadline = time.monotonic() + 20
            while not (self.dir / marker).exists():
                self.assertIsNone(proc.poll(), f"check.py exited before {marker}")
                self.assertLess(time.monotonic(), deadline, f"no {marker} within 20 s")
                time.sleep(0.02)
            proc.send_signal(signum)
            proc.communicate(timeout=30)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=10)
        (self.dir / marker).unlink()
        return proc.returncode, json.loads((self.dir / "out" / "evidence.json").read_text())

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

    def run_sh(self, *args):
        return subprocess.run(["sh", str(HERE / "run.sh"), "--adb", str(self.adb), *args],
                              stdin=subprocess.DEVNULL, capture_output=True, text=True)

    def test_run_sh_refuses_before_any_adb_call(self):
        out = str(self.dir / "out")
        for args in (["--lab-arm64", "--serial", "LAB123", "--out", out],
                     ["--abi", "arm64-v8a", "--serial", "LAB123", "--out", out],
                     ["--build-only", "--serial", "LAB123", "--out", out],
                     ["--build-only", "--lab-arm64", "--abi", "arm64-v8a", "--out", out],
                     ["--abi", "mips", "--build-only", "--out", out],
                     ["--lab-arm64", "--abi", "arm64-v8a", "--out", out]):
            with self.subTest(args=args):
                self.assertNotEqual(self.run_sh(*args).returncode, 0)
        self.assertEqual(self.calls(), [])
        self.assertFalse(Path(out).exists())


if __name__ == "__main__":
    unittest.main()
