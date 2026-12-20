"""Fixed tasks through the shared E2E daemon, CLI and HTTP fixtures."""

import http.client
import json
import os
import sys
import time
from collections.abc import Callable, Mapping
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Protocol, cast

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "e2e"))
import harness
from harness import ROOT, Albedo, Daemon
from measurement import Measurement, Writes, exited, uss_by_kind
from transport import Recordings, TCPProxy

NAMES = (
    "boot",
    "long",
    "fan-out",
    "kernel",
    "pool",
)
# long fills one-time caches (the SQLite writer page cache) for this many turns
# before the gated per-turn slope starts; LONG_TURNS - WARMUP_TURNS are gated.
WARMUP_TURNS = 20
LONG_TURNS = 60
SHORT = "Reply with exactly the word ok. Do not call tools."

# kernel: one trivial cell (the kernel at rest), KERNEL_WARMUP_CELLS cells of
# ordinary work, then KERNEL_CELLS more whose retained kernel USS is gated.
KERNEL_WARMUP_CELLS = 5
KERNEL_CELLS = 30
KERNEL_WORK = (
    "values = [i * i for i in range(1000)]\nprint(sum(values))",
    "import statistics\nprint(statistics.mean(range(1000)))",
    "job = run('python3', '-c', 'print(7)'); print(await job.text())",
    "print(files.read('calc.py'))",
    "note = {'items': list(range(10))}\nprint(len(note['items']))",
)
# pool measures a configured two-spare cohort; its timers (2 min
# idle release, 1 min spare cool-down, 3 s model-wait release) run this many
# times faster. 6 keeps the model-wait release at 500 ms, far above a replayed
# reply, and puts a run's waits at about half a minute.
POOL_TIME_SCALE = "6"
POOL_WAIT_SECONDS = 60
POOL_SPARES = 2


# After warm-up, long and kernel measure every MEASURE_EVERY-th turn: a slope
# over 9 (long) or 7 (kernel) evenly spaced checkpoints, at a fifth of the
# full-GC and settle cost per turn.
MEASURE_EVERY = 5


def measured_turn(name: str, ordinal: int) -> bool:
    """Whether a turn of this scenario gets a memory checkpoint."""
    if name == "long":
        start = WARMUP_TURNS
    elif name == "kernel":
        if ordinal == 1:
            return True
        start = 1 + KERNEL_WARMUP_CELLS
    else:
        return True
    return ordinal >= start and (ordinal - start) % MEASURE_EVERY == 0


class KernelReleased(AssertionError):
    """The daemon released the measured kernel; the repetition's cell growth
    is void. A model wait over the session's rest delay (3 s) releases an idle
    kernel, and a loaded runner can stall a replayed reply that long."""


class Releases(Protocol):
    def released(self, session: str, pid: int) -> bool: ...

    def tail(self) -> str: ...


class ReleaseLog:
    """The releases the daemon logged since a mark. The session actor writes
    `kernel released: session <id> pid <pid>` to daemon.log when it lets a
    kernel go (session_namespace.log_release)."""

    def __init__(self, path: Path) -> None:
        self.path = path
        self.start = 0

    def size(self) -> int:
        try:
            return self.path.stat().st_size
        except FileNotFoundError:
            return 0

    def text(self) -> str:
        try:
            with self.path.open("rb") as log:
                log.seek(self.start)
                return log.read().decode(errors="replace")
        except FileNotFoundError:
            return ""

    def released(self, session: str, pid: int | None = None) -> bool:
        """Whether `session` logged a release, of kernel `pid` or of any."""
        line = f"kernel released: session {session} pid "
        if pid is not None:
            line += f"{pid} "
        return any((entry + " ").startswith(line) for entry in self.text().splitlines())

    def tail(self) -> str:
        return "\n".join(self.text().splitlines()[-30:]) or "(nothing logged)"


