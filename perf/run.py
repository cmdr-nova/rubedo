"""Measure fixed workloads using provider recordings and private snapshot daemons."""

import argparse
import os
import platform
import statistics
import subprocess
import sys
import time
from collections.abc import Callable, Sequence
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "test"))

import resources
from compare import compare, load, print_summary
from measurement import uss_by_kind
from safety import SecretScanner
from scenarios import (
    KERNEL_WARMUP_CELLS,
    NAMES,
    WARMUP_TURNS,
    KernelReleased,
    harness,
    pool_processes,
    run_scenario,
)


def summary(values: Sequence[float]) -> dict[str, Any]:
    middle = statistics.median(values)
    return {
        "median": middle,
        "mad": statistics.median(abs(value - middle) for value in values),
        "samples": values,
    }


def slope(points: Sequence[tuple[float, float]]) -> float:
    center = statistics.mean(x for x, _ in points)
    average = statistics.mean(y for _, y in points)
    return sum((x - center) * (y - average) for x, y in points) / sum(
        (x - center) ** 2 for x, _ in points
    )


def robust_slope(points: Sequence[tuple[float, float]]) -> float:
    """Theil-Sen: the median of every pairwise slope. A binary a socket or
    cache holds across one checkpoint moves BEAM memory 130 KB for that point
    alone, which a least-squares slope over 20 points cannot ignore."""
    return statistics.median(
        (y2 - y1) / (x2 - x1)
        for i, (x1, y1) in enumerate(points)
        for x2, y2 in points[i + 1 :]
        if x2 != x1
    )


def beam_kept(point: dict[str, Any]) -> int:
    """BEAM memory at a checkpoint without empty process heap space, which a
    GC resizes in steps, and without binaries no process references
    (albedo_perf_probe:heap_slack/0 and owned_binary/0)."""
    beam = point["beam"]
    unowned = beam["binary"] - beam.get("owned_binary", beam["binary"])
    return beam["total"] - beam.get("heap_slack", 0) - unowned


def memory_metrics(run: dict[str, Any]) -> dict[str, Any]:
    checkpoints = run["checkpoints"]
    if not checkpoints:
        return {}
    final = checkpoints[-1]
    result = {
        "retained_tree_pss": final["tree_pss"],
        "retained_tree_uss": final["tree_uss"],
    }
    result.update({"beam_" + key: value for key, value in final["beam"].items()})
    result["session_process_bytes"] = sum(
        item["bytes"] for item in final["sessions"].values()
    )
    result["kernel_uss"] = sum(
        item["uss"]
        for item in final["processes"]
        if item["kind"] in ("kernel", "forked")
    )
    return result


# SQLite copies WAL frames into the database at checkpoints, which a timer
# starts: how often a page is copied depends on when. Every other file's bytes
# follow from what the daemon wrote.
DATABASE = "home/albedo.sqlite"

# Attempts at a repetition whose measured kernel the daemon released. A
# release needs a stalled model wait, so a third in one repetition fails the
# run instead of being rerun again.
RELEASE_ATTEMPTS = 3


def appended(point: dict[str, Any]) -> int:
    """Bytes write calls gave every file but the database, by a checkpoint."""
    return sum(
        size for path, size in point["written_files"].items() if path != DATABASE
    )


def write_window(
    name: str, run: dict[str, Any]
) -> tuple[dict[str, Any], dict[str, Any]]:
    """The checkpoints a scenario's writes are counted between: long after
    warm-up, idle over its hour, any other from boot to the end."""
    points = run["checkpoints"]
    if name == "long":
        first = next(
            p for p in points if (p["label"], p["count"]) == ("turn", WARMUP_TURNS)
        )
    elif name == "idle":
        first = next(p for p in points if p["label"] == "idle")
    else:
        first = points[0]
    return first, points[-1]


def written_files(first: dict[str, Any], last: dict[str, Any]) -> dict[str, int]:
    """Bytes written per file between two checkpoints."""
    changes = {
        path: size - first["written_files"].get(path, 0)
        for path, size in last["written_files"].items()
    }
    return {path: size for path, size in changes.items() if size}


