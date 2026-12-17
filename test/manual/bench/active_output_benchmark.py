"""Compare exported daemons through the real gated-provider E2E harness.

Run in nix develop:
  python test/manual/bench/active_output_benchmark.py \
      --baseline /tmp/baseline/albedo-daemon --candidate /tmp/candidate/albedo-daemon \
      --output /tmp/active-output-results.json

Twenty attachments follow one discarded warmup per case, alternating builds.
HTTP capture and complete reference hydration are timed separately. Throughput
is first-to-last responsive text delivery, not provider request/boot overhead.
RSS is sampled every 5 ms; Linux /proc is required for memory measurements.
"""

import argparse
import contextlib
import json
import os
import platform
import sys
import threading
import time
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "test"))
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "e2e"))
import harness
from manual.bench.timing import (
    latency_summary,
    measure_seconds,
)
from scenarios.runtime.active_output_test import (
    ActiveOutputProbe,
    PausedOutput,
    active_text,
)
from wait import MonotonicClock, Stopwatch


class MemorySampler:
    def __init__(self, pid: int | None) -> None:
        self.pid, self.peak_kib = pid, 0
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.sample, daemon=True)

    def sample(self) -> None:
        while not self.stop.is_set():
            status = Path(f"/proc/{self.pid}/status").read_text(encoding="utf-8")
            rss = next(
                int(line.split()[1])
                for line in status.splitlines()
                if line.startswith("VmRSS:")
            )
            self.peak_kib = max(self.peak_kib, rss)
            self.stop.wait(0.005)


def capture(
    app: harness.Albedo,
    paused: PausedOutput,
    *,
    clock: MonotonicClock = time,
) -> tuple[float, float, bool]:
    timer = Stopwatch(clock)
    batch = app.stream_page(paused.session)
    captured_ms = timer.elapsed_ms()
    descriptors = batch["snapshot"].get("active_output", [])
    restored = {item["kind"]: active_text(app, item) for item in descriptors}
    complete_ms = timer.elapsed_ms()
    available = restored.get("text") == paused.prefix and (
        not paused.thinking or restored.get("thinking") == paused.thinking
    )
    return (captured_ms, complete_ms, available)