def retained_kernel_pid(
    kernels: Mapping[str, int],
    session: str,
    previous: int | None,
    releases: Releases,
    has_exited: Callable[[int], bool] = exited,
) -> int:
    """A retained-cell slope belongs to one kernel, never a replacement. Only a
    release the daemon logged voids the repetition; a kernel that exited
    without one crashed, and one still running is untracked."""
    current = kernels.get(session)
    if previous is not None and current != previous:
        if not has_exited(previous):
            raise AssertionError(
                f"kernel {previous} still runs, untracked, after the session "
                f"moved to {current}"
            )
        if not releases.released(session, previous):
            raise AssertionError(
                f"kernel {previous} exited without a logged release; the "
                f"session now holds {current}. daemon.log since the last "
                f"checkpoint:\n{releases.tail()}"
            )
        if current is None:
            raise KernelReleased("session released its kernel during cell measurement")
        raise KernelReleased(
            f"kernel changed during cell measurement: pid {previous} to {current}"
        )
    if current is None:
        raise AssertionError("session released its kernel during cell measurement")
    return current


def cell(code: str) -> str:
    return (
        "Execute exactly this Python cell once using your python tool, then reply "
        "done. Do not do anything else:\n```python\n" + code + "\n```"
    )


def await_pool(
    meter: Any,
    condition: Callable[[Mapping[str, int], list[dict[str, Any]]], bool],
    what: str,
    releases: ReleaseLog | None = None,
    holding: tuple[str, ...] = (),
) -> None:
    """Wait for the kernel pool to reach a state the product promises.

    A state in which the `holding` sessions hold kernels cannot be reached
    once one of them released its kernel: under a loaded runner the scaled
    idle release can fire before the spares are replenished. A release the
    daemon logged since `releases.start` voids the repetition."""
    deadline = time.monotonic() + POOL_WAIT_SECONDS
    while True:
        held, processes = meter.kernels()
        if condition(held, processes):
            return
        if releases is not None:
            for session in holding:
                if releases.released(session):
                    raise KernelReleased(
                        f"session {session} released its kernel before {what}"
                    )
        if time.monotonic() > deadline:
            raise AssertionError(
                f"kernel pool never reached: {what}: {held} {processes}"
            )
        time.sleep(0.2)


def require_cohort(
    point: dict[str, Any],
    sessions: tuple[str, ...],
    releases: ReleaseLog,
    label: str,
) -> None:
    """The checkpoint still shows the cohort `await_pool` saw. Under a loaded
    runner a held session can release its kernel between the two; a release
    the daemon logged voids the repetition."""
    if pool_cohort_ready(point["kernels"], point["processes"], sessions):
        return
    for session in sessions:
        if releases.released(session):
            raise KernelReleased(
                f"session {session} released its kernel before the {label} checkpoint"
            )
    kinds = [(item["pid"], item["kind"]) for item in point["processes"]]
    raise AssertionError(
        f"pool sharing cohort changed at {label} checkpoint: {point['kernels']} {kinds}"
    )


def peak_breakdown(
    peak: dict[str, Any], retained: dict[str, Any], start: dict[str, Any]
) -> dict[str, Any]:
    """Diagnostic, not gated: what each process kind and BEAM memory category
    reached during a turn over its retained value before it. "kinds" is each
    kind's own maximum, "at_peak" the kinds at the sample where the gated tree
    USS peaked; kernels and spares started by the turn count from 0.
    "carriers" and "blocks" are BEAM allocator high-water marks over their
    value when the turn began, summed over allocator instances (an upper
    bound, since instances need not peak together)."""
    before = uss_by_kind(retained["processes"] + retained["others"])
    beam = peak["beam_peak"]
    before_alloc = start["beam_peak"]["allocators"]
    return {
        "kinds": {k: v - before.get(k, 0) for k, v in peak["kinds"].items()},
        "at_peak": {k: v - before.get(k, 0) for k, v in peak["at_peak"].items()},
        "retained": before,
        "beam": {
            k: v - retained["beam"].get(k, 0) for k, v in beam["categories"].items()
        },
        "beam_at_peak": {
            k: v - retained["beam"].get(k, 0) for k, v in beam["at_peak"].items()
        },
        "beam_top": beam["top"],
        "carriers": beam["allocators"]["carriers_max"] - before_alloc["carriers"],
        "blocks": beam["allocators"]["blocks_max"] - before_alloc["blocks"],
    }


