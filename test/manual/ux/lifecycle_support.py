"""Ownership and process checks shared by the manual UI review tools."""

import contextlib
import fcntl
import os
import signal
import sys
from pathlib import Path
from typing import BinaryIO

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import subproc
from wait import poll_until


def acquire_base(base: Path, *, exclusive: bool) -> BinaryIO:
    base.mkdir(parents=True, exist_ok=True)
    lease = (base / ".review.lock").open("a+b")
    try:
        fcntl.flock(
            lease, (fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH) | fcntl.LOCK_NB
        )
    except BaseException:
        lease.close()
        raise
    return lease


def reserve_run(base: Path, name: str) -> Path:
    if not name or name in (".", "..") or Path(name).name != name:
        raise ValueError("run name must be one directory name")
    runs = base / "runs"
    runs.mkdir(exist_ok=True)
    run = runs / name
    run.mkdir()  # Existing runs and their evidence must never be replaced.
    (run / ".active").touch()
    return run


def processes(home: Path) -> list[str]:
    args = ["ps", "-axeww", "-o", "pid=,command="]
    if sys.platform == "darwin":
        args.insert(2, "-E")
    listing = subproc.run(args, capture_output=True, text=True, check=True, timeout=30)
    return [
        line[:200]
        for line in listing.stdout.splitlines()
        if f"ALBEDO_HOME={home} " in line + " " and int(line.split()[0]) != os.getpid()
    ]


def reap(home: Path) -> list[str]:
    """Signal home-matching processes, wait, and report any still observed."""
    for line in processes(home):
        with contextlib.suppress(ProcessLookupError):
            os.kill(int(line.split()[0]), signal.SIGTERM)
    remaining: list[str] = []

    def all_gone() -> bool:
        nonlocal remaining
        remaining = processes(home)
        return not remaining

    poll_until(all_gone, 5.0, interval=0.05)
    return remaining
