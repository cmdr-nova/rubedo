"""Measure private-daemon agent density and first-cell latency, without a real model.

Run with nix develop -c python3 test/manual/bench/agent_density.py --agents 50
--output /tmp/density/baseline-50.json. ALBEDO_TEST_DAEMON may name a snapshot.
The default keeps kernels resident; --idle-seconds and --settle test reaping.
"""

import argparse
import collections
import ctypes
import json
import os
import platform
import sqlite3
import struct
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "test"))
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "e2e"))
import harness
import subproc
from harness import ROOT, Albedo, Daemon, Provider, python, text
from manual.bench.timing import (
    SleepClock,
    percentile,
    wait_window,
)
from scenario_support.inspect_support import Inspection
from wait import MonotonicClock, Stopwatch, poll_until

DEFINE = """import fractions
answer = 7
rows = [1, 2, 3]
def helper(x):
    return fractions.Fraction(x, answer)
print('DENSITY_READY')
"""
RECALL = "assert helper(21) == 3 and rows == [1, 2, 3]; print('DENSITY_OK')"


def process_bytes(pid: int) -> int:
    """Physical footprint on Darwin, proportional resident bytes on Linux."""
    if sys.platform == "darwin":
        buffer = ctypes.create_string_buffer(96)
        libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
        if libproc.proc_pid_rusage(pid, 0, buffer) != 0:
            raise OSError(f"cannot read footprint of pid {pid}")
        return struct.unpack_from("=Q", buffer.raw, 72)[0]
    for line in (
        Path(f"/proc/{pid}/smaps_rollup").read_text(encoding="utf-8").splitlines()
    ):
        if line.startswith("Pss:"):
            return int(line.split()[1]) * 1024
    raise RuntimeError(f"no PSS for pid {pid}")


def _ps_rows() -> list[tuple[int, int, str]]:
    lines = subproc.check_output(
        ["ps", "-axo", "pid=,ppid=,command="],
        text=True,
    ).splitlines()
    return [
        (int(pid), int(ppid), command)
        for pid, ppid, command in (line.strip().split(None, 2) for line in lines)
    ]


def _descendants(daemon: int, rows: list[tuple[int, int, str]]) -> set[int]:
    children: dict[int, list[int]] = {}
    for pid, ppid, _ in rows:
        children.setdefault(ppid, []).append(pid)
    found, frontier = set(), [daemon]
    while frontier:
        for child in children.get(frontier.pop(), []):
            if child not in found:
                found.add(child)
                frontier.append(child)
    return found


def _classify_process(
    pid: int,
    ppid: int,
    command: str,
    role: str | None,
    zygotes: set[int],
    descendants: set[int],
    *,
    others: bool,
) -> str | None:
    if pid in zygotes or role == "zygote":
        return "zygote"
    if ppid in zygotes:
        return "forked"
    if role == "spare" or "albedo_spare.py" in command:
        return "spare"
    if role == "kernel" or "albedo_kernel.py" in command:
        return "kernel"
    if role == "bridge" or "albedo_bridge.py" in command:
        return "bridge"
    if others and pid in descendants:
        return "other:" + Path(command.split()[0]).name
    return None


def processes(app: Albedo, others: bool = False) -> list[dict[str, Any]]:
    """The daemon and its Python processes: kernels, spares, bridges, the
    zygote, and the children it forked (they keep the zygote's command line;
    PSS apportions the pages they share with it). With others, the daemon's
    remaining descendants too (helpers, jobs), as other:<program>."""
    rows = _ps_rows()
    daemon = app.connection["pid"]
    descendants = _descendants(daemon, rows)
    commands = {pid: command for pid, _, command in rows}
    zygotes = {
        pid
        for pid, ppid, command in rows
        if "albedo_zygote.py" in command
        and pid in descendants
        and "albedo_zygote.py" not in commands.get(ppid, "")
    }
    result = [{"pid": daemon, "kind": "daemon"}]
    for pid, ppid, command in rows:
        # A fork keeps the zygote's command line and outlives a zygote that
        # exits (it is reparented), so on Linux its role is its name
        # (albedo_proc.name) and its daemon the home in its environment.
        role = linux_role(pid) if "albedo" in command else None
        ours = (
            str(app.home) in command
            or pid in descendants
            or (role is not None and linux_home(pid) == str(app.home))
        )
        if not ours:
            continue
        kind = _classify_process(
            pid, ppid, command, role, zygotes, descendants, others=others
        )
        if kind is not None:
            result.append({"pid": pid, "kind": kind})
    return result