def pool_processes(
    held: Mapping[str, int], processes: list[dict[str, Any]]
) -> list[dict[str, Any]]:
    """Zygote, spares and forks that no session holds."""
    kernels = set(held.values())
    return [
        item
        for item in processes
        if item["kind"] in ("zygote", "spare", "forked") and item["pid"] not in kernels
    ]


def pool_cohort_ready(
    held: Mapping[str, int], processes: list[dict[str, Any]], sessions: tuple[str, ...]
) -> bool:
    spares = sum(
        item["kind"] in ("spare", "forked") and item["pid"] not in held.values()
        for item in processes
    )
    return (
        set(held) == set(sessions)
        and spares == POOL_SPARES
        and sum(item["kind"] == "zygote" for item in processes) == 1
    )


def measured_read(app: Albedo, proxy: TCPProxy, path: str) -> dict[str, int]:
    before = proxy.totals()
    connection = http.client.HTTPConnection("127.0.0.1", proxy.port, timeout=30)
    try:
        connection.request(
            "GET",
            path,
            headers={
                "Authorization": "Bearer " + app.connection["token"],
                "Connection": "close",
            },
        )
        response = connection.getresponse()
        data = response.read()
        if response.status != 200:
            raise AssertionError((response.status, data))
    finally:
        connection.close()
    after = proxy.totals()
    return {key: after[key] - before[key] for key in before}


@dataclass(frozen=True)
class _TurnBaseline:
    wire: dict[str, int]
    written: int | None
    retained: dict[str, Any] | None
    start: dict[str, Any] | None
    tracing: bool


def _populate_peak_metrics(
    item: dict[str, Any],
    *,
    peak: dict[str, Any],
    retained: dict[str, Any],
    start: dict[str, Any],
    gc_trace: Any,
) -> None:
    item["peak_tree_pss"] = max(0, peak["tree_pss"] - retained["tree_pss"])
    item["peak_tree_uss"] = max(0, peak["tree_uss"] - retained["tree_uss"])
    item["peak_beam"] = max(0, peak["beam"] - retained["beam"]["total"])
    item["samples"] = peak["samples"]
    item["peak_breakdown"] = breakdown = peak_breakdown(peak, retained, start)
    item["peak_daemon_uss"] = max(0, breakdown["kinds"].get("daemon", 0))
    item["peak_beam_blocks"] = max(0, breakdown["blocks"])
    if gc_trace is not None:
        item["gc_trace"] = gc_trace


