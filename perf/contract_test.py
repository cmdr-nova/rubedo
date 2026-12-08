"""Catch unsafe output and comparison-boundary bugs that end-to-end timings cannot
force."""

import base64
import io
import json
import sys
import tempfile
from contextlib import redirect_stdout
from pathlib import Path
from typing import Any

# The perf modules import each other as top-level modules, as perf/run.py
# does when it runs as a script.
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import pytest
from hypothesis import given
from hypothesis import strategies as st
from perf.run import context_metrics, derived

import hypothesis_profiles  # noqa: F401
from compare import compare, print_summary
from measurement import exited_kernels
from safety import SecretScanner
from scenarios import (
    KernelReleased,
    ReleaseLog,
    await_pool,
    pool_cohort_ready,
    retained_kernel_pid,
)


@given(
    request_mb=st.integers(min_value=1, max_value=10),
    steps=st.integers(min_value=1, max_value=1000),
    cost=st.integers(min_value=1, max_value=100_000),
)
def test_context_cost_uses_final_body_bytes_not_total_wire_bytes(
    request_mb: int, steps: int, cost: int
) -> None:
    def point(label: str, count: int, value: int) -> dict[str, Any]:
        return {
            "label": label,
            "count": count,
            "beam": {"total": value + 200, "heap_slack": 200, "binary": 0},
            "processes": [{"kind": "daemon", "uss": value}],
            "work": {"reductions": value * 5, "at_us": 0, "harness": 0},
        }

    run = {
        "checkpoints": [
            point("ready", 0, 1000),
            point("context", steps, 1000 + cost),
        ],
        "turns": [
            {
                "turn": 2,
                "peak_beam_blocks": cost * 2,
                "peak_daemon_uss": cost * 3,
                "wall_ms": steps * 7,
            }
        ],
        "requests": [
            {"request_bytes": 50_000, "sent": 1000},
            {"request_bytes": request_mb * 1_000_000, "sent": 2000},
        ],
    }
    measured = context_metrics(run)
    assert measured["peak_beam_blocks_per_mb"] == (cost * 2 / request_mb)
    assert measured["retained_beam_per_mb"] == (cost / request_mb)
    assert measured["peak_daemon_uss_per_mb"] == (cost * 3 / request_mb)
    assert measured["retained_daemon_uss_per_mb"] == (cost / request_mb)
    assert measured["reductions_per_step_per_mb"] == (cost * 5 / steps / request_mb)
    assert measured["wall_ms_per_step"] == 7


@staticmethod
def context_run(
    before: tuple[int, int, int],
    after: tuple[int, int, int],
    steps: int = 300,
) -> dict[str, Any]:
    """A context run whose checkpoints read `before` and `after` as
    (reductions, harness reductions, microseconds)."""

    def point(label: str, count: int, work: tuple[int, int, int]) -> dict[str, Any]:
        reductions, harness, at_us = work
        return {
            "label": label,
            "count": count,
            "beam": {"total": 0, "heap_slack": 0, "binary": 0},
            "processes": [],
            "work": {"reductions": reductions, "harness": harness, "at_us": at_us},
        }

    return {
        "checkpoints": [point("ready", 0, before), point("context", steps, after)],
        "turns": [{"turn": 2, "peak_beam_blocks": 0, "wall_ms": 1}],
        "requests": [{"request_bytes": 1_000_000}],
    }


@given(
    start=st.integers(min_value=0, max_value=10**12),
    daemon=st.integers(min_value=1, max_value=10**9),
    sampler=st.integers(min_value=0, max_value=10**8),
    sampled=st.integers(min_value=0, max_value=10**8),
    micros=st.integers(min_value=1, max_value=10**9),
)
def test_context_work_leaves_out_only_the_harness_sampler(
    start: int, daemon: int, sampler: int, sampled: int, micros: int
) -> None:
    """However long the loop ran and however busy the sampler was, the
    gated work is the daemon's reductions, and the total keeps both."""
    run = context_run(
        (start, sampler, 0), (start + daemon + sampled, sampler + sampled, micros)
    )
    measured = context_metrics(run)
    assert measured["reductions_per_step_per_mb"] == (daemon / 300)
    assert measured["total_reductions_per_step_per_mb"] == ((daemon + sampled) / 300)
    assert measured["work_seconds"] == pytest.approx(micros / 1e6)


