"""Disk writes of a running albedo daemon's process tree over a few minutes (macOS).

python3 test/manual/bench/disk_writes.py --minutes 10 [--home ~/.albedo]

Reads each process's ri_diskio_byteswritten (proc_pid_rusage, RUSAGE_INFO_V2)
every --interval seconds: the daemon from $ALBEDO_HOME/daemon.json and every
descendant (kernels, spares, bridges, run() jobs). A process that exits keeps
its last sampled value, so a short-lived one can be missed between samples.
Files under the home whose size or modification time changed are listed too,
to say what was written; their size change is not the bytes written. Linux CI
measures the same thing from /proc/<pid>/io (robot-docs/perf.md).
"""

import argparse
import ctypes
import json
import os
import struct
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import subproc
from manual.bench.timing import SleepClock, sample_for

RUSAGE_INFO_V2 = 2
# rusage_info_v2: ri_diskio_byteswritten follows 18 uint64 fields and the uuid.
DISKIO_WRITTEN = 152


def written(libproc: ctypes.CDLL, pid: int) -> int | None:
    """Bytes a live process has written to disk, or None once it is gone."""
    buffer = ctypes.create_string_buffer(160)
    if libproc.proc_pid_rusage(pid, RUSAGE_INFO_V2, buffer) != 0:
        return None
    return struct.unpack_from("=Q", buffer.raw, DISKIO_WRITTEN)[0]


def tree(daemon: int) -> dict[int, str]:
    """The daemon and its descendants, as pid to command."""
    rows = [
        line.strip().split(None, 2)
        for line in subproc.check_output(
            ["ps", "-axo", "pid=,ppid=,comm="],
            text=True,
        ).splitlines()
    ]
    children: dict[int, list[int]] = {}
    commands = {}
    for pid, ppid, *command in rows:
        children.setdefault(int(ppid), []).append(int(pid))
        commands[int(pid)] = command[0] if command else ""
    found, frontier = {}, [daemon]
    while frontier:
        pid = frontier.pop()
        if pid in commands and pid not in found:
            found[pid] = commands[pid]
            frontier.extend(children.get(pid, []))
    return found


def files(home: Path) -> dict[str, tuple[int, int]]:
    """Size and modification time of every file under the home."""
    result = {}
    for directory, _, names in os.walk(home):
        for name in names:
            path = Path(directory, name)
            try:
                info = path.lstat()
            except OSError:
                continue
            result[str(path.relative_to(home))] = (info.st_size, info.st_mtime_ns)
    return result


def size(value: float) -> str:
    for unit, scale in (("GB", 1e9), ("MB", 1e6), ("KB", 1e3)):
        if abs(value) >= scale:
            return f"{value / scale:.3g} {unit}"
    return f"{value:.0f} B"


def _sample_writes(
    libproc: ctypes.CDLL,
    daemon: int,
    minutes: float,
    interval: float,
    *,
    clock: SleepClock = time,
) -> tuple[dict[int, int], dict[int, int], dict[int, str]]:
    start: dict[int, int] = {}
    last: dict[int, int] = {}
    names: dict[int, str] = {}
    first = True

    def step() -> None:
        nonlocal first
        for pid, command in tree(daemon).items():
            value = written(libproc, pid)
            if value is None:
                continue
            # A process first seen mid-run started after the window opened.
            start.setdefault(pid, value if first else 0)
            last[pid] = value
            names[pid] = command
        first = False

    sample_for(minutes * 60, interval, step, clock=clock)
    return start, last, names


def _print_report(
    daemon: int,
    minutes: float,
    home: Path,
    start: dict[int, int],
    last: dict[int, int],
    names: dict[int, str],
    before: dict[str, tuple[int, int]],
    after: dict[str, tuple[int, int]],
) -> None:
    by_process = sorted(((last[pid] - start[pid], pid) for pid in last), reverse=True)
    total = sum(delta for delta, _ in by_process)
    print(
        f"{size(total)} written in {minutes:g} min "
        f"({size(total * 60 / minutes)} per hour) by daemon {daemon}"
    )
    for delta, pid in by_process:
        if delta:
            print(f"  {size(delta):>9}  {pid:>7}  {Path(names[pid]).name}")
    changed = sorted(
        path for path in after if before.get(path, (None, None))[1] != after[path][1]
    )
    print(f"{len(changed)} files under {home} changed:")
    for path in changed:
        grown = after[path][0] - before.get(path, (0, 0))[0]
        print(f"  {path} ({'+' if grown >= 0 else '-'}{size(abs(grown))})")
    for path in sorted(before.keys() - after.keys()):
        print(f"  {path} (removed)")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--minutes", type=float, default=10)
    parser.add_argument("--interval", type=float, default=1)
    parser.add_argument(
        "--home",
        type=Path,
        default=Path(os.environ.get("ALBEDO_HOME", "~/.albedo")).expanduser(),
    )
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("macOS only; Linux reads /proc/<pid>/io (perf)")
    libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
    daemon = json.loads((args.home / "daemon.json").read_text(encoding="utf-8"))["pid"]
    if written(libproc, daemon) is None:
        parser.error(f"daemon {daemon} from {args.home / 'daemon.json'} is not running")
    before = files(args.home)
    start, last, names = _sample_writes(libproc, daemon, args.minutes, args.interval)
    after = files(args.home)
    _print_report(daemon, args.minutes, args.home, start, last, names, before, after)


if __name__ == "__main__":
    main()
