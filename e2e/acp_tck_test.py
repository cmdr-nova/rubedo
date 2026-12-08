"""Run the upstream ACP compatibility kit against the checkout's stdio adapter."""

import json
import subprocess
import tempfile
from typing import Any

from acp_support import answered
from harness import ROOT, Albedo, Provider, Reply, latest_user, python, text
from scratch import ROOT as REPORT_DIR


def test_upstream_v1() -> None:
    run_kit(1)


def test_upstream_v2() -> None:
    run_kit(2)


def run_kit(version: int) -> None:
    cancel_prompt = "Keep this turn open for the compatibility test."

    def reply(request: dict[str, Any]) -> Reply:
        if cancel_prompt in str(latest_user(request)):
            return text("ok", delay=1)
        if version == 2 and not answered(request):
            return python(
                "from pathlib import Path\nfrom uuid import uuid4\n"
                "Path(f'acp-{uuid4()}.txt').write_text('ok')"
            )
        return text("ok")

    with (
        Provider(reply) as provider,
        Albedo(provider) as app,
        tempfile.NamedTemporaryFile(
            dir=REPORT_DIR, prefix="albedo-acp-tck-", suffix=".json", delete=False
        ) as report,
    ):
        print(f"ACP compatibility report: {report.name}", flush=True)
        subprocess.run(  # noqa: S603
            [  # noqa: S607
                "acp-tck",
                # The kit waits a tenth of this, from 0.5 to 2 seconds, after
                # each probe to conclude that nothing more is coming. The
                # default 30 seconds made those waits most of a 220-second
                # run; every turn here answers in well under 5 seconds, even
                # under test/manual/stress.py, with the same passes and skips.
                "--timeout",
                "5",
                "--protocol-version",
                str(version),
                "--cancel-prompt",
                cancel_prompt,
                "--report-json",
                report.name,
                "--agent-cwd",
                str(app.workspace),
                "--",
                app.env.get("ALBEDO_TEST_CLI", str(ROOT / "cli/bin/albedo")),
                "acp",
            ],
            env=app.env,
            check=True,
        )
        for tier, counts in json.load(report)["verdict"]["tier_counts"].items():
            assert counts["FAIL"] == 0, f"{tier} failures in {report.name}"