def linux_role(pid: int) -> str | None:
    """The role a helper names itself on Linux (albedo-<role>), else None."""
    try:
        name = Path(f"/proc/{pid}/comm").read_text(encoding="utf-8").strip()
    except OSError:
        return None
    return name.removeprefix("albedo-") if name.startswith("albedo-") else None


def linux_home(pid: int) -> str | None:
    """ALBEDO_HOME in a process's environment, or None when unreadable."""
    try:
        environ = Path(f"/proc/{pid}/environ").read_bytes().split(b"\0")
    except OSError:
        return None
    for entry in environ:
        if entry.startswith(b"ALBEDO_HOME="):
            return entry[len(b"ALBEDO_HOME=") :].decode(errors="replace")
    return None


@dataclass
class _State:
    timebase: float | None = None


_STATE = _State()


def process_cpu(pid: int) -> float | None:
    """User plus system CPU seconds a live process has used, or None if gone."""
    if sys.platform == "darwin":
        buffer = ctypes.create_string_buffer(96)
        libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
        if libproc.proc_pid_rusage(pid, 0, buffer) != 0:
            return None
        user, system = struct.unpack_from("=QQ", buffer.raw, 16)
        timebase = _STATE.timebase
        if timebase is None:
            # rusage times are mach absolute ticks, not nanoseconds on arm64.
            info = (ctypes.c_uint32 * 2)()
            ctypes.CDLL("/usr/lib/libSystem.dylib").mach_timebase_info(info)
            timebase = info[0] / info[1]
            _STATE.timebase = timebase
        return (user + system) * timebase / 1e9
    try:
        fields = (
            Path(f"/proc/{pid}/stat")
            .read_text(encoding="utf-8")
            .rsplit(")", 1)[1]
            .split()
        )
    except OSError:
        return None
    return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")


def cpu_snapshot(app: Albedo) -> dict[int, tuple[str, float]]:
    """CPU seconds of the daemon and its Python processes, by pid and kind."""
    snapshot = {}
    for item in processes(app):
        seconds = process_cpu(item["pid"])
        if seconds is not None:
            snapshot[item["pid"]] = (item["kind"], seconds)
    return snapshot


def cpu_spent(
    before: dict[int, tuple[str, float]], after: dict[int, tuple[str, float]]
) -> dict[str, float]:
    """CPU used between two snapshots, by kind; a process that started in
    between counts from zero, one that ended in between is lost."""
    spent = {}
    for pid, (kind, seconds) in after.items():
        start = before[pid][1] if pid in before else 0.0
        spent[kind] = spent.get(kind, 0.0) + max(0.0, seconds - start)
    return spent