def write_report(name: str, runs: list[dict[str, Any]]) -> dict[str, Any]:
    """What the tree wrote over the scenario's window, and to which files
    (each file's median over the runs, largest first)."""
    windows = [write_window(name, run) for run in runs]
    files = [written_files(first, last) for first, last in windows]
    paths = {path for row in files for path in row}
    medians = {
        path: statistics.median(row.get(path, 0) for row in files) for path in paths
    }
    return {
        "from": [windows[0][0]["label"], windows[0][0]["count"]],
        "written": summary(
            [
                last["writes"]["written"] - first["writes"]["written"]
                for first, last in windows
            ]
        ),
        "boot": summary([run["checkpoints"][0]["writes"]["written"] for run in runs]),
        "files": dict(sorted(medians.items(), key=lambda item: -item[1])),
    }


def aggregate(name: str, runs: list[dict[str, Any]]) -> dict[str, Any]:
    memory = [memory_metrics(run) for run in runs]
    return {
        "runs": len(runs),
        "wall_ms": summary([run["wall_ms"] for run in runs]),
        "memory": {key: summary([row[key] for row in memory]) for key in memory[0]},
        "wire": runs[0]["wire"],
        "requests": runs[0]["requests"],
        "recordings": runs[0]["recordings"],
        "observations": runs,
    }


def warmup_retained(runs: list[dict[str, Any]]) -> dict[str, Any]:
    """Memory after the warm-up turns minus before the first turn; not gated."""

    def change(run: dict[str, Any], value: Callable[[dict[str, Any]], float]) -> float:
        points = {
            (point["label"], point["count"]): point for point in run["checkpoints"]
        }
        return value(points[("turn", WARMUP_TURNS)]) - value(points[("created", 0)])

    return {
        "turns": WARMUP_TURNS,
        "tree_uss": summary([change(run, lambda p: p["tree_uss"]) for run in runs]),
        "beam": summary([change(run, beam_kept) for run in runs]),
    }


def held_kernel(point: dict[str, Any], session: str) -> dict[str, Any]:
    """The process of the kernel a session holds at a checkpoint."""
    pid = point["kernels"][session]
    return next(item for item in point["processes"] if item["pid"] == pid)


def checkpoint_at(run: dict[str, Any], label: str, count: int) -> dict[str, Any]:
    return next(
        p for p in run["checkpoints"] if (p["label"], p["count"]) == (label, count)
    )


# The tag of context_reductions_per_step_per_mb: the daemon's reductions over the
# loop with the harness's sampler left out, repetitions one at a time. Records
# made before it gated every reduction in the VM under the same name.
CONTEXT_WORK_MEASUREMENT = "daemon-work-v2"


def loop_work(ready: dict[str, Any], final: dict[str, Any]) -> tuple[int, int, float]:
    """Reductions the daemon did between two checkpoints, and the whole VM's.

    Both checkpoints read the counter and the clock in one probe call. The
    sampler's own reductions are the harness's, so they leave the daemon's
    count. A count that is not positive is a broken measurement, not a cheap
    loop, and fails the run rather than reading as an improvement."""
    before, after = ready["work"], final["work"]
    total = after["reductions"] - before["reductions"]
    daemon = total - (after["harness"] - before["harness"])
    if daemon <= 0 or total <= 0:
        raise AssertionError(
            f"context loop counted {daemon} daemon and {total} total reductions"
        )
    return daemon, total, (after["at_us"] - before["at_us"]) / 1e6


def context_metrics(run: dict[str, Any]) -> dict[str, Any]:
    """Loop cost per decimal MB of final JSON request body: memory, the daemon's
    work per cell in reductions, and milliseconds per cell."""
    ready = checkpoint_at(run, "ready", 0)
    final = next(p for p in run["checkpoints"] if p["label"] == "context")
    turn = next(t for t in run["turns"] if t["turn"] == 2)
    request_bytes = run["requests"][-1]["request_bytes"]
    mb = request_bytes / 1_000_000
    daemon, total, seconds = loop_work(ready, final)
    result = {
        "steps": final["count"],
        "final_request_bytes": request_bytes,
        "peak_beam_blocks_per_mb": turn["peak_beam_blocks"] / mb,
        "retained_beam_per_mb": (beam_kept(final) - beam_kept(ready)) / mb,
        "reductions_per_step_per_mb": daemon / final["count"] / mb,
        "total_reductions_per_step_per_mb": total / final["count"] / mb,
        "work_seconds": seconds,
        "wall_ms_per_step": turn["wall_ms"] / final["count"],
    }
    before = uss_by_kind(ready["processes"])
    after = uss_by_kind(final["processes"])
    if "daemon" in before and "daemon" in after:
        result["peak_daemon_uss_per_mb"] = turn["peak_daemon_uss"] / mb
        result["retained_daemon_uss_per_mb"] = (after["daemon"] - before["daemon"]) / mb
    return result


