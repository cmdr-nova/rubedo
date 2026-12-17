"""Sample the gate's memory while it runs, from inside its cgroup.

usage: gate_memory.py OUT -- COMMAND...
Writes OUT/samples.jsonl (memory.stat every second, per-kind process RSS/PSS
every few seconds) and OUT/output.log (the command's output, timestamped),
then prints a summary. Linux with cgroup v2 only. Not part of the gate.
"""

import contextlib
import json
import os
import subprocess
import sys
import threading
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import subproc
from wait import MonotonicClock, Stopwatch

STAT_KEYS = (
    "anon",
    "file",
    "kernel",
    "shmem",
    "file_mapped",
    "file_dirty",
    "sock",
    "slab",
    "pagetables",
    "kernel_stack",
    "inactive_file",
    "active_file",
)
DAEMON_MARK = "ALBEDO_HOME="


def cgroup() -> Path:
    entry = next(
        line[3:]
        for line in Path("/proc/self/cgroup").read_text(encoding="utf-8").splitlines()
        if line.startswith("0::")
    )
    return Path("/sys/fs/cgroup") / entry.lstrip("/")


def memory_stat(group: Path) -> dict[str, int]:
    stat = {
        key: int(value)
        for key, value in (
            line.split()
            for line in (group / "memory.stat").read_text(encoding="utf-8").splitlines()
        )
    }
    out = {key: stat.get(key, 0) for key in STAT_KEYS}
    for name in ("memory.current", "memory.peak"):
        with contextlib.suppress(OSError):
            out[name] = int((group / name).read_text(encoding="utf-8"))
    return out


_EXACT_KINDS = {
    "erl_child_setup": "beam:aux",
    "epmd": "beam:aux",
    "inet_gethost": "beam:aux",
    "heart": "beam:aux",
    "go": "go:build",
    "compile": "go:build",
    "link": "go:build",
    "asm": "go:build",
    "vet": "go:build",
    "cgo": "go:build",
    "gopls": "go:build",
    "cargo": "rust:build",
    "rustc": "rust:build",
    "cc": "rust:build",
    "ld": "rust:build",
    "cc1": "rust:build",
    "collect2": "rust:build",
    "gleam": "gleam:cli",
    "node": "node",
    "npm": "node",
    "MainThread": "node",
    "albedo": "cli",
}


def _beam_kind(pid: str, argv: list[str]) -> str:
    joined = " ".join(argv)
    if "albedo_test" in joined or "gleam@@main" in joined:
        return "beam:gleam-test"
    try:
        environ = Path(f"/proc/{pid}/environ").read_bytes()
    except OSError:
        environ = b""
    return "beam:test-daemon" if DAEMON_MARK.encode() in environ else "beam:other"


def _python_kind(argv: list[str]) -> str:
    script = next((Path(a).name for a in argv[1:] if a.endswith(".py")), "?")
    return ("kernel:" if script.startswith("albedo_") else "py:") + script


def kind(pid: str, comm: str, argv: list[str]) -> str:
    if comm.startswith("albedo-") and comm != "albedo-render":
        return "kernel:" + comm[len("albedo-") :]
    if comm == "beam.smp":
        return _beam_kind(pid, argv)
    if matched := _EXACT_KINDS.get(comm):
        return matched
    if comm.endswith(".test"):
        return "go:test-binary"
    if comm.startswith("ld."):
        return "rust:build"
    if comm.startswith("node"):
        return "node"
    if comm.startswith("python"):
        return _python_kind(argv)
    return "other:" + comm


def home(pid: str) -> str:
    try:
        environ = Path(f"/proc/{pid}/environ").read_bytes().split(b"\0")
    except OSError:
        return ""
    found = next((v for v in environ if v.startswith(DAEMON_MARK.encode())), b"")
    return found[len(DAEMON_MARK) :].decode(errors="replace")


def _read_pss(proc: Path) -> int:
    for line in (proc / "smaps_rollup").read_text(encoding="utf-8").splitlines():
        if line.startswith("Pss:"):
            return int(line.split()[1]) * 1024
    return 0