def measure(
    app: Albedo,
    label: str,
    count: int,
    baseline: int,
    window: float = 0.0,
    *,
    clock: SleepClock = time,
) -> dict[str, Any]:
    items = processes(app)
    for item in items:
        item["bytes"] = process_bytes(item["pid"])
    total = sum(item["bytes"] for item in items)
    memory = Inspection(app).evaluate(
        "io:put_chars(json:encode(maps:from_list(Call(erlang, memory, []))))"
    )
    result: dict[str, Any] = {
        "state": label,
        "agents": count,
        "total_bytes": total,
        "marginal_bytes_per_agent": (total - baseline) / count,
        "kinds": dict(collections.Counter(item["kind"] for item in items)),
        "processes": items,
        "beam": json.loads(memory),
    }
    if window > 0:
        before = cpu_snapshot(app)
        wait_window(window, clock=clock)
        spent = cpu_spent(before, cpu_snapshot(app))
        total = sum(spent.values())
        result["idle_cpu"] = {
            "window_s": window,
            "cpu_s": total,
            "by_kind": spent,
            "per_agent_ms_per_s": total / count / window * 1000,
        }
    print(
        json.dumps(
            {
                key: value
                for key, value in result.items()
                if key not in ("processes", "beam", "idle_cpu")
            }
            | {
                "idle_cpu_ms_per_agent_s": result.get("idle_cpu", {}).get(
                    "per_agent_ms_per_s"
                )
            }
        ),
        flush=True,
    )
    return result


class _DensityHarness:
    def __init__(self, daemon: Daemon, *, clock: MonotonicClock = time) -> None:
        self.release_model = threading.Event()
        self.condition = threading.Condition()
        self.finished: dict[str, float] = {}
        self.held: set[str] = set()
        self.failures: list[str] = []
        self.recipient = ""
        self.gate = daemon.root / "cell-gate"
        self.timer = Stopwatch(clock)

    def script(self, request: dict[str, Any]) -> Any:
        # Notes (a restored namespace, hook context) arrive as their own user
        # items; neither is the prompt nor starts a fresh turn.
        users = [
            str(item.get("content", ""))
            for item in request["input"]
            if item.get("role") == "user" and not harness.is_note(item)
        ]
        # A prompt starts with the line stamping when it was sent.
        prompt = harness.before_note(
            harness.strip_timestamp(users[-1] if users else "")
        )
        last = request["input"][-1]
        if last.get("role") == "user" and not harness.is_note(last):
            reply = self._user_reply(prompt)
            if reply is not None:
                return reply
        output = "".join(item.get("output", "") for item in request["input"])
        if prompt.startswith("recall:") and "DENSITY_OK" not in output:
            self.failures.append(f"namespace round-trip failed: {prompt}: {output}")
        with self.condition:
            self.finished[prompt] = self.timer.elapsed()
            self.condition.notify_all()
        return text("ok")

    def _user_reply(self, prompt: str) -> Any:
        if prompt.startswith("define:"):
            return python(DEFINE)
        if prompt.startswith("recall:"):
            return python(RECALL)
        if prompt.startswith("mail:"):
            return python(f"await mail.request({self.recipient!r}, 'density waiting')")
        if prompt.startswith("model:"):
            with self.condition:
                self.held.add(prompt)
                self.condition.notify_all()
            if not self.release_model.wait(300):
                self.failures.append("model gate timed out")
            return text("released")
        if prompt.startswith("cell:"):
            return python(
                "while not Path(" + repr(str(self.gate)) + ").exists():\n"
                "    await asyncio.sleep(0.05)\n" + RECALL,
                timeout_ms=300000,
            )
        return None


def _parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--agents", type=int, default=1)
    parser.add_argument("--samples", type=int, default=10)
    parser.add_argument("--idle-seconds", type=int, default=3600)
    parser.add_argument("--settle", type=float, default=0.2)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument(
        "--idle-window",
        type=float,
        default=0.0,
        help="seconds of CPU sampling after each idle state's memory reading",
    )
    parser.add_argument(
        "--burst",
        type=int,
        default=0,
        help="recall in this many agents at once after the sequential samples",
    )
    parser.add_argument(
        "--daemon-env",
        action="append",
        default=[],
        metavar="NAME=VALUE",
        help="environment variable for the private daemon (repeatable)",
    )
    args = parser.parse_args()
    if args.agents < 1 or args.samples < 1:
        parser.error("agents and samples must be positive")
    return args