def context_report(runs: list[dict[str, Any]]) -> dict[str, Any]:
    rows = [context_metrics(run) for run in runs]
    return {key: summary([row[key] for row in rows]) for key in rows[0]}


def kernel_uss(run: dict[str, Any], label: str, count: int, field: str = "uss") -> int:
    point = checkpoint_at(run, label, count)
    session = next(iter(point["kernels"]))
    return held_kernel(point, session)[field]


def python_anon(run: dict[str, Any], label: str, count: int) -> int:
    """Pss_Anon of every Python process at a checkpoint: the session's kernel
    and whatever pool (zygote, spares) it came with."""
    point = checkpoint_at(run, label, count)
    return sum(p["pss_anon"] for p in point["processes"] if p["kind"] != "daemon")


def pool_report(runs: list[dict[str, Any]]) -> dict[str, Any]:
    """Pool cost when warm, and one session kernel started cold vs adopted; not
    gated."""

    def at(run: dict[str, Any], label: str) -> dict[str, Any]:
        return next(p for p in run["checkpoints"] if p["label"] == label)

    def kernel(run: dict[str, Any], label: str, which: str) -> dict[str, Any]:
        return held_kernel(at(run, label), run["pool_sessions"][which])

    return {
        "warm_pss": summary(
            [
                sum(
                    p["pss"]
                    for p in pool_processes(
                        at(run, "warm")["kernels"], at(run, "warm")["processes"]
                    )
                )
                for run in runs
            ]
        ),
        "first_kernel": {
            "kinds": [kernel(run, "cold", "first")["kind"] for run in runs],
            "uss": summary([kernel(run, "cold", "first")["uss"] for run in runs]),
            "pss": summary([kernel(run, "cold", "first")["pss"] for run in runs]),
        },
        "adopted_kernel": {
            "kinds": [kernel(run, "adopted", "second")["kind"] for run in runs],
            "uss": summary([kernel(run, "adopted", "second")["uss"] for run in runs]),
            "pss": summary([kernel(run, "adopted", "second")["pss"] for run in runs]),
        },
    }


def _record_metric(
    metrics: dict[str, dict[str, Any]], name: str, values: Sequence[float]
) -> None:
    stats = summary(values)
    metrics[name] = {
        "value": stats["median"],
        "noise": stats["mad"],
        "samples": stats["samples"],
    }
    if len(values) == 1:
        metrics[name]["single_sample"] = True


def _add_growth_metrics(
    metrics: dict[str, dict[str, Any]], runs: dict[str, list[dict[str, Any]]]
) -> None:
    # USS, not PSS: PSS splits shared library pages with whatever other
    # process maps the same files (another BEAM on the host moved it 8 MB).
    for label, field in (("tree_uss", "tree_uss"), ("beam", "beam")):

        def value(point: dict[str, Any], field: str = field) -> float:
            return beam_kept(point) if field == "beam" else point[field]

        fit = robust_slope if field == "beam" else slope

        if "fan-out" in runs:
            _record_metric(
                metrics,
                "idle_session_" + label,
                [
                    fit(
                        [
                            (point["count"], value(point))
                            for point in run["checkpoints"]
                            if point["label"] == "sessions"
                        ]
                    )
                    for run in runs["fan-out"]
                ],
            )
        if "long" in runs:
            _record_metric(
                metrics,
                "retained_turn_" + label,
                [
                    fit(
                        [
                            (point["count"], value(point))
                            for point in run["checkpoints"]
                            if point["label"] == "turn"
                            and point["count"] >= WARMUP_TURNS
                        ]
                    )
                    for run in runs["long"]
                ],
            )


