"""Stream through a private daemon and measure what each token costs.

Run in nix develop, with test/manual/bench/mock_openai_server.py serving:
  python3 test/manual/bench/stream_e2e_benchmark.py --daemon /tmp/a/albedo-daemon \
      [--daemon /tmp/b/albedo-daemon] [--rate 2000] [--tokens 20000] [--runs 3]

Each daemon (a launcher from test/snapshot-daemon.sh) gets a private home and
one session whose provider is the mock, streaming `--tokens` text deltas at
`--rate` per second. A `GET /events` follow reads the session's text as a
client would. Reported per run: the daemon process tree's CPU per token and
as a share of one core over the stream (ps, sampled every 50 ms; the idle
rate before the turn is reported beside it, not subtracted), the events and
batches the follow received, and the latency from the mock
sending a delta to the follow receiving the text that ends with it. Several
daemons alternate run by run, so drift hits them alike.
"""

import argparse
import contextlib
import http.client
import json
import shlex
import statistics
import sys
import threading
import time
import urllib.parse
from pathlib import Path
from typing import Any, Protocol

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "test"))
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "e2e"))
import harness
import subproc
from manual.bench.mock_openai_server import WORDS
from manual.bench.timing import SleepClock, WallClock, percentile
from scenario_support._ws_support import EventSocket

ROOT = Path(__file__).resolve().parents[3]


def tree_cpu_seconds(root: int) -> float:
    """User plus system CPU of `root` and its descendants, in seconds."""
    listing = subproc.run(
        ["ps", "-A", "-o", "pid=,ppid=,time="],
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    children: dict[int, list[int]] = {}
    times: dict[int, float] = {}
    for line in listing.splitlines():
        pid, ppid, cpu = line.split()
        children.setdefault(int(ppid), []).append(int(pid))
        times[int(pid)] = clock_seconds(cpu)
    total, stack = 0.0, [root]
    while stack:
        pid = stack.pop()
        total += times.get(pid, 0.0)
        stack.extend(children.get(pid, []))
    return total


def clock_seconds(text: str) -> float:
    """Ps TIME ([[dd-]hh:]mm:ss.cc) in seconds."""
    days, _, rest = text.rpartition("-")
    seconds = 0.0
    for part in rest.split(":"):
        seconds = seconds * 60 + float(part)
    return seconds + (int(days) * 86400 if days else 0)


class Clock(SleepClock, WallClock, Protocol):
    """What a run reads time from: the `time` module."""


class CpuSampler:
    """The daemon tree's CPU, sampled every 50 ms with the wall clock."""

    def __init__(self, pid: int, clock: Clock = time) -> None:
        self.pid = pid
        self.clock = clock
        self.samples: list[tuple[int, float]] = []
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self.sample, daemon=True)
        self.thread.start()

    def sample(self) -> None:
        while not self.stop.is_set():
            self.samples.append((self.clock.time_ns(), tree_cpu_seconds(self.pid)))
            self.stop.wait(0.05)

    def close(self) -> None:
        self.stop.set()
        self.thread.join(5)

    def between(self, start: int, end: int) -> float:
        """CPU seconds spent from wall time `start` to `end` (ns), interpolated."""
        return self.at(end) - self.at(start)

    def at(self, when: int) -> float:
        before = [s for s in self.samples if s[0] <= when]
        after = [s for s in self.samples if s[0] >= when]
        if not before or not after:
            raise ValueError("sampling did not cover the window")
        (t0, c0), (t1, c1) = before[-1], after[0]
        return c0 if t1 == t0 else c0 + (c1 - c0) * (when - t0) / (t1 - t0)


def inspect(app: harness.Albedo, expression: str) -> str:
    """Evaluate `expression` on the daemon (it booted with ALBEDO_INSPECT=1)."""
    done = subproc.run(
        [
            sys.executable,
            str(ROOT / "test/manual/inspect_daemon.py"),
            "eval",
            expression,
        ],
        env={
            **app.daemon.env,
            "ALBEDO_HOME": str(app.daemon.home),
            "PYTHONPATH": str(ROOT / "test"),
        },
        capture_output=True,
        text=True,
        check=False,
    )
    return done.stdout + done.stderr


