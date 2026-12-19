"""Check that only the intended pixel rejection satisfies the parity control."""
import contextlib
import io
import json
from pathlib import Path
from subprocess import CalledProcessError, CompletedProcess
import tempfile
import unittest
from unittest import mock

import gpu_parity
from gpu_parity import record_budget, record_comparison


def failure(count, error="MetalParityFailed"):
    report = f"metal-parity: PASS=false pixels=15360 mismatched={count} max_delta=255 mae=0.32\nerror: {error}"
    return CompletedProcess([], 1, stdout=report)


class ParityReport(unittest.TestCase):
    def test_preserve_failed_measurement(self):
        evidence = {}
        with self.assertRaises(RuntimeError):
            record_comparison(failure(77), evidence, True)
        self.assertEqual(evidence["parity"], dict(passed=False, pixels=15360,
                                                 mismatched=77, max_delta=255, mae=0.32))

    def test_require_exact_control(self):
        record_comparison(failure(160), {}, False)
        for result in (failure(159), failure(161), failure(160, "DriverError")):
            with self.assertRaises(RuntimeError):
                record_comparison(result, {}, False)

    def test_record_multiply_budget(self):
        report = ("metal-parity: PASS=false pixels=15360 mismatched=2 max_delta=3 mae=0.01\n"
                  "multiply-gpu: PASS=false pixels=15360 over_budget=2 max_delta=3 max_excess=1 "
                  "max_delta_mul0=1 max_delta_mul1=3 max_delta_mul2=2 mae=0.0100\n")
        evidence = {}
        record_budget(CompletedProcess([], 1, stdout=report), evidence)
        self.assertEqual(evidence, {"multiply": {"multiply-gpu": dict(
            PASS=False, pixels=15360, over_budget=2, max_delta=3, max_excess=1,
            max_delta_mul0=1, max_delta_mul1=3, max_delta_mul2=2, mae=0.01)}})

    def test_report_renderer_identity(self):
        identity = "vendor=Mesa\nrenderer=llvmpipe (LLVM 17.0.6, 256 bits)\nversion=OpenGL ES 3.2\n"
        error = "metal-parity: readback failed\n"
        passed = "metal-parity: PASS=true pixels=15360 mismatched=0 max_delta=0 mae=0.0000\n"
        cases = [  # renderer exit, stdout, expected error, recorded device, device class
            (1, identity, CalledProcessError, dict(vendor="Mesa", renderer="llvmpipe (LLVM 17.0.6, 256 bits)",
                                                   version="OpenGL ES 3.2"), "software"),
            (1, "", CalledProcessError, None, None),
            (1, "renderer= \nvendor=Me", CalledProcessError, dict(renderer=" ", vendor="Me"), None),
            (0, "renderer=\t\nos=15.1\n", RuntimeError, dict(renderer="\t", os="15.1"), None),
            (0, "renderer=Apple M2\n", None, dict(renderer="Apple M2"), "device")]
        for code, stdout, raised, device, device_class in cases:
            def fake_run(command, **kwargs):
                # Stand in for the oracle, renderer and comparator without starting a process.
                if command[:2] == ["sh", "tests/metal_parity.sh"]:
                    command[3].write_bytes(bytes(64))
                    return CompletedProcess(command, code, stdout=stdout, stderr=error)
                fixture = command[2]
                if command[1] == "--export-metal":
                    fixture.mkdir()
                    (fixture / "inputs.sha256").write_bytes(bytes(32))
                    (fixture / "cpu.rgba").write_bytes(bytes(640))
                    return CompletedProcess(command, 0, stdout="")
                self.assertEqual(command[1], "--compare-metal")
                return CompletedProcess(command, 0, stdout=passed) if command[3].name == "metal.rgba" \
                    else failure(160)
            with self.subTest(stdout=stdout), tempfile.TemporaryDirectory() as tmp, \
                    mock.patch("gpu_parity.subprocess.run", side_effect=fake_run), \
                    mock.patch("gpu_parity.platform.platform", return_value="test-host"), \
                    mock.patch("sys.argv", ["gpu_parity.py", "metal", f"{tmp}/out", "--oracle", "oracle"]), \
                    contextlib.redirect_stdout(io.StringIO()):
                with self.assertRaises(raised) if raised else contextlib.nullcontext() as caught:
                    gpu_parity.main()
                report = Path(tmp, "out", "evidence.json").read_text(encoding="utf8")
                evidence = json.loads(report)
                self.assertEqual(evidence["status"], "failed" if raised else "passed")
                self.assertEqual((evidence.get("device"), evidence.get("device_class")), (device, device_class))
                self.assertNotIn("readback failed", report)
                if raised is CalledProcessError:
                    self.assertEqual((caught.exception.returncode, caught.exception.stderr), (1, error))


if __name__ == "__main__":
    unittest.main()
