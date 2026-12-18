"""Check that only the intended pixel rejection satisfies the parity control."""
from subprocess import CompletedProcess
import unittest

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


if __name__ == "__main__":
    unittest.main()