class Tui:
    """The terminal client on `session`, in a detached tmux window."""

    def __init__(
        self, app: harness.Albedo, session: str, name: str, clock: Clock = time
    ) -> None:
        self.name = name
        cli = app.daemon.env.get("ALBEDO_TEST_CLI") or str(ROOT / "cli/bin/albedo")
        # The daemon's environment names its launcher, so the client takes
        # the running daemon as its own build.
        script = app.daemon.root / f"{name}.sh"
        exports = "".join(
            f"export {key}={shlex.quote(value)}\n"
            for key, value in app.daemon.env.items()
        )
        script.write_text(
            f"{exports}exec {shlex.quote(cli)} resume {shlex.quote(session)}\n"
        )
        subproc.run(
            [
                *("tmux", "new-session", "-d", "-s", name, "-x", "200", "-y", "50"),
                *("sh", str(script)),
            ],
            check=True,
        )
        # Start-up can ask first: whether to restart a daemon from another
        # build (keeping it attaches) and to acknowledge moved credentials.
        answers = {"Restart Albedo?": ["n", "Enter"], "Press Enter": ["Enter"]}
        for _ in range(20):
            clock.sleep(0.25)
            screen = subproc.run(
                ["tmux", "capture-pane", "-p", "-t", name],
                capture_output=True,
                text=True,
                check=False,
            ).stdout
            for prompt, keys in list(answers.items()):
                if prompt in screen:
                    subproc.run(["tmux", "send-keys", "-t", name, *keys], check=True)
                    del answers[prompt]
        self.pid = int(
            subproc.run(
                ["tmux", "display", "-p", "-t", name, "#{pane_pid}"],
                capture_output=True,
                text=True,
                check=True,
            ).stdout
        )

    def close(self) -> None:
        subproc.run(["tmux", "kill-session", "-t", self.name], check=False)


class Follow:
    """A `GET /events` follow of one session that stamps every text event."""

    def __init__(self, app: harness.Albedo, session: str, clock: Clock = time) -> None:
        self.clock = clock
        self.socket = EventSocket(app, timeout=120)
        self.socket.follow_session("bench", session)
        first = self.socket.batch("bench")
        assert first["events"][0]["type"] == "reset", first
        self.arrivals: list[tuple[int, int]] = []
        self.events = 0
        self.batches = 0
        self.size = 0
        self.thread = threading.Thread(target=self.read, daemon=True)
        self.thread.start()

    def read(self) -> None:
        try:
            self.collect()
        except OSError, ValueError:
            return  # closed by close()

    def collect(self) -> None:
        while (batch := self.socket.next_batch("bench")) is not None:
            now = self.clock.time_ns()
            texts = [e for e in batch["events"] if e["type"] == "text"]
            if texts:
                self.batches += 1
            for event in texts:
                self.events += 1
                self.size += len(event["data"]["text"])
            if texts:
                self.arrivals.append((now, self.size))

    def close(self) -> None:
        self.socket.close()
        self.thread.join(5)


def latencies(sent: list[list[int]], arrivals: list[tuple[int, int]]) -> list[float]:
    """Milliseconds from each delta's send to the first arrival covering it."""
    ends, size = [], 0
    for _, bytes_ in sent:
        size += bytes_
        ends.append(size)
    found, at = [], 0
    for (send, _), end in zip(sent, ends, strict=True):
        while at < len(arrivals) and arrivals[at][1] < end:
            at += 1
        if at == len(arrivals):
            break
        found.append((arrivals[at][0] - send) / 1e6)
    return found


def one_run(
    app: harness.Albedo,
    origin: str,
    stream: str,
    args: argparse.Namespace,
    during: str | None = None,
    clock: Clock = time,
) -> dict[str, Any]:
    session = app.session(name="bench")
    follow = Follow(app, session, clock)
    sampler = CpuSampler(app.daemon.connection["pid"], clock)
    tui = Tui(app, session, f"bench-{session[-8:]}", clock) if args.tui else None
    tui_sampler = CpuSampler(tui.pid, clock) if tui else None
    inspected: list[str] = []
    try:
        clock.sleep(3.0 if tui else 0.3)
        pid, t0 = app.daemon.connection["pid"], clock.monotonic()
        c0 = tree_cpu_seconds(pid)
        clock.sleep(1.0)
        idle = (tree_cpu_seconds(pid) - c0) / (clock.monotonic() - t0)
        started = clock.monotonic()
        app.prompt(session, "go").close()
        probe = None
        if during:
            probe = threading.Thread(
                target=lambda: inspected.append(inspect(app, during)), daemon=True
            )
            clock.sleep(0.5)
            probe.start()
        # Polling the session would cost the daemon a capture each time, so
        # the follow says when the text is complete.
        deadline = clock.monotonic() + args.tokens / max(args.rate, 1) + 60
        while follow.size < expected_size(args.tokens) and clock.monotonic() < deadline:
            clock.sleep(0.01)
        wall = clock.monotonic() - started
        if probe:
            probe.join(120)
        app.idle(session, timeout=60)
    finally:
        follow.close()
        sampler.close()
        if tui and tui_sampler:
            tui_sampler.close()
            tui.close()
    sent = timings(origin, stream)
    lat = sorted(latencies(sent, follow.arrivals))
    first, last = sent[0][0], sent[-1][0]
    window = (last - first) / 1e9
    cpu = sampler.between(first, last)
    result: dict[str, Any] = {
        "tokens": len(sent),
        "received_chars": follow.size,
        "expected_chars": expected_size(args.tokens),
        "events": follow.events,
        "batches": follow.batches,
        "turn_s": round(wall, 3),
        "stream_s": round(window, 3),
        "cpu_us_per_tok": round(1e6 * cpu / max(1, len(sent)), 1),
        "cpu_pct": round(100 * cpu / max(window, 1e-9), 1),
        "idle_cpu_pct": round(100 * idle, 2),
        "lat_p50_ms": round(percentile(lat, 0.5), 2) if lat else None,
        "lat_p99_ms": round(percentile(lat, 0.99), 2) if lat else None,
        "lat_max_ms": round(lat[-1], 2) if lat else None,
    }
    if tui_sampler:
        tui_cpu = tui_sampler.between(first, last)
        result["tui_cpu_pct"] = round(100 * tui_cpu / max(window, 1e-9), 1)
    if inspected:
        result["inspected"] = inspected[0]
    return result


