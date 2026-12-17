"""Check that only the intended pixel rejection satisfies the parity control."""
from subprocess import CompletedProcess
import unittest

from gpu_parity import record_comparison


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


if __name__ == "__main__":
    unittest.main()
