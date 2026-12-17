"""Time `albedo daemon` (CLI exec to a ready, attached daemon) on a fresh
home, cold and through a standby, interleaved.

nix develop -c python3 test/manual/bench/standby_probe.py \
    <snapshot-launcher> <cli> <output.json> [repetitions]

Every daemon and standby is private to the run (its own homes and
ALBEDO_STANDBY_DIR) and stopped before it exits.
"""

import contextlib
import json
import os
import shutil
import signal
import statistics
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import subproc
from manual.bench.timing import (
    measure_seconds,
    wait_window,
)
from wait import MonotonicClock, poll_until


def _boot_daemon(
    cli: str,
    root: Path,
    base: dict[str, str],
    name: str,
    *,
    clock: MonotonicClock = time,
    **extra: str,
) -> tuple[float, int, dict[str, str]]:
    home = root / name
    home.mkdir()
    (home / "extensions.json").write_text(
        json.dumps(
            {
                "models": {"refreshHours": 0, "url": None},
                "modelFacts": {"url": None},
            }
        ),
        encoding="utf-8",
    )
    env = dict(base, ALBEDO_HOME=str(home), **extra)

    def boot() -> None:
        subproc.run(
            [cli, "daemon"], env=env, check=True, capture_output=True, timeout=60
        )

    _, elapsed = measure_seconds(boot, clock=clock)
    pid = json.loads((home / "daemon.json").read_text(encoding="utf-8"))["pid"]
    return elapsed * 1000, pid, env


def _stop_daemon(cli: str, env: dict[str, str]) -> None:
    subproc.run(
        [cli, "daemon", "--stop"],
        env=dict(env, ALBEDO_STANDBY="0"),
        capture_output=True,
        timeout=60,
        check=False,
    )


def _wait_for_standby(standbys: Path, timeout: float = 30) -> int:
    def ready_pid() -> int | None:
        for path in standbys.glob("*.json"):
            try:
                record = json.loads(path.read_text(encoding="utf-8"))
                os.kill(record["pid"], 0)
            except OSError, ValueError, KeyError:
                continue
            if Path(record["socket"]).exists():
                return int(record["pid"])
        return None

    pid = poll_until(ready_pid, timeout, interval=0.02)
    if pid is None:
        raise SystemExit("no standby came up")
    return pid


def _cleanup_standbys(standbys: Path, root: Path) -> None:
    for path in standbys.glob("*.json"):
        with contextlib.suppress(OSError, ValueError, KeyError):
            os.kill(json.loads(path.read_text(encoding="utf-8"))["pid"], signal.SIGKILL)
    shutil.rmtree(standbys, ignore_errors=True)
    shutil.rmtree(root, ignore_errors=True)


def main() -> None:
    launcher, cli, output = sys.argv[1:4]
    repetitions = int(sys.argv[4]) if len(sys.argv) > 4 else 10
    root = Path(tempfile.mkdtemp(prefix="standby-probe-"))
    standbys = Path(tempfile.mkdtemp(prefix="sbp-", dir="/tmp"))
    base = {
        key: value
        for key, value in os.environ.items()
        if not key.startswith("ALBEDO_") and key != "ERL_FLAGS"
    }
    base.update(
        ALBEDO_DAEMON=launcher,
        ALBEDO_PARENT_PID=str(os.getpid()),
        ALBEDO_STANDBY_DIR=str(standbys),
        ALBEDO_PRELOAD="0",
        ALBEDO_NO_BROWSER="1",
        ALBEDO_WEBHOOK_PORT="0",
    )
    results: dict[str, list[float]] = {"cold": [], "standby": []}
    try:
        _, _, env = _boot_daemon(cli, root, base, "seed")
        _stop_daemon(cli, env)
        for n in range(repetitions):
            elapsed, _, env = _boot_daemon(
                cli, root, base, f"cold-{n}", ALBEDO_STANDBY="0"
            )
            results["cold"].append(elapsed)
            _stop_daemon(cli, env)
            waiting = _wait_for_standby(standbys)
            # The standby has nothing left to load once it listens; settle the
            # machine the way an idle laptop would be.
            wait_window(0.5)
            elapsed, pid, env = _boot_daemon(cli, root, base, f"standby-{n}")
            if pid != waiting:
                raise SystemExit(f"boot {n} did not take the standby")
            results["standby"].append(elapsed)
            _stop_daemon(cli, env)
    finally:
        _cleanup_standbys(standbys, root)
    summary = {
        kind: {
            "median_ms": round(statistics.median(values), 1),
            "min_ms": round(min(values), 1),
            "max_ms": round(max(values), 1),
            "runs": [round(v, 1) for v in values],
        }
        for kind, values in results.items()
    }
    Path(output).write_text(json.dumps(summary, indent=2), encoding="utf-8")
    print(json.dumps({kind: value["median_ms"] for kind, value in summary.items()}))


if __name__ == "__main__":
    main()