class _ScenarioRunner:
    def __init__(
        self,
        name: str,
        recording: Recordings,
        daemon: Daemon,
        writes: Writes | None,
    ) -> None:
        self.name = name
        self.recording = recording
        self.record = recording.record
        self.daemon = daemon
        self.writes = writes
        self.meter: Measurement | None = None
        self.api: TCPProxy | None = None
        self.app: Albedo | None = None
        self.checkpoints: list[dict[str, Any]] = []
        self.turns: list[dict[str, Any]] = []
        self.wire: dict[str, Any] = {}
        self.pool_sessions: dict[str, str] = {}

    def prepare(self, app: Albedo) -> None:
        executable = app.env.get("ALBEDO_DAEMON")
        cli = app.env.get("ALBEDO_TEST_CLI")
        service_manager = app.env["ALBEDO_SYSTEMCTL"]
        app.env.clear()
        app.env.update(
            PATH=os.environ["PATH"],
            HOME=str(app.root / "user-home"),
            LANG="C.UTF-8",
            TMPDIR=str(app.root),
            ALBEDO_HOME=str(app.home),
            ALBEDO_ROOT=str(ROOT),
            ALBEDO_NO_BROWSER="1",
            ALBEDO_SYSTEMCTL=service_manager,
            ALBEDO_PARENT_PID=str(os.getpid()),
            ALBEDO_INSPECT="1",
            ALBEDO_STANDBY="0",
            ALBEDO_IDLE_SECONDS="3600",
            ALBEDO_PRELOAD="0",
            ALBEDO_WEBHOOK_PORT="0",
            ALBEDO_KERNEL_GRACE_SECONDS="30",
            ERL_FLAGS=harness.TEST_VM_FLAGS,
        )
        if self.name == "pool":
            app.env["ALBEDO_TEST_TIME_SCALE"] = POOL_TIME_SCALE
            app.env["ALBEDO_KERNEL_SPARES"] = str(POOL_SPARES)
        if self.writes:
            app.env.update(self.writes.env)
        if executable:
            app.env["ALBEDO_DAEMON"] = executable
        if cli:
            app.env["ALBEDO_TEST_CLI"] = cli
        app.write_extensions({})

    def checkpoint(self, label: str, count: int) -> None:
        if self.meter:
            self.checkpoints.append(
                {"label": label, "count": count, **self.meter.retained()}
            )

    def _begin_turn(self, ordinal: int, *, measure: bool) -> _TurnBaseline:
        meter = self.meter
        before_wire = self.recording.proxy.totals()
        before_written = meter.written() if meter else None
        self.recording.turn = ordinal
        retained = meter.retained() if measure and meter else None
        start = meter.peaks() if measure and meter else None
        tracing = bool(measure and meter and os.environ.get("PERF_TRACE_GC"))
        if tracing and meter:
            meter.probe.call_json("trace_start")
        return _TurnBaseline(
            wire=before_wire,
            written=before_written,
            retained=retained,
            start=start,
            tracing=tracing,
        )

    def _run_turn_prompt(
        self,
        session: str,
        prompt: str,
        *,
        timeout: float,
    ) -> float:
        app = self.app
        assert app is not None
        begun = time.monotonic()
        app.prompt(session, prompt).close()
        app.idle(session, timeout=timeout)
        return (time.monotonic() - begun) * 1000

    def _finish_turn(
        self,
        session: str,
        ordinal: int,
        wall_ms: float,
        baseline: _TurnBaseline,
        *,
        measure: bool,
    ) -> dict[str, Any]:
        app = self.app
        api = self.api
        meter = self.meter
        assert app is not None and api is not None
        gc_trace = (
            meter.probe.call_json("trace_stop") if baseline.tracing and meter else None
        )
        after_wire = self.recording.proxy.totals()
        delta = {key: after_wire[key] - baseline.wire[key] for key in baseline.wire}
        peak = meter.peaks() if measure and meter else None
        client = measured_read(app, api, f"/sessions/{session}?tail=1")
        item: dict[str, Any] = {
            "turn": ordinal,
            **delta,
            "wall_ms": wall_ms,
            "client_received": client["received"],
        }
        if meter:
            assert baseline.written is not None
            item["written"] = meter.written() - baseline.written
        if measure:
            assert (
                peak is not None
                and baseline.retained is not None
                and baseline.start is not None
            )
            _populate_peak_metrics(
                item,
                peak=peak,
                retained=baseline.retained,
                start=baseline.start,
                gc_trace=gc_trace,
            )
        return item

    def turn(
        self,
        session: str,
        prompt: str,
        ordinal: int,
        *,
        measure: bool = True,
        timeout: float = 180,
    ) -> None:
        """One prompt to idle. Wire bytes are counted for every turn; memory
        (a full GC before and after, and the peak between) only when measured."""
        assert self.app is not None and self.api is not None
        measure = measure and self.meter is not None
        baseline = self._begin_turn(ordinal, measure=measure)
        wall_ms = self._run_turn_prompt(session, prompt, timeout=timeout)
        self.turns.append(
            self._finish_turn(session, ordinal, wall_ms, baseline, measure=measure)
        )

    def _prompts_for_turn_scenario(self) -> list[str]:
        if self.name == "kernel":
            return [cell("print('ready')")] + [
                cell(KERNEL_WORK[i % len(KERNEL_WORK)])
                for i in range(KERNEL_WARMUP_CELLS + KERNEL_CELLS)
            ]
        return [f"Turn {i + 1}. {SHORT}" for i in range(LONG_TURNS)]

    def _measure_long_attach(self, session: str) -> None:
        app = self.app
        api = self.api
        assert app is not None and api is not None
        # 200 is the largest tail the daemon serves.
        self.wire["attach_received"] = measured_read(
            app, api, f"/sessions/{session}?tail=200"
        )["received"]
        discovery = app.home / "daemon.json"
        original = discovery.read_text()
        discovery.write_text(json.dumps({**json.loads(original), "port": api.port}))
        try:
            before = api.totals()
            command = self.daemon.start_cli(
                "sessions",
                "read",
                session,
                str(LONG_TURNS),
                stdout=-1,
                stderr=-1,
            )
            stdout, stderr = command.communicate(timeout=45)
            if command.returncode:
                raise AssertionError((stdout, stderr))
            self.wire["cli_attach_received"] = (
                api.totals()["received"] - before["received"]
            )
        finally:
            discovery.write_text(original)

    def run_turn_scenario(self) -> None:
        app = self.app
        meter = self.meter
        assert app is not None
        session = app.session(name="performance fixture")
        if self.name == "kernel":
            (app.workspace / "calc.py").write_text("def add(a, b):\n    return a - b\n")
        prompts = self._prompts_for_turn_scenario()
        self.checkpoint("created", 0)
        kernel_pid = None
        releases = ReleaseLog(app.home / "daemon.log")
        for i, prompt in enumerate(prompts, 1):
            measured = measured_turn(self.name, i)
            self.turn(session, prompt, i, measure=measured)
            if self.name == "kernel" and meter and i == 1:
                # Releases count from before the read that saw this
                # kernel: one already under way is logged after it.
                mark = releases.size()
                kernel_pid = retained_kernel_pid(
                    meter.kernels()[0], session, None, releases
                )
                releases.start = mark
                # A resting kernel checkpoints after two quiet seconds.
                # Include serializer startup before measuring its retained
                # cost or the post-warm-up cell slope.
                state = app.home / "kernels" / f"{session}.state"
                harness.wait_until(
                    state.exists, 15, "resting kernel never checkpointed state"
                )
            if not measured:
                continue
            mark = releases.size()
            self.checkpoint("turn", i)
            if self.name == "kernel" and meter:
                kernel_pid = retained_kernel_pid(
                    self.checkpoints[-1]["kernels"], session, kernel_pid, releases
                )
                releases.start = mark
        if self.name == "long":
            self._measure_long_attach(session)

    def run_fan_out(self) -> None:
        app = self.app
        assert app is not None
        for i in range(1, 21):
            self.turn(app.session(name="performance fixture"), SHORT, i)
            # Every session: daemon PSS moves in allocator-carrier steps
            # of a few MB, so a three-point slope is noisy.
            self.checkpoint("sessions", i)

    def run_pool(self) -> None:
        app = self.app
        meter = self.meter
        assert app is not None
        assert meter is not None or self.record
        first = app.session(name="performance fixture")
        releases = ReleaseLog(app.home / "daemon.log")
        releases.start = releases.size()
        self.turn(first, cell("print('cold')"), 1)
        self.checkpoint("cold", 1)
        if meter:
            if first not in self.checkpoints[-1]["kernels"]:
                if releases.released(first):
                    raise KernelReleased("first kernel released before cold checkpoint")
                raise AssertionError(
                    "first kernel missing at cold checkpoint without logged release"
                )
            await_pool(
                meter,
                lambda held, _: first not in held,
                "first kernel released",
            )
        releases.start = releases.size()
        self.turn(first, cell("print('wake')"), 2)
        if meter:
            await_pool(
                meter,
                lambda held, procs: pool_cohort_ready(held, procs, (first,)),
                "configured spare cohort warmed by a wake",
                releases,
                (first,),
            )
            self.checkpoint("warm", 2)
            require_cohort(self.checkpoints[-1], (first,), releases, "warm")
        second = app.session(name="performance fixture")
        self.turn(second, cell("print('adopted')"), 3)
        if meter:
            await_pool(
                meter,
                lambda held, procs: pool_cohort_ready(held, procs, (first, second)),
                "configured spare cohort replenished after adoption",
                releases,
                (first, second),
            )
        self.checkpoint("adopted", 3)
        if meter:
            require_cohort(self.checkpoints[-1], (first, second), releases, "adopted")
        self.pool_sessions.update(first=first, second=second)

    def dispatch(self) -> None:
        app = self.app
        assert app is not None
        # Named sessions keep title requests out of the recorded workloads.
        if self.name == "boot":
            app.session(name="performance fixture")
            self.checkpoint("idle", 1)
        elif self.name in ("long", "kernel"):
            self.run_turn_scenario()
        elif self.name == "fan-out":
            self.run_fan_out()
        elif self.name == "pool":
            self.run_pool()

    def finalize_requests(self) -> list[dict[str, Any]]:
        provider_totals = self.recording.proxy.totals()
        provider_rows = [
            row for row in self.recording.proxy.rows if row.get("method") == "POST"
        ]
        # Each proxied request gets one recorded response, so the two pair up.
        if len(provider_rows) != len(self.recording.requests):
            raise AssertionError(
                f"{len(provider_rows)} proxied requests, "
                f"{len(self.recording.requests)} answered"
            )
        self.wire.update(
            provider_sent=provider_totals["sent"],
            provider_received=provider_totals["received"],
            client_received=sum(row["client_received"] for row in self.turns),
            provider_requests=len(self.recording.requests),
        )
        return [
            {
                key: info[key]
                for key in (
                    "turn",
                    "prompt_tokens",
                    "cached_tokens",
                    "request_bytes",
                )
            }
            | {key: row[key] for key in ("sent", "received")}
            for info, row in zip(self.recording.requests, provider_rows, strict=True)
        ]

    def run(self, cleanup: ExitStack) -> dict[str, Any]:
        started = time.monotonic()
        with (
            cleanup,
            Albedo(
                cast("harness.Provider", self.recording),
                providers={
                    "bonsai": {
                        "extension": "openai",
                        "baseUrl": self.recording.url,
                        "apiKey": "recorded",
                        "model": self.recording.model,
                        "protocol": "chat_completions",
                    }
                },
                prepare=self.prepare,
                daemon=self.daemon,
            ) as app,
        ):
            self.app = app
            if sys.platform == "linux":
                assert self.writes is not None
                self.meter = Measurement(app, self.writes)
                cleanup.callback(self.meter.close)
            elif not self.record:
                raise RuntimeError(
                    "memory measurements require Linux /proc; macOS is recording-only"
                )
            self.api = TCPProxy("127.0.0.1", app.connection["port"])
            cleanup.callback(self.api.close)
            self.checkpoint("empty", 0)
            if self.name == "long" and self.meter:
                self.meter.load_code()
            self.dispatch()
            self.checkpoint("final", len(self.turns))
            requests = self.finalize_requests()
            return {
                "recordings": {
                    "recorded_at": self.recording.recorded_at,
                    "model": self.recording.model,
                    "stale_turns": self.recording.stale_turns,
                },
                "wall_ms": (time.monotonic() - started) * 1000,
                "checkpoints": self.checkpoints,
                "turns": self.turns,
                "wire": self.wire,
                "requests": requests,
                "pool_sessions": self.pool_sessions,
            }


def run_scenario(
    name: str, upstream: str | None = None, *, recordings_dir: Path | None = None
) -> dict[str, Any]:
    """Replay one scenario, or record it from upstream when one is given."""
    recording = Recordings(
        (recordings_dir or Path(__file__).with_name("recordings")) / (name + ".json"),
        upstream,
    )
    daemon = Daemon("perf-" + name)
    cleanup = ExitStack()
    writes = None
    if sys.platform == "linux":
        writes = Writes()
        cleanup.callback(writes.close)
    cleanup.push(lambda failure, *_: recording.close(complete=failure is None))
    cleanup.callback(daemon.shutdown)
    return _ScenarioRunner(name, recording, daemon, writes).run(cleanup)
