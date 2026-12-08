"""Time `albedo daemon` (CLI exec to a ready, attached daemon) on a fresh
home, cold and through a standby, interleaved.

nix develop -c python3 test/manual/standby_probe.py \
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
import subprocess
import sys
import tempfile
import time
from pathlib import Path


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
    homes = []

    def boot(name: str, **extra: str) -> tuple[float, int, dict[str, str]]:
        home = root / name
        home.mkdir()
        homes.append(home)
        (home / "extensions.json").write_text(
            json.dumps(
                {
                    "models": {"refreshHours": 0, "url": None},
                    "modelFacts": {"url": None},
                }
            )
        )
        env = dict(base, ALBEDO_HOME=str(home), **extra)
        started = time.monotonic()
        subprocess.run(  # noqa: S603
            [cli, "daemon"], env=env, check=True, capture_output=True, timeout=60
        )
        elapsed = time.monotonic() - started
        pid = json.loads((home / "daemon.json").read_text())["pid"]
        return elapsed * 1000, pid, env

    def stop(env: dict[str, str]) -> None:
        subprocess.run(  # noqa: S603
            [cli, "daemon", "--stop"],
            env=dict(env, ALBEDO_STANDBY="0"),
            capture_output=True,
            timeout=60,
            check=False,
        )

    def standby(timeout: float = 30) -> int:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            for path in standbys.glob("*.json"):
                try:
                    record = json.loads(path.read_text())
                    os.kill(record["pid"], 0)
                except OSError, ValueError, KeyError:
                    continue
                if Path(record["socket"]).exists():
                    return record["pid"]
            time.sleep(0.02)
        raise SystemExit("no standby came up")

    results = {"cold": [], "standby": []}
    try:
        _, _, env = boot("seed")
        stop(env)
        for n in range(repetitions):
            elapsed, _, env = boot(f"cold-{n}", ALBEDO_STANDBY="0")
            results["cold"].append(elapsed)
            stop(env)
            waiting = standby()
            # The standby has nothing left to load once it listens; settle the
            # machine the way an idle laptop would be.
            time.sleep(0.5)
            elapsed, pid, env = boot(f"standby-{n}")
            if pid != waiting:
                raise SystemExit(f"boot {n} did not take the standby")
            results["standby"].append(elapsed)
            stop(env)
    finally:
        for path in standbys.glob("*.json"):
            with contextlib.suppress(OSError, ValueError, KeyError):
                os.kill(json.loads(path.read_text())["pid"], signal.SIGKILL)
        shutil.rmtree(standbys, ignore_errors=True)
        shutil.rmtree(root, ignore_errors=True)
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