def delete_session(app: harness.Albedo, session: str) -> None:
    resource = f"/sessions/{session}/configuration"
    with app.api(resource) as response:
        revision = response.getheader("ETag")
        response.read()
    app.api(resource, method="DELETE", headers={"If-Match": revision}).close()


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", required=True)
    parser.add_argument("--candidate", required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--samples", type=int, default=20)
    parser.add_argument(
        "--trials",
        type=int,
        default=5,
        help="responsive throughput trials after warmup",
    )
    args = parser.parse_args()
    if args.samples < 1 or args.trials < 1:
        parser.error("samples and trials must be positive")
    return args


def _start_builds(
    args: argparse.Namespace,
    stack: contextlib.ExitStack,
) -> tuple[dict[str, harness.Albedo], dict[str, MemorySampler]]:
    apps: dict[str, harness.Albedo] = {}
    samplers: dict[str, MemorySampler] = {}
    for label in ("baseline", "candidate"):
        os.environ["ALBEDO_TEST_DAEMON"] = str(Path(getattr(args, label)).resolve())
        harness.snapshot_daemon()
        daemon = harness.Daemon("exclusive")
        app = harness.Albedo(
            harness.Provider(lambda _: harness.Reply("text", value="unused")),
            prepare=lambda item: item.daemon.env.update(ALBEDO_INSPECT="1"),
            daemon=daemon,
        )
        apps[label] = stack.enter_context(app)
        sampler = MemorySampler(daemon._pid)
        samplers[label] = sampler
        sampler.thread.start()
    return apps, samplers


def _spill_bytes(app: harness.Albedo) -> int:
    return sum(
        path.stat().st_size for path in (app.home / "active-output").glob("*.data")
    )


def _sample_attachments(
    apps: dict[str, harness.Albedo],
    paused: dict[str, PausedOutput],
    other_sessions: dict[str, str],
    builds: dict[str, dict[str, Any]],
    samples: int,
    *,
    clock: MonotonicClock = time,
) -> None:
    for index in range(samples):
        order = (
            ("baseline", "candidate") if index % 2 == 0 else ("candidate", "baseline")
        )
        for label in order:
            capture_ms, hydrated_ms, restored = capture(
                apps[label], paused[label], clock=clock
            )
            measurements = builds[label]
            measurements["capture_ms"].append(capture_ms)
            measurements["hydrated_ms"].append(hydrated_ms)
            measurements["restored"].append(restored)

            def read_unrelated(current_label: str = label) -> None:
                with apps[current_label].api(
                    f"/sessions/{other_sessions[current_label]}?tail=0"
                ) as response:
                    json.load(response)

            _, seconds = measure_seconds(read_unrelated, clock=clock)
            unrelated_ms = seconds * 1000
            measurements["unrelated_session_ms"].append(unrelated_ms)


def _measure_throughput(
    apps: dict[str, harness.Albedo],
    builds: dict[str, dict[str, Any]],
    chunks: list[str],
    thinking: str,
    trials: int,
    outputs: list[PausedOutput],
    *,
    clock: MonotonicClock = time,
) -> None:
    timer = Stopwatch(clock)
    for trial in range(trials):
        order = (
            ("baseline", "candidate") if trial % 2 == 0 else ("candidate", "baseline")
        )
        for label in order:
            app = apps[label]
            output = PausedOutput(
                app, app.provider, chunks, thinking, clock=timer.elapsed
            )
            outputs.append(output)
            assert output.prefix_at is not None and output.first_text_at is not None
            builds[label]["responsive_delivery_ms"].append(
                (output.prefix_at - output.first_text_at) * 1000
            )
            output.finish()
            delete_session(app, output.session)
    for measurements in builds.values():
        measurements["responsive_delivery"] = latency_summary(
            measurements.pop("responsive_delivery_ms")
        )


def _run_case(
    name: str,
    chunks: list[str],
    thinking: str,
    apps: dict[str, harness.Albedo],
    probes: dict[str, ActiveOutputProbe],
    other_sessions: dict[str, str],
    args: argparse.Namespace,
    outputs: list[PausedOutput],
) -> dict[str, Any]:
    builds: dict[str, dict[str, Any]] = {}
    paused: dict[str, PausedOutput] = {}
    for label, app in apps.items():
        paused[label] = PausedOutput(app, app.provider, chunks, thinking)
        outputs.append(paused[label])
        capture(app, paused[label])
        builds[label] = {
            "capture_ms": [],
            "hydrated_ms": [],
            "restored": [],
            "unrelated_session_ms": [],
            "responsive_delivery_ms": [],
            "actor_after_prefix": probes[label].call("stats", paused[label].session),
        }
    _sample_attachments(apps, paused, other_sessions, builds, args.samples)
    for label, measurements in builds.items():
        measurements["capture"] = latency_summary(measurements.pop("capture_ms"))
        measurements["hydrated"] = latency_summary(measurements.pop("hydrated_ms"))
        measurements["unrelated_session"] = latency_summary(
            measurements.pop("unrelated_session_ms")
        )
        measurements["all_attachments_restored"] = all(measurements.pop("restored"))
        measurements["spill_bytes_before_commit"] = _spill_bytes(apps[label])
        paused[label].finish()
        measurements["spill_bytes_after_commit"] = _spill_bytes(apps[label])
        delete_session(apps[label], paused[label].session)
        measurements["spill_bytes_after_delete"] = _spill_bytes(apps[label])
    _measure_throughput(apps, builds, chunks, thinking, args.trials, outputs)
    print(
        json.dumps(
            {
                "case": name,
                "builds": {
                    label: {
                        "capture_median_ms": values["capture"]["median_ms"],
                        "hydrated_median_ms": values["hydrated"]["median_ms"],
                        "delivery_median_ms": values["responsive_delivery"][
                            "median_ms"
                        ],
                        "restored": values["all_attachments_restored"],
                        "spill_after_delete": values["spill_bytes_after_delete"],
                    }
                    for label, values in builds.items()
                },
            }
        ),
        flush=True,
    )
    return {
        "name": name,
        "chunks": len(chunks),
        "text_bytes": len("".join(chunks).encode()),
        "thinking_bytes": len(thinking.encode()),
        "builds": builds,
    }


def _write_report(
    args: argparse.Namespace,
    apps: dict[str, harness.Albedo],
    samplers: dict[str, MemorySampler],
    reports: list[dict[str, Any]],
) -> None:
    args.output.write_text(
        json.dumps(
            {
                "launchers": {label: getattr(args, label) for label in apps},
                "method": {
                    "platform": platform.platform(),
                    "python": platform.python_version(),
                    "vm_flags": harness.TEST_VM_FLAGS,
                    "attach_samples": args.samples,
                    "throughput_trials": args.trials,
                    "rss_sample_ms": 5,
                    "actor_memory": (
                        "after GC, outside timed HTTP and throughput trials"
                    ),
                    "hydrated_latency": (
                        "HTTP snapshot plus all active reference pages; "
                        "baseline has no prefix"
                    ),
                },
                "rss_peak_kib": {
                    label: sampler.peak_kib for label, sampler in samplers.items()
                },
                "cases": reports,
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )


def main() -> None:
    args = _parse_args()
    outputs: list[PausedOutput] = []
    apps: dict[str, harness.Albedo] = {}
    samplers: dict[str, MemorySampler] = {}
    cases = [
        ("small", ["x" * 256] * 64, ""),
        ("text-and-thinking", ["x" * 256] * 64, "r" * 16384),
        ("raw-boundary", ["x" * 256] * 256, ""),
        ("escaped-boundary", ['"\\\n' * 128] * 100, ""),
        ("unicode", ["α🙂" * 64] * 256, "β" * 8192),
        ("one-MiB", ["x" * 256] * 4096, ""),
    ]
    with contextlib.ExitStack() as stack:
        try:
            apps, samplers = _start_builds(args, stack)
            probes = {label: ActiveOutputProbe(app) for label, app in apps.items()}
            other_sessions = {label: app.session() for label, app in apps.items()}
            reports = [
                _run_case(
                    name, chunks, thinking, apps, probes, other_sessions, args, outputs
                )
                for name, chunks, thinking in cases
            ]
            _write_report(args, apps, samplers, reports)
        finally:
            for output in outputs:
                output.release.set()
            for sampler in samplers.values():
                sampler.stop.set()
                sampler.thread.join()
            for app in apps.values():
                app.provider.release()
    harness.shutdown()


if __name__ == "__main__":
    main()