def _add_long_disk_and_wire_metrics(
    metrics: dict[str, dict[str, Any]], long_runs: list[dict[str, Any]]
) -> None:
    # A median, not a slope: a turn that lands on a WAL checkpoint, or
    # rewrites pages still dirty from the last one, is lumpy.
    _record_metric(
        metrics,
        "disk_written_per_turn",
        [
            statistics.median(
                turn["written"] for turn in run["turns"] if turn["turn"] > WARMUP_TURNS
            )
            for run in long_runs
        ],
    )
    gated = [
        (
            next(
                p
                for p in run["checkpoints"]
                if (p["label"], p["count"]) == ("turn", WARMUP_TURNS)
            ),
            [p for p in run["checkpoints"] if p["label"] == "turn"][-1],
        )
        for run in long_runs
    ]
    _record_metric(
        metrics,
        "disk_appended_per_turn",
        [
            (appended(last) - appended(first)) / (last["count"] - first["count"])
            for first, last in gated
        ],
    )
    # Both ends of the window waited for the WAL's backfill, so this is
    # every page the gated turns' checkpoints copied into the database.
    _record_metric(
        metrics,
        "disk_backfilled_per_turn",
        [
            (
                last["written_files"].get(DATABASE, 0)
                - first["written_files"].get(DATABASE, 0)
            )
            / (last["count"] - first["count"])
            for first, last in gated
        ],
    )
    _record_metric(
        metrics,
        "request_bytes_per_turn",
        [statistics.mean(turn["sent"] for turn in run["turns"]) for run in long_runs],
    )
    _record_metric(
        metrics,
        "request_bytes_slope",
        [
            slope([(turn["turn"], turn["sent"]) for turn in run["turns"]])
            for run in long_runs
        ],
    )
    _record_metric(
        metrics, "attach_bytes", [run["wire"]["attach_received"] for run in long_runs]
    )


def _add_kernel_and_pool_metrics(
    metrics: dict[str, dict[str, Any]], runs: dict[str, list[dict[str, Any]]]
) -> None:
    if "kernel" in runs:
        _record_metric(
            metrics,
            "kernel_rest_anon",
            [kernel_uss(run, "turn", 1, "pss_anon") for run in runs["kernel"]],
        )
        _record_metric(
            metrics,
            "kernel_first_anon",
            [python_anon(run, "turn", 1) for run in runs["kernel"]],
        )
        _record_metric(
            metrics,
            "kernel_cell_slope",
            [
                slope(
                    [
                        (
                            point["count"],
                            kernel_uss(run, "turn", point["count"], "pss_anon"),
                        )
                        for point in run["checkpoints"]
                        if point["label"] == "turn"
                        and point["count"] >= 1 + KERNEL_WARMUP_CELLS
                    ]
                )
                for run in runs["kernel"]
            ],
        )
        # Older runs sampled before the first namespace checkpoint and could
        # mix different kernel PIDs in one slope. Their baselines are not
        # comparable to this continuously held, checkpointed workload.
        for name in ("kernel_rest_anon", "kernel_first_anon", "kernel_cell_slope"):
            metrics[name]["measurement"] = "rested-kernel-v2"
    if "pool" in runs:
        _record_metric(
            metrics,
            "kernel_forked_anon",
            [
                held_kernel(
                    next(p for p in run["checkpoints"] if p["label"] == "adopted"),
                    run["pool_sessions"]["second"],
                )["pss_anon"]
                for run in runs["pool"]
            ],
        )
        _record_metric(
            metrics,
            "kernel_pool_pss",
            [
                sum(
                    item["pss"]
                    for item in pool_processes(point["kernels"], point["processes"])
                )
                for run in runs["pool"]
                for point in run["checkpoints"]
                if point["label"] == "rest"
            ],
        )


