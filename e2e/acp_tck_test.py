"""Run the upstream ACP compatibility kit against the checkout's stdio adapter."""

import json
import subprocess
import tempfile
from typing import Any

from acp_support import answered
from harness import ROOT, Albedo, Provider, Reply, latest_user, python, text
from scratch import ROOT as REPORT_DIR

# Partition the v2 conformance suite into four disjoint -k shards so pytest-xdist
# distributes the ~130s v2 run across workers. The fourth shard negates the
# first three, so newly added upstream test files are never dropped.
_V2_SHARD_1 = "test_session_capabilities"
_V2_SHARD_2 = (
    "test_authentication or test_background or test_batch or test_cancel "
    "or test_client_capabilities or test_cursors or test_diagnostics "
    "or test_enums or test_errors or test_extensibility or test_idempotency"
)
_V2_SHARD_3 = (
    "test_informational or test_initial_config or test_initialize "
    "or test_item_controls or test_jsonrpc or test_patches or test_permission"
)


def test_upstream_v1() -> None:
    run_kit(1)


def test_upstream_v2_session_capabilities() -> None:
    run_kit(2, expression=_V2_SHARD_1)


def test_upstream_v2_protocol_a() -> None:
    run_kit(2, expression=f"({_V2_SHARD_2}) and not ({_V2_SHARD_1})")


def test_upstream_v2_protocol_b() -> None:
    run_kit(2, expression=f"({_V2_SHARD_3}) and not ({_V2_SHARD_1} or {_V2_SHARD_2})")


def test_upstream_v2_rest() -> None:
    run_kit(2, expression=f"not ({_V2_SHARD_1} or {_V2_SHARD_2} or {_V2_SHARD_3})")


def run_kit(version: int, *, expression: str | None = None) -> None:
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
        command = [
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
        ]
        if expression is not None:
            command += ["-k", expression]
        command += [
            "--",
            app.env.get("ALBEDO_TEST_CLI", str(ROOT / "cli/bin/albedo")),
            "acp",
        ]
        result = subprocess.run(command, env=app.env, check=False)  # noqa: S603
        # With -k, acp-tck sets exit code 1 whenever deselected mandatory
        # requirements are marked NOT_TESTED, while pytest errors (usage,
        # collection, internal, or empty selection) keep exit code >= 2.
        allowed = (0, 1) if expression is not None else (0,)
        assert result.returncode in allowed, (
            f"acp-tck exited {result.returncode} (report: {report.name})"
        )
        verdict = json.load(report)["verdict"]
        assert not verdict.get("blocked_by_auth"), f"blocked by auth in {report.name}"
        assert not verdict.get("blocked_by_version_mismatch"), (
            f"version mismatch in {report.name}"
        )
        passed = 0
        for tier, counts in verdict["tier_counts"].items():
            assert counts["FAIL"] == 0, f"{tier} failures in {report.name}"
            passed += counts["PASS"]
        assert passed > 0, f"no requirements passed in {report.name}"