@given(
    total=st.integers(min_value=-(10**6), max_value=10**6),
    sampled=st.integers(min_value=0, max_value=10**6),
)
def test_context_work_that_is_not_positive_fails_the_run(
    total: int, sampled: int
) -> None:
    """A broken count must not reach the gate as a cheap loop: one at or
    below zero fails instead of reading as an improvement."""
    run = context_run((10**7, 0, 0), (10**7 + total, sampled, 1))
    if total - sampled > 0:
        assert context_metrics(run)["reductions_per_step_per_mb"] > 0
    else:
        with pytest.raises(AssertionError):
            context_metrics(run)


def test_context_gate_names_its_measurement_and_keeps_the_total() -> None:
    """Records before this measurement gated every reduction under the same
    name; a different tag keeps them from becoming its baseline."""
    run = context_run((0, 0, 0), (9_000, 1_000, 1))
    gated = derived({"context": [run]})
    assert (
        gated["context_reductions_per_step_per_mb"].get("measurement", "legacy")
        != "legacy"
    )
    assert gated["context_total_reductions_per_step_per_mb"]["value"] == pytest.approx(
        9_000 / 300
    )
    old = {"value": 1.0, "noise": 0.0, "verdict": "pass", "commit": "old"}
    result = {
        "commit": "new",
        "gated": gated,
        "pending": [],
        "errors": {},
    }
    compare(result, {"commit": "old", "gated": dict.fromkeys(gated, old)})
    assert "baseline_skipped" in result["gated"]["context_reductions_per_step_per_mb"]
    assert (
        "baseline_skipped"
        not in result["gated"]["context_total_reductions_per_step_per_mb"]
    )


def test_pool_memory_requires_both_held_kernels_and_the_sharing_cohort() -> None:
    processes = [
        {"pid": 1, "kind": "zygote"},
        {"pid": 2, "kind": "forked"},
        {"pid": 3, "kind": "forked"},
        {"pid": 4, "kind": "forked"},
        {"pid": 5, "kind": "forked"},
    ]
    held = {"first": 2, "second": 3}
    assert pool_cohort_ready(held, processes, ("first", "second"))
    # A released first kernel leaves the spare count unchanged but changes PSS
    # sharing.
    assert not pool_cohort_ready(
        {"second": 3}, processes[0:1] + processes[2:], ("first", "second")
    )
    assert not pool_cohort_ready(held, processes[1:], ("first", "second"))
    assert not pool_cohort_ready(held, processes[:-1], ("first", "second"))


def test_measurement_changes_reset_only_the_baseline_not_the_ceiling() -> None:
    budgets = {"metrics": {"cost": {"ceiling": 200, "floor": 10, "kind": "disk"}}}
    candidate = candidate_result(150)
    candidate["gated"]["cost"]["measurement"] = "rested-v2"
    compare(candidate, candidate_result(100), budgets)
    assert candidate["verdict"] == "pass"
    assert candidate["gated"]["cost"]["baseline"] is None
    assert "baseline_skipped" in candidate["gated"]["cost"]

    # The first passing measurement is a usable baseline for its contract.
    changed = candidate_result(161, 999)
    changed["gated"]["cost"]["measurement"] = "rested-v2"
    compare(changed, candidate, budgets)
    assert changed["gated"]["cost"]["verdict"] == "regressed"
    assert "baseline_skipped" not in changed["gated"]["cost"]

    candidate["gated"]["cost"]["value"] = 201
    compare(candidate, candidate_result(100), budgets)
    assert candidate["gated"]["cost"]["verdict"] == "over_budget"