def derived(runs: dict[str, list[dict[str, Any]]]) -> dict[str, dict[str, Any]]:
    metrics: dict[str, dict[str, Any]] = {}
    if "boot" in runs:
        _record_metric(
            metrics,
            "boot_tree_uss",
            [run["checkpoints"][0]["tree_uss"] for run in runs["boot"]],
        )
        _record_metric(
            metrics,
            "boot_beam",
            [beam_kept(run["checkpoints"][0]) for run in runs["boot"]],
        )
        _record_metric(
            metrics,
            "disk_written_boot",
            [run["checkpoints"][0]["writes"]["written"] for run in runs["boot"]],
        )
    if "fan-out" in runs or "long" in runs:
        _add_growth_metrics(metrics, runs)
    if {"chat", "coding", "long"} <= runs.keys():
        # The daemon's own peak over a turn, kernels and jobs left out. Coding's
        # first turn starts the session's kernel: the daemon's side of that
        # is kernel_start_daemon_uss, the kernel's own the kernel gates.
        for metric, field in (
            ("turn_peak_daemon_uss", "peak_daemon_uss"),
            ("turn_peak_beam_blocks", "peak_beam_blocks"),
        ):
            _record_metric(
                metrics,
                metric,
                [
                    max(
                        turn[field]
                        for name in ("chat", "coding", "long")
                        for turn in runs[name][i]["turns"]
                        if field in turn and (name, turn["turn"]) != ("coding", 1)
                    )
                    for i in range(len(runs["long"]))
                ],
            )
    if "context" in runs:
        rows = [context_metrics(run) for run in runs["context"]]
        for field in (
            "peak_beam_blocks_per_mb",
            "retained_beam_per_mb",
            "reductions_per_step_per_mb",
            "total_reductions_per_step_per_mb",
        ):
            _record_metric(metrics, "context_" + field, [row[field] for row in rows])
        metrics["context_reductions_per_step_per_mb"]["measurement"] = (
            CONTEXT_WORK_MEASUREMENT
        )
    if "coding" in runs:
        _record_metric(
            metrics,
            "kernel_start_daemon_uss",
            [
                next(t for t in run["turns"] if t["turn"] == 1)["peak_daemon_uss"]
                for run in runs["coding"]
            ],
        )
    if "long" in runs:
        _add_long_disk_and_wire_metrics(metrics, runs["long"])
    if "idle" in runs:
        _record_metric(
            metrics,
            "disk_written_idle_hour",
            [
                last["writes"]["written"] - first["writes"]["written"]
                for first, last in (write_window("idle", run) for run in runs["idle"])
            ],
        )
    _add_kernel_and_pool_metrics(metrics, runs)
    return metrics


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--mode",
        choices=("replay", "record"),
        required=True,
        help="replay the recordings, or record them anew from bonsai at --url",
    )
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--baseline")
    parser.add_argument(
        "--jobs",
        type=int,
        help="repetitions of a scenario run at once, each on its own daemon "
        "(default: all of them)",
    )
    parser.add_argument(
        "--recordings-dir", type=Path, default=Path(__file__).with_name("recordings")
    )
    parser.add_argument("--url", help="bonsai's OpenAI-compatible base URL (record)")
    parser.add_argument(
        "--scenario",
        choices=NAMES,
        action="append",
        help="run only these scenarios and compare their available metrics",
    )
    args = parser.parse_args()
    record = args.mode == "record"
    if args.runs < 1 or (record and args.runs != 1):
        parser.error("runs must be positive; recording requires --runs 1")
    if record != bool(args.url):
        parser.error("--url is required to record and unused in replay")
    if args.jobs is not None and args.jobs < 1:
        parser.error("--jobs must be positive")
    if not record and sys.platform != "linux":
        parser.error("replay memory gates require Linux /proc")
    return args


def _initial_result(mode: str, names: list[str], *, record: bool) -> dict[str, Any]:
    return {
        "schema": 1,
        "commit": os.environ.get("PERF_COMMIT")
        or subprocess.check_output(
            ["git", "rev-parse", "HEAD"],  # noqa: S607  # git from PATH
            text=True,
        ).strip(),
        "base_commit": None,
        "ref": os.environ.get("TANGLED_REF", os.environ.get("GITHUB_REF", "local")),
        "event": os.environ.get(
            "TANGLED_PIPELINE_KIND", os.environ.get("GITHUB_EVENT_NAME", "manual")
        ),
        "mode": mode,
        "provider": "bonsai" if record else "bonsai-recording",
        "runner": {
            "cpus": resources.cpu_count(),
            "memory_mib": min(
                [
                    int((directory / "memory.max").read_text())
                    for directory in resources.cgroups()
                    if (directory / "memory.max").exists()
                    and (directory / "memory.max").read_text().strip() != "max"
                ]
                or [os.sysconf("SC_PHYS_PAGES") * os.sysconf("SC_PAGE_SIZE")]
            )
            / 1048576,
            "kernel": platform.release(),
        },
        "scenarios": {},
        "gated": {},
        "subset": set(names) != set(NAMES),
        "pending": names.copy(),
        "errors": {},
        "verdict": "incomplete",
    }


