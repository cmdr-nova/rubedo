"""Measure isolated daemon startup from exec through its discovery file."""

import json
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import subproc
from wait import MonotonicClock, Stopwatch, poll_until


def _probe_once(
    launcher: str,
    home: Path,
    repetition: int,
    kind: str,
    clock: MonotonicClock,
) -> dict[str, object]:
    manifest = home / "daemon.json"
    manifest.unlink(missing_ok=True)
    env = dict(
        os.environ,
        ALBEDO_HOME=str(home),
        ALBEDO_PRELOAD="0",
        ALBEDO_KERNEL_SPARES="0",
        ALBEDO_PARENT_PID=str(os.getpid()),
        ALBEDO_BOOT_TIMING="1",
        ALBEDO_NO_BROWSER="1",
        ALBEDO_WEBHOOK_PORT="0",
    )
    with (home / "probe.log").open("w") as log:
        timer = Stopwatch(clock)
        process = subproc.popen(
            [launcher],
            env=env,
            stdout=log,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        try:
            settled = poll_until(
                lambda: manifest.exists() or process.poll() is not None,
                30.0,
                interval=0.001,
            )
            if not settled or not manifest.exists() or process.poll() is not None:
                raise RuntimeError((home / "probe.log").read_text())
            elapsed = timer.elapsed_ms()
        finally:
            if process.poll() is None:
                os.killpg(process.pid, signal.SIGTERM)
            process.wait(timeout=10)
    return {
        "repetition": repetition,
        "kind": kind,
        "elapsed_ms": elapsed,
        "log": (home / "probe.log").read_text(encoding="utf-8"),
    }


def main(clock: MonotonicClock = time) -> None:
    launcher, destination = sys.argv[1:3]
    repetitions = int(sys.argv[3]) if len(sys.argv) > 3 else 5
    records = []
    with tempfile.TemporaryDirectory(prefix="albedo-boot-probe-") as parent:
        for repetition in range(repetitions):
            home = Path(parent) / str(repetition)
            home.mkdir()
            for kind in ("fresh", "existing"):
                record = _probe_once(launcher, home, repetition, kind, clock)
                records.append(record)
                print(json.dumps(record), flush=True)
    Path(destination).write_text(json.dumps(records, indent=2), encoding="utf-8")


if __name__ == "__main__":
    main()
