"""Opt-in mixed runtime admission measurement through the shared daemon harness.

Run with e2e/run.py and this file's absolute path. JSONL samples go to
ALBEDO_ADMISSION_REPORT (default /tmp/albedo-admission-measure.jsonl).
"""

import json
import os
import unittest
from pathlib import Path

from harness import ROOT, Albedo, Provider, exclusive, text
from inspect_support import Inspection


@exclusive
class AdmissionMeasurementTests(unittest.TestCase):
    def test_mixed_burst(self) -> None:
        provider = Provider(lambda request: text("ready"))
        self.addCleanup(provider.close)
        report = Path(
            os.environ.get(
                "ALBEDO_ADMISSION_REPORT", "/tmp/albedo-admission-measure.jsonl"
            )
        )
        report.unlink(missing_ok=True)

        def prepare(app: Albedo) -> None:
            app.daemon.env["ALBEDO_INSPECT"] = "1"
            app.daemon.env["ALBEDO_ADMISSION_MEASURE"] = str(report)

        with Albedo(provider, prepare=prepare) as app:
            sessions = [app.session() for _ in range(24)]
            probe = Inspection(
                app,
                ROOT
                / "apps/albedo/test/albedo/manual/albedo_admission_measure_probe.erl",
            )
            ids = ",".join(f'<<"{session}">>' for session in sessions)
            result = probe.evaluate(
                "io:put_chars(Call(albedo_admission_measure_probe, burst_json, "
                f'[[{ids}], <<"{app.workspace}">>]))',
                timeout=240,
            )
            summary = json.loads(result)
            with report.open("a") as output:
                output.write(json.dumps({"event": "burst_outcomes", **summary}) + "\n")
            self.assertEqual(summary["failures"], 0, summary["outcomes"])
            self.assertGreater(report.stat().st_size, 0)