def timings(origin: str, stream: str) -> list[list[int]]:
    """The mock's [send time, size] of every delta of `stream`'s last response."""
    address = urllib.parse.urlsplit(origin)
    connection = http.client.HTTPConnection(address.netloc, timeout=10)
    try:
        connection.request("GET", f"/timings/{stream}")
        return json.load(connection.getresponse())
    finally:
        connection.close()


def live_output(mode: str | None) -> Any:
    """Writes `mode` as the home's live output default before the daemon boots."""

    def prepare(app: harness.Albedo) -> None:
        if mode:
            (app.home / "picker.json").write_text(json.dumps({"live_output": mode}))

    return prepare


def expected_size(tokens: int) -> int:
    return sum(len(WORDS[i % len(WORDS)]) for i in range(tokens))


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--daemon", action="append", required=True)
    parser.add_argument(
        "--cli",
        action="append",
        default=[],
        help="the albedo CLI for each --daemon, in order (default cli/bin/albedo)",
    )
    parser.add_argument("--origin", default="http://127.0.0.1:8765")
    parser.add_argument("--rate", type=int, default=2000)
    parser.add_argument("--tokens", type=int, default=20000)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--protocol", default="responses")
    parser.add_argument(
        "--tui", action="store_true", help="attach the terminal client in tmux too"
    )
    parser.add_argument(
        "--erl-flags", default="", help="added to the daemon's VM flags"
    )
    parser.add_argument(
        "--batch", type=int, default=1, help="deltas the mock writes at a time"
    )
    parser.add_argument(
        "--live-output",
        choices=("stream", "capped", "off"),
        help="the home's live output default (the daemon's own is capped)",
    )
    parser.add_argument("--output", type=Path)
    parser.add_argument(
        "--during",
        help="an Erlang expression to evaluate on each daemon during one extra run",
    )
    args = parser.parse_args()
    # Every harness daemon resolves a snapshot; each one here is given its own.
    harness.os.environ.setdefault("ALBEDO_TEST_DAEMON", args.daemon[0])
    apps: list[harness.Albedo] = []
    results: dict[str, list[dict[str, Any]]] = {}
    with contextlib.ExitStack() as stack:
        for index, launcher in enumerate(args.daemon):
            stream = f"e2e{index}"
            base = (
                f"{args.origin}/{args.rate}/{args.tokens}/t0/b{args.batch}/s{stream}/v1"
            )
            daemon = harness.Daemon(
                f"bench{index}",
                env={
                    "ALBEDO_DAEMON": launcher,
                    "ALBEDO_STANDBY": "0",
                    **(
                        {"ALBEDO_TEST_CLI": args.cli[index]}
                        if index < len(args.cli)
                        else {}
                    ),
                    **({"ALBEDO_INSPECT": "1"} if args.during else {}),
                    "ERL_FLAGS": f"{harness.TEST_VM_FLAGS} {args.erl_flags}",
                },
            )
            providers = {
                "bench": {
                    "extension": "openai",
                    "baseUrl": base,
                    "apiKey": "bench",
                    "model": "mock",
                    "protocol": args.protocol,
                }
            }
            stack.callback(daemon.discard)
            app = stack.enter_context(
                harness.Albedo(
                    providers=providers,
                    daemon=daemon,
                    prepare=live_output(args.live_output),
                )
            )
            apps.append(app)
            results[launcher] = []
            # One warm-up run loads modules and opens the provider connection.
            one_run(app, args.origin, stream, args)
        for _ in range(args.runs):
            for index, (launcher, app) in enumerate(
                zip(args.daemon, apps, strict=True)
            ):
                result = one_run(app, args.origin, f"e2e{index}", args)
                results[launcher].append(result)
                print(launcher, json.dumps(result), flush=True)
        if args.during:
            for index, (launcher, app) in enumerate(
                zip(args.daemon, apps, strict=True)
            ):
                result = one_run(app, args.origin, f"e2e{index}", args, args.during)
                print(
                    launcher, result.pop("inspected", ""), json.dumps(result), sep="\n"
                )
    summary = {
        launcher: {
            key: statistics.median(run[key] for run in runs)
            for key in runs[0]
            if isinstance(runs[0][key], int | float)
        }
        for launcher, runs in results.items()
        if runs
    }
    print(json.dumps(summary, indent=2))
    if args.output:
        args.output.write_text(
            json.dumps({"runs": results, "median": summary}, indent=2)
        )


if __name__ == "__main__":
    main()