def _charge_phase(
    app: Albedo,
    phase_cpu: dict[str, Any],
    name: str,
    operations: int,
    before: dict[int, tuple[str, float]],
) -> None:
    spent = cpu_spent(before, cpu_snapshot(app))
    total = sum(spent.values())
    phase_cpu[name] = {
        "operations": operations,
        "cpu_s": total,
        "by_kind": spent,
        "per_operation_ms": total / operations * 1000,
    }


def _run_turns(app: Albedo, sessions: list[str], state: str, workers: int) -> None:
    def turn(pair: tuple[str, str]) -> None:
        session, prompt = pair
        app.prompt(session, prompt).close()
        app.idle(session, timeout=180)

    with ThreadPoolExecutor(max_workers=workers) as pool:
        list(
            pool.map(
                turn,
                [
                    (session, f"{state}:{index}")
                    for index, session in enumerate(sessions)
                ],
            )
        )


def _measure_recall_samples(
    app: Albedo,
    sessions: list[str],
    state: _DensityHarness,
    samples: int,
    settle: float,
    *,
    clock: SleepClock = time,
) -> dict[str, Any]:
    latencies = []
    for index in range(samples):
        prompt = f"recall:{index}"
        started = state.timer.elapsed()
        app.prompt(sessions[index % len(sessions)], prompt).close()
        with state.condition:
            if not state.condition.wait_for(
                lambda p=prompt: p in state.finished, timeout=60
            ):
                raise AssertionError("first cell result timed out")
            latencies.append((state.finished[prompt] - started) * 1000)
        app.idle(sessions[index % len(sessions)])
        wait_window(settle, clock=clock)
    ordered = sorted(latencies)
    return {
        "samples": latencies,
        "p50": percentile(ordered, 0.5),
        "p95": percentile(ordered, 0.95),
    }


