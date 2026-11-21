"""Catch unsafe output and comparison-boundary bugs that end-to-end timings cannot force."""

import base64
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
import tempfile
import unittest

from compare import compare, print_summary
from measurement import exited_kernels
from safety import SecretScanner
from scenarios import pool_cohort_ready, retained_kernel_pid


class PerformanceContract(unittest.TestCase):
    def test_pool_memory_requires_both_held_kernels_and_the_sharing_cohort(self):
        processes = [
            {"pid": 1, "kind": "zygote"},
            {"pid": 2, "kind": "forked"},
            {"pid": 3, "kind": "forked"},
            {"pid": 4, "kind": "forked"},
            {"pid": 5, "kind": "forked"},
        ]
        held = {"first": 2, "second": 3}
        self.assertTrue(pool_cohort_ready(held, processes, ("first", "second")))
        # A released first kernel leaves the spare count unchanged but changes PSS sharing.
        self.assertFalse(
            pool_cohort_ready(
                {"second": 3}, processes[0:1] + processes[2:], ("first", "second")
            )
        )
        self.assertFalse(pool_cohort_ready(held, processes[1:], ("first", "second")))
        self.assertFalse(pool_cohort_ready(held, processes[:-1], ("first", "second")))

    def test_measurement_changes_reset_only_the_baseline_not_the_ceiling(self):
        budgets = {"metrics": {"cost": {"ceiling": 200, "floor": 10, "kind": "disk"}}}
        candidate = self.result(150)
        candidate["gated"]["cost"]["measurement"] = "rested-v2"
        compare(candidate, self.result(100), budgets)
        self.assertEqual(candidate["verdict"], "pass")
        self.assertIsNone(candidate["gated"]["cost"]["baseline"])
        self.assertIn("baseline_skipped", candidate["gated"]["cost"])

        # The first passing measurement is a usable baseline for its contract.
        changed = self.result(161, 999)
        changed["gated"]["cost"]["measurement"] = "rested-v2"
        compare(changed, candidate, budgets)
        self.assertEqual(changed["gated"]["cost"]["verdict"], "regressed")
        self.assertNotIn("baseline_skipped", changed["gated"]["cost"])

        candidate["gated"]["cost"]["value"] = 201
        compare(candidate, self.result(100), budgets)
        self.assertEqual(candidate["gated"]["cost"]["verdict"], "over_budget")

    def test_a_replaced_kernel_cannot_be_measured_as_retained_cell_growth(self):
        original = retained_kernel_pid({"session": 100}, "session", None)
        self.assertEqual(
            retained_kernel_pid({"session": 100}, "session", original), 100
        )
        with self.assertRaisesRegex(AssertionError, "kernel changed"):
            retained_kernel_pid({"session": 101}, "session", original)
        with self.assertRaisesRegex(AssertionError, "released its kernel"):
            retained_kernel_pid({}, "session", original)

    def test_only_a_kernel_that_exited_mid_release_may_be_missing_from_the_tree(self):
        held = {"measured": 100, "released": 101}
        gone = {101}.__contains__
        # The daemon still holds a kernel its release is stopping: retake.
        self.assertEqual(exited_kernels(held, {100}, gone), [101])
        # A zombie the tree listed has no memory left to measure either.
        self.assertEqual(exited_kernels(held, {100, 101}, gone), [101])
        self.assertEqual(exited_kernels(held, {100, 101}, lambda pid: False), [])
        with self.assertRaisesRegex(RuntimeError, "live kernel 101 missing"):
            exited_kernels(held, {100}, lambda pid: False)

    def result(self, value, noise=0):
        return {
            "commit": "candidate",
            "mode": "replay",
            "gated": {"cost": {"value": value, "noise": noise}},
        }

    def test_baseline_noise_floor_and_absolute_budget_all_apply(self):
        budgets = {"metrics": {"cost": {"ceiling": 200, "floor": 10, "kind": "memory"}}}
        baseline = self.result(100, 5)
        baseline["commit"] = "baseline"
        self.assertEqual(
            compare(self.result(115), baseline, budgets)["verdict"], "pass"
        )
        self.assertEqual(
            compare(self.result(116), baseline, budgets)["gated"]["cost"]["verdict"],
            "regressed",
        )
        self.assertEqual(
            compare(self.result(201, 100), baseline, budgets)["gated"]["cost"][
                "verdict"
            ],
            "over_budget",
        )

    def test_byte_increase_is_not_hidden_by_memory_noise(self):
        budgets = {
            "metrics": {"cost": {"ceiling": 2000, "floor": 1000, "kind": "bytes"}}
        }
        self.assertEqual(
            compare(self.result(1011, 999), self.result(1000, 999), budgets)["verdict"],
            "fail",
        )

    def test_disk_regression_ignores_the_percentage_share(self):
        budgets = {
            "metrics": {"cost": {"ceiling": 600_000, "floor": 6_000, "kind": "disk"}}
        }
        baseline = self.result(446_000, 1_000)
        self.assertEqual(
            compare(self.result(451_000), baseline, budgets)["verdict"], "pass"
        )
        self.assertEqual(
            compare(self.result(457_000), baseline, budgets)["verdict"], "fail"
        )

    def test_absolute_process_cost_and_retained_growth_have_distinct_limits(self):
        budgets = {
            "metrics": {
                "cost": {
                    "ceiling": 200,
                    "floor": 10,
                    "kind": "memory",
                    "comparison": "absolute",
                }
            }
        }
        baseline = self.result(100)
        result = compare(self.result(199), baseline, budgets)
        self.assertEqual(result["verdict"], "pass")
        self.assertNotIn("regression_limit", result["gated"]["cost"])
        self.assertEqual(
            compare(self.result(201), baseline, budgets)["verdict"], "fail"
        )

        # Retained BEAM gates still catch growth even if the candidate is noisy.
        budgets["metrics"]["cost"]["comparison"] = "regression"
        result = compare(self.result(116, 100), baseline, budgets)
        self.assertEqual(result["gated"]["cost"]["verdict"], "regressed")
        self.assertEqual(result["gated"]["cost"]["regression_limit"], 110)
        with self.assertRaises(ValueError):
            budgets["metrics"]["cost"]["comparison"] = "typo"
            compare(self.result(199), baseline, budgets)

    def test_summary_explains_failures_and_recomparison_discards_stale_acceptance(self):
        budgets = {"metrics": {"cost": {"ceiling": 200, "floor": 10, "kind": "disk"}}}
        result = compare(self.result(150), self.result(100), budgets)
        output = io.StringIO()
        with redirect_stdout(output):
            print_summary(result)
        self.assertIn("performance verdict: fail", output.getvalue())
        self.assertIn("regression limit 110.0", output.getvalue())
        self.assertIn("perf/accepted.toml", output.getvalue())

        result["gated"]["cost"]["value"] = 201
        compare(result, budgets=budgets)
        self.assertNotIn("accept", result["gated"]["cost"])
        self.assertNotIn("regression_limit", result["gated"]["cost"])
        output = io.StringIO()
        with redirect_stdout(output):
            print_summary(result)
        self.assertIn("perf/budgets.toml", output.getvalue())
        self.assertNotIn("perf/accepted.toml", output.getvalue())

    def test_rejects_credentials_split_across_sse_deltas_without_replacing_output(self):
        secret = "private-value-for-this-test"
        scanner = SecretScanner(extra=[secret])
        chunks = [secret[:11], secret[11:]]
        body = "".join(
            "data: " + json.dumps({"choices": [{"delta": {"content": chunk}}]}) + "\n\n"
            for chunk in chunks
        )
        recording = {"status": 200, "body": base64.b64encode(body.encode()).decode()}
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "output.json"
            path.write_text("previous output")
            with self.assertRaisesRegex(ValueError, "credential value"):
                scanner.write_json(path, recording)
            self.assertEqual(path.read_text(), "previous output")

    def test_rejects_encoded_credentials_and_key_shapes(self):
        scanner = SecretScanner(extra=["test-secret-value"])
        for content in ("test%2Dsecret%2Dvalue", "sk-" + "x" * 32):
            with self.assertRaises(ValueError):
                scanner.check(content)


if __name__ == "__main__":
    unittest.main()
