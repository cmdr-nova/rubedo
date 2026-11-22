"""Run the upstream ACP v1 compatibility kit against the checkout's stdio adapter."""

import json
import subprocess
import tempfile
import unittest

from harness import ROOT, Albedo, Provider, exclusive, latest_user, text
from scratch import ROOT as REPORT_DIR


class AcpCompatibilityTests(unittest.TestCase):
    @exclusive
    def test_upstream_v1(self):
        cancel_prompt = "Keep this turn open for the compatibility test."
        provider = Provider(
            lambda request: text(
                "ok", delay=0.5 if latest_user(request) == cancel_prompt else 0
            )
        )
        self.addCleanup(provider.close)
        with (
            Albedo(provider) as app,
            tempfile.NamedTemporaryFile(
                dir=REPORT_DIR, prefix="albedo-acp-tck-", suffix=".json", delete=False
            ) as report,
        ):
            print(f"ACP compatibility report: {report.name}", flush=True)
            subprocess.run(
                [
                    "acp-tck",
                    "--protocol-version",
                    "1",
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
                self.assertEqual(counts["FAIL"], 0, f"{tier} failures in {report.name}")