def test_a_replaced_kernel_cannot_be_measured_as_retained_cell_growth() -> None:
    class Log:
        def __init__(self, released: set[int]) -> None:
            self.pids = released

        def released(self, session: str, pid: int) -> bool:
            return session == "session" and pid in self.pids

        def tail(self) -> str:
            return "kernel 100 traceback"

    def gone(_pid: int) -> bool:
        return True

    logged, silent = Log({100}), Log(set())
    original = retained_kernel_pid({"session": 100}, "session", None, silent)
    assert (
        retained_kernel_pid({"session": 100}, "session", original, silent, gone) == 100
    )
    # The daemon logged releasing the measured kernel: void, so rerun.
    with pytest.raises(KernelReleased, match="pid 100 to 101"):
        retained_kernel_pid({"session": 101}, "session", original, logged, gone)
    with pytest.raises(KernelReleased, match="released its kernel"):
        retained_kernel_pid({}, "session", original, logged, gone)
    # Gone without a logged release: a crash, reported with the log.
    for held, now in (({"session": 101}, "101"), ({}, "None")):
        with pytest.raises(AssertionError) as caught:
            retained_kernel_pid(held, "session", original, silent, gone)
        assert not isinstance(caught.value, KernelReleased)
        for detail in (
            "kernel 100 exited without a logged release",
            now,
            "traceback",
        ):
            assert detail in str(caught.value)
    # Still running: the daemon lost it, logged release or not.
    for held in ({"session": 101}, {}):
        with pytest.raises(AssertionError) as caught:
            retained_kernel_pid(held, "session", original, logged, lambda pid: False)
        assert not isinstance(caught.value, KernelReleased)
        assert "still runs, untracked" in str(caught.value)


def test_a_pool_wait_is_void_once_a_held_session_logs_a_release() -> None:
    class Meter:
        def kernels(self) -> tuple[dict[str, int], list[dict[str, Any]]]:
            return {}, [{"pid": 1, "kind": "daemon"}]

    with tempfile.TemporaryDirectory() as directory:
        log = ReleaseLog(Path(directory) / "daemon.log")
        log.path.write_text("kernel released: session first pid 10 (automatic)\n")
        with pytest.raises(KernelReleased, match="session first released"):
            await_pool(Meter(), lambda held, _: False, "cohort", log, ("first",))
        # A release of a session the state does not need is no excuse.
        log.path.write_text("kernel released: session other pid 11 (automatic)\n")
        assert log.released("other")
        assert not log.released("first")


def test_the_release_log_matches_the_daemons_line_after_its_mark() -> None:
    with tempfile.TemporaryDirectory() as directory:
        log = ReleaseLog(Path(directory) / "daemon.log")
        assert not log.released("s", 10)
        log.path.write_text(
            "kernel released: session s pid 10 (automatic)\n"
            "kernel released: session t pid 20 (requested)\n"
        )
        assert log.released("s", 10)
        assert not log.released("s", 1)
        assert not log.released("t", 10)
        log.start = log.size()
        assert not log.released("s", 10)


def test_only_a_kernel_that_exited_mid_release_may_be_missing_from_the_tree() -> None:
    held = {"measured": 100, "released": 101}
    gone = {101}.__contains__
    # The daemon still holds a kernel its release is stopping: retake.
    assert exited_kernels(held, {100}, gone) == [101]
    # A zombie the tree listed has no memory left to measure either.
    assert exited_kernels(held, {100, 101}, gone) == [101]
    assert exited_kernels(held, {100, 101}, lambda pid: False) == []
    with pytest.raises(RuntimeError, match="live kernel 101 missing"):
        exited_kernels(held, {100}, lambda pid: False)


def candidate_result(value: float, noise: float = 0) -> dict[str, Any]:
    return {
        "commit": "candidate",
        "mode": "replay",
        "gated": {"cost": {"value": value, "noise": noise}},
    }