def _read_proc_metrics(
    proc: Path, own: str, *, with_pss: bool
) -> tuple[str, list[str], int, int] | None:
    try:
        if (proc / "cgroup").read_text(encoding="utf-8") != own:
            return None
        comm = (proc / "comm").read_text(encoding="utf-8").strip()
        argv = (proc / "cmdline").read_bytes().decode(errors="replace").split("\0")
        rss = int((proc / "statm").read_text(encoding="utf-8").split()[1]) * 4096
        pss = _read_pss(proc) if with_pss else 0
    except OSError, ValueError, IndexError:
        return None
    return (comm, argv, rss, pss) if rss else None


def _read_proc_detail(
    proc: Path, pid: str, name: str, rss: int, argv: list[str]
) -> list[int | str] | None:
    try:
        stat = (proc / "stat").read_text(encoding="utf-8")
    except OSError:
        return None
    ppid = int(stat.rsplit(")", 1)[1].split()[1])
    try:
        cwd = str((proc / "cwd").readlink())
    except OSError:
        cwd = ""
    return [int(pid), ppid, name, home(pid), rss, cwd, " ".join(argv)[:300]]


def processes(
    with_pss: bool,
) -> tuple[dict[str, dict[str, int]], list[list[int | str]]]:
    """Return RSS and PSS by kind for the processes in this cgroup, and
    [pid, ppid, kind, ALBEDO_HOME, rss, cwd, argv] for each kernel and test
    daemon."""
    totals: dict[str, dict[str, int]] = {}
    detail: list[list[int | str]] = []
    me = str(os.getpid())
    own = Path("/proc/self/cgroup").read_text(encoding="utf-8")
    for proc in Path("/proc").iterdir():
        pid = proc.name
        if not pid.isdigit() or pid == me:
            continue
        metrics = _read_proc_metrics(proc, own, with_pss=with_pss)
        if metrics is None:
            continue
        comm, argv, rss, pss = metrics
        name = kind(pid, comm, argv)
        if name.startswith("kernel:") or name == "beam:test-daemon":
            row = _read_proc_detail(proc, pid, name, rss, argv)
            if row is None:
                continue
            detail.append(row)
        entry = totals.setdefault(name, {"n": 0, "rss": 0, "pss": 0})
        entry["n"] += 1
        entry["rss"] += rss
        entry["pss"] += pss
    return totals, detail


def main(clock: MonotonicClock = time) -> int:
    out = Path(sys.argv[1])
    command = sys.argv[sys.argv.index("--") + 1 :]
    out.mkdir(parents=True, exist_ok=True)
    group = cgroup()
    timer = Stopwatch(clock)
    with (
        (out / "output.log").open("w") as log,
        (out / "samples.jsonl").open("w") as samples,
    ):
        child = subproc.popen(
            command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True
        )

        def pump() -> None:
            assert child.stdout
            for line in child.stdout:
                stamp = f"[{timer.elapsed():7.1f}] "
                log.write(stamp + line)
                log.flush()
                sys.stdout.write(stamp + line)
                sys.stdout.flush()

        reader = threading.Thread(target=pump, daemon=True)
        reader.start()
        tick = 0
        while child.poll() is None:
            record: dict[str, object] = {"t": round(timer.elapsed(), 1)}
            record.update(memory_stat(group))
            if tick % 3 == 0:
                record["procs"], record["detail"] = processes(with_pss=tick % 6 == 0)
            samples.write(json.dumps(record) + "\n")
            samples.flush()
            tick += 1
            with contextlib.suppress(subprocess.TimeoutExpired):
                child.wait(timeout=1.0)
        reader.join(timeout=10)
        final = memory_stat(group)
        elapsed = timer.elapsed()
        samples.write(
            json.dumps({"t": round(elapsed, 1), "final": True, **final}) + "\n"
        )
    peak_gib = final.get("memory.peak", 0) / 2**30
    print(
        f"gate_memory: exit={child.returncode} wall={elapsed:.0f}s "
        f"peak={peak_gib:.2f}GiB"
    )
    return child.returncode


if __name__ == "__main__":
    sys.exit(main())
