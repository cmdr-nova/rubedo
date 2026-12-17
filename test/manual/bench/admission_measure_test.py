"""Opt-in mixed runtime admission measurement through the shared daemon harness.

Run with `python3 -m pytest test/manual/bench/admission_measure_test.py`. JSONL samples
go to ALBEDO_ADMISSION_REPORT (default /tmp/albedo-admission-measure.jsonl).
"""

import json
import os
from pathlib import Path

from harness import ROOT, Albedo, Provider, text
from scenario_support.inspect_support import Inspection


def test_mixed_burst() -> None:
    provider = Provider(lambda request: text("ready"))
    report = Path(
        os.environ.get("ALBEDO_ADMISSION_REPORT", "/tmp/albedo-admission-measure.jsonl")
    )
    report.unlink(missing_ok=True)

    def prepare(app: Albedo) -> None:
        app.daemon.env["ALBEDO_INSPECT"] = "1"
        app.daemon.env["ALBEDO_ADMISSION_MEASURE"] = str(report)

    with provider, Albedo(provider, prepare=prepare) as app:
        sessions = [app.session() for _ in range(24)]
        probe = Inspection(
            app,
            ROOT / "apps/albedo/test/albedo/manual/albedo_admission_measure_probe.erl",
        )
        ids = ",".join(f'<<"{session}">>' for session in sessions)
        result = probe.evaluate(
            "io:put_chars(Call(albedo_admission_measure_probe, burst_json, "
            f'[[{ids}], <<"{app.workspace}">>]))',
            timeout=240,
        )
        summary = json.loads(result)
        with report.open("a", encoding="utf-8") as output:
            output.write(json.dumps({"event": "burst_outcomes", **summary}) + "\n")
        assert summary["failures"] == 0, summary["outcomes"]
        assert report.stat().st_size > 0