def _run_repetition(
    name: str, index: int, url: str | None, recordings_dir: Path
) -> dict[str, Any]:
    for attempt in range(1, RELEASE_ATTEMPTS + 1):
        try:
            return run_scenario(name, url, recordings_dir=recordings_dir)
        except KernelReleased as error:
            if attempt == RELEASE_ATTEMPTS:
                raise
            print(f"  {name}: repetition {index + 1} rerun: {error}", flush=True)
    raise AssertionError("unreachable")


def _record_scenario_summary(
    result: dict[str, Any],
    raw: dict[str, list[dict[str, Any]]],
    name: str,
    *,
    record: bool,
) -> None:
    result["scenarios"][name] = aggregate(name, raw[name])
    has_checkpoints = bool(raw[name][0]["checkpoints"])
    if name == "long" and has_checkpoints:
        result["scenarios"][name]["warmup_retained"] = warmup_retained(raw[name])
    if name == "context" and not record and has_checkpoints:
        result["scenarios"][name]["context"] = context_report(raw[name])
    if name == "pool" and not record and has_checkpoints:
        result["scenarios"][name]["pool"] = pool_report(raw[name])
    if has_checkpoints:
        result["scenarios"][name]["writes"] = write_report(name, raw[name])
    if not record:
        result["gated"] = derived(raw)


def main() -> int:
    args = _parse_args()
    record = args.mode == "record"
    jobs = args.jobs or args.runs
    if not record:
        # Five daemons replay at once, beside whatever else the runner has
        # on the same VM: a prompt's acknowledgement can take longer than the
        # harness's 20 s when the CPU is contended, and that latency is not
        # what the gate measures. A request gets the budget a turn has.
        harness.REQUEST_SECONDS = 180
    scanner = SecretScanner()
    harness.snapshot_daemon()
    names = list(dict.fromkeys(args.scenario or NAMES))
    baseline = load(args.baseline) if args.baseline and not record else None
    raw: dict[str, list[dict[str, Any]]] = {}
    result = _initial_result(args.mode, names, record=record)
    try:
        for name in names:
            # Retained-cell growth needs one continuously held kernel. Five
            # daemons competing for the CI VM can make its model wait long
            # enough to release and replace that kernel between checkpoints;
            # one alone still can. A release the daemon logged reruns it.
            # The context loop's work includes the daemon's timers, which run
            # by the clock, so its repetitions run alone as well: five at once
            # made each loop last four times as long.
            scenario_jobs = 1 if name in ("kernel", "context") else jobs
            print(
                f"{args.mode} {name} x{args.runs} ({scenario_jobs} at a time)",
                flush=True,
            )
            started = time.monotonic()
            try:
                with ThreadPoolExecutor(max_workers=scenario_jobs) as pool:
                    raw[name] = list(
                        pool.map(
                            lambda index, n=name: _run_repetition(
                                n, index, args.url, args.recordings_dir
                            ),
                            range(args.runs),
                        )
                    )
                print(f"  {name}: {time.monotonic() - started:.1f} s", flush=True)
                _record_scenario_summary(result, raw, name, record=record)
            except Exception as error:
                if record:
                    raise
                raw.pop(name, None)
                result["scenarios"].pop(name, None)
                reason = f"{type(error).__name__}: {error}"
                scanner.check(reason, label="scenario failure")
                result["errors"][name] = reason
                print(f"{name}: measurement incomplete ({reason})", flush=True)
            result["pending"].remove(name)
            if not record:
                compare(result, baseline)
            scanner.write_json(args.out, result)
        if record:
            result["verdict"] = "pass"
            scanner.write_json(args.out, result)
        else:
            print_summary(result)
        return int(result["verdict"] != "pass")
    finally:
        harness.shutdown()


if __name__ == "__main__":
    raise SystemExit(main())