def test_baseline_noise_floor_and_absolute_budget_all_apply() -> None:
    budgets = {"metrics": {"cost": {"ceiling": 200, "floor": 10, "kind": "memory"}}}
    baseline = candidate_result(100, 5)
    baseline["commit"] = "baseline"
    assert compare(candidate_result(115), baseline, budgets)["verdict"] == "pass"
    assert (
        compare(candidate_result(116), baseline, budgets)["gated"]["cost"]["verdict"]
        == "regressed"
    )
    assert (
        compare(candidate_result(201, 100), baseline, budgets)["gated"]["cost"][
            "verdict"
        ]
        == "over_budget"
    )


def test_byte_increase_is_not_hidden_by_memory_noise() -> None:
    budgets = {"metrics": {"cost": {"ceiling": 2000, "floor": 1000, "kind": "bytes"}}}
    assert (
        compare(candidate_result(1011, 999), candidate_result(1000, 999), budgets)[
            "verdict"
        ]
        == "fail"
    )


def test_advisory_drift_keeps_the_absolute_budget_blocking() -> None:
    budgets = {
        "metrics": {"cost": {"ceiling": 200, "kind": "bytes"}},
        "advisory_drift": True,
    }
    baseline = candidate_result(100)
    result = compare(candidate_result(150), baseline, budgets)
    assert result["gated"]["cost"]["verdict"] == "regressed"
    assert result["verdict"] == "pass"
    assert compare(candidate_result(201), baseline, budgets)["verdict"] == "fail"


def test_disk_regression_ignores_the_percentage_share() -> None:
    budgets = {
        "metrics": {"cost": {"ceiling": 600_000, "floor": 6_000, "kind": "disk"}}
    }
    baseline = candidate_result(446_000, 1_000)
    assert compare(candidate_result(451_000), baseline, budgets)["verdict"] == "pass"
    assert compare(candidate_result(457_000), baseline, budgets)["verdict"] == "fail"


def test_absolute_process_cost_and_retained_growth_have_distinct_limits() -> None:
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
    baseline = candidate_result(100)
    result = compare(candidate_result(199), baseline, budgets)
    assert result["verdict"] == "pass"
    assert "regression_limit" not in result["gated"]["cost"]
    assert compare(candidate_result(201), baseline, budgets)["verdict"] == "fail"

    # Retained BEAM gates still catch growth even if the candidate is noisy.
    budgets["metrics"]["cost"]["comparison"] = "regression"
    result = compare(candidate_result(116, 100), baseline, budgets)
    assert result["gated"]["cost"]["verdict"] == "regressed"
    assert result["gated"]["cost"]["regression_limit"] == 110
    with pytest.raises(ValueError):
        budgets["metrics"]["cost"]["comparison"] = "typo"
        compare(candidate_result(199), baseline, budgets)


def test_summary_explains_failures_and_recomparison_discards_stale_acceptance() -> None:
    budgets = {"metrics": {"cost": {"ceiling": 200, "floor": 10, "kind": "disk"}}}
    result = compare(candidate_result(150), candidate_result(100), budgets)
    output = io.StringIO()
    with redirect_stdout(output):
        print_summary(result)
    assert "performance verdict: fail" in output.getvalue()
    assert "regression limit 110.0" in output.getvalue()
    assert "perf/accepted.toml" in output.getvalue()

    result["gated"]["cost"]["value"] = 201
    compare(result, budgets=budgets)
    assert "accept" not in result["gated"]["cost"]
    assert "regression_limit" not in result["gated"]["cost"]
    output = io.StringIO()
    with redirect_stdout(output):
        print_summary(result)
    assert "perf/budgets.toml" in output.getvalue()
    assert "perf/accepted.toml" not in output.getvalue()


def test_rejects_credentials_split_across_sse_deltas_without_replacing_output() -> None:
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
        with pytest.raises(ValueError, match="credential value"):
            scanner.write_json(path, recording)
        assert path.read_text() == "previous output"


def test_rejects_encoded_credentials_and_key_shapes() -> None:
    scanner = SecretScanner(extra=["test-secret-value"])
    for content in ("test%2Dsecret%2Dvalue", "sk-" + "x" * 32):
        with pytest.raises(ValueError):
            scanner.check(content)