def _measure_burst(
    app: Albedo,
    sessions: list[str],
    state: _DensityHarness,
    burst_count: int,
) -> dict[str, Any]:
    prompts = [f"recall:burst{i}" for i in range(burst_count)]
    started = state.timer.elapsed()
    submitted = {}
    for index, prompt in enumerate(prompts):
        submitted[prompt] = state.timer.elapsed()
        app.prompt(sessions[index % len(sessions)], prompt).close()
    submit_ms = (state.timer.elapsed() - started) * 1000
    with state.condition:
        if not state.condition.wait_for(
            lambda: all(p in state.finished for p in prompts), timeout=180
        ):
            raise AssertionError("burst results timed out")
    burst = sorted((state.finished[p] - started) * 1000 for p in prompts)
    own = sorted((state.finished[p] - submitted[p]) * 1000 for p in prompts)
    for index in range(burst_count):
        app.idle(sessions[index % len(sessions)], timeout=180)
    return {
        "agents": burst_count,
        "p50": burst[len(burst) // 2],
        "p95": percentile(burst, 0.95),
        "max": burst[-1],
        "submit_ms": submit_ms,
        "own_p50": own[len(own) // 2],
        "own_p95": percentile(own, 0.95),
    }


def _wait_for_cleanup(daemon: Daemon) -> list[str]:
    def remaining() -> list[str]:
        leftovers = subproc.check_output(
            ["ps", "-axo", "pid=,command="],
            text=True,
        )
        return [line for line in leftovers.splitlines() if str(daemon.home) in line]

    poll_until(lambda: not remaining(), 10.0, interval=0.05)
    return remaining()


def main() -> None:
    args = _parse_args()
    harness.snapshot_daemon()
    daemon = Daemon("density")
    state = _DensityHarness(daemon)

    def prepare(app: Albedo) -> None:
        app.env.update(
            ALBEDO_INSPECT="1",
            ALBEDO_IDLE_SECONDS=str(args.idle_seconds),
            ALBEDO_CELL_BACKGROUND_SECONDS="0.2",
            **dict(item.split("=", 1) for item in args.daemon_env),
        )

    provider = Provider(state.script, chunk_size=100000)
    result: dict[str, Any] = {
        "platform": platform.platform(),
        "python": sys.version,
        # A synced copy without .git (a remote run) names its commit itself.
        "commit": os.environ.get("ALBEDO_DENSITY_COMMIT")
        or subproc.check_output(
            ["git", "rev-parse", "HEAD"],
            cwd=ROOT,
            text=True,
        ).strip(),
        "metric": "phys_footprint" if sys.platform == "darwin" else "pss",
        "options": {**vars(args), "output": str(args.output)},
        "states": [],
    }
    try:
        with Albedo(
            provider, protocol="responses", prepare=prepare, daemon=daemon
        ) as app:
            state.recipient = app.session()
            app.prompt(state.recipient, "cell:recipient").close()
            app.idle(state.recipient)
            baseline = sum(process_bytes(item["pid"]) for item in processes(app))
            result["empty_daemon_bytes"] = baseline
            if args.idle_window > 0:
                before = cpu_snapshot(app)
                wait_window(args.idle_window)
                spent = cpu_spent(before, cpu_snapshot(app))
                result["empty_idle_cpu"] = {
                    "window_s": args.idle_window,
                    "cpu_s": sum(spent.values()),
                    "by_kind": spent,
                }
            sessions = [app.session() for _ in range(args.agents)]
            result["states"].append(
                measure(app, "created", args.agents, baseline, args.idle_window)
            )
            workers = min(8, args.agents)
            phase_cpu = result["phase_cpu"] = {}
            before = cpu_snapshot(app)
            _run_turns(app, sessions, "define", workers)
            wait_window(args.settle)
            # A cell in a new session, then whatever release the settle allows.
            _charge_phase(app, phase_cpu, "first_turn_and_release", args.agents, before)
            result["states"].append(
                measure(app, "resting", args.agents, baseline, args.idle_window)
            )
            before = cpu_snapshot(app)
            result["first_cell_ms"] = _measure_recall_samples(
                app, sessions, state, args.samples, args.settle
            )
            # Each sample restores a namespace if it was released, runs a cell,
            # and settles, which may release it again.
            _charge_phase(app, phase_cpu, "recall_turn", args.samples, before)
            if args.burst:
                before = cpu_snapshot(app)
                result["burst_ms"] = _measure_burst(app, sessions, state, args.burst)
                _charge_phase(app, phase_cpu, "burst", args.burst, before)
                print(json.dumps(result["burst_ms"]), flush=True)
            _run_turns(app, sessions, "mail", workers)
            wait_window(args.settle)
            result["states"].append(
                measure(app, "waiting_mail", args.agents, baseline, args.idle_window)
            )
            for index, session in enumerate(sessions):
                app.prompt(session, f"model:{index}").close()
            with state.condition:
                if not state.condition.wait_for(
                    lambda: len(state.held) == args.agents, timeout=180
                ):
                    raise AssertionError(f"only {len(state.held)} model waits admitted")
            wait_window(args.settle)
            result["states"].append(
                measure(app, "waiting_model", args.agents, baseline, args.idle_window)
            )
            state.release_model.set()
            for session in sessions:
                app.idle(session, timeout=180)
            _run_turns(app, sessions, "cell", workers)
            with sqlite3.connect(app.home / "albedo.sqlite") as database:
                result["running_kernel_links"] = database.execute(
                    "SELECT count(*) FROM kernel_links"
                ).fetchone()[0]
            result["states"].append(measure(app, "running_cell", args.agents, baseline))
            state.gate.touch()
            for session in sessions:
                app.idle(session, timeout=180)
            result["namespace_correct"] = not state.failures
            if state.failures:
                raise AssertionError(state.failures)
            print(json.dumps(result["first_cell_ms"]), flush=True)
    finally:
        state.release_model.set()
        state.gate.touch()
        daemon.shutdown()
        result["cleanup_remaining"] = _wait_for_cleanup(daemon)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(json.dumps(result, indent=2) + "\n")
        if result["cleanup_remaining"]:
            raise AssertionError(result["cleanup_remaining"])


if __name__ == "__main__":
    main()
