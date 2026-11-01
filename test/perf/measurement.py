"""Retained major-GC BEAM bytes and Linux tree PSS/USS, reusing density accounting."""

from __future__ import annotations

import json
from pathlib import Path
import re
import subprocess
import sys
import threading
import time
import uuid

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/manual"))
from manual.agent_density import processes  # noqa: E402
from inspect_support import Inspection  # noqa: E402


def tree(app):
    items = processes(app)
    items.extend(
        {"pid": command.pid, "kind": "cli"}
        for command in app.daemon._commands
        if command.poll() is None
    )
    for item in items:
        # One read gives PSS and USS from the same instant. A process that
        # exits after listing is gone: missing, ESRCH, or an empty zombie rollup.
        try:
            fields = Path(f"/proc/{item['pid']}/smaps_rollup").read_text().splitlines()
        except (FileNotFoundError, ProcessLookupError):
            fields = []
        sizes = {
            line.split()[0]: int(line.split()[1]) * 1024
            for line in fields
            if line.endswith(" kB")
        }
        item["pss"] = sizes.get("Pss:", 0)
        item["uss"] = sum(
            sizes.get(key, 0)
            for key in ("Private_Clean:", "Private_Dirty:", "Private_Hugetlb:")
        )
    return items


class Probe:
    """One erl node that stays connected to the daemon's inspect node and calls
    albedo_perf_probe functions; starting an erl per call cost ~0.5 s each."""

    MARK = "<<albedo-perf-end>>"

    def __init__(self, app):
        source = Path(__file__).with_name("albedo_perf_probe.erl")
        Inspection(app, source)  # compiles the probe into app.root
        log = (app.home / "daemon.log").read_text(errors="replace")
        node = re.findall(rf"inspect: node (albedo_{app.daemon._pid}@[^\s]+)", log)[-1]
        cookie = (app.home / "inspect.cookie").read_text().strip()
        beam = json.dumps(str(app.root / "albedo_perf_probe.beam"))
        loop = (
            f"Node = '{node}', {{ok, Bin}} = file:read_file({beam}), "
            "{module, _} = rpc:call(Node, code, load_binary, "
            '[albedo_perf_probe, "probe.erl", Bin]), '
            'Loop = fun L() -> case io:get_line("") of eof -> halt(); Line -> '
            "F = list_to_atom(string:trim(Line)), "
            "case rpc:call(Node, albedo_perf_probe, F, [], 60000) of "
            '{badrpc, E} -> io:format("ERROR ~p~n", [E]); '
            "R -> io:put_chars(R), io:nl() end, "
            f'io:put_chars("{self.MARK}\\n"), L() end end, Loop().'
        )
        self.process = subprocess.Popen(
            [
                "erl",
                "+S",
                "1:1",
                "-sname",
                f"perf_{uuid.uuid4().hex}",
                "-setcookie",
                cookie,
                "-noshell",
                "-eval",
                loop,
            ],
            cwd=app.root,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
        )
        self.lock = threading.Lock()

    def call_json(self, function):
        assert self.process.stdin and self.process.stdout
        with self.lock:
            self.process.stdin.write(function + "\n")
            self.process.stdin.flush()
            lines = []
            while (line := self.process.stdout.readline()) and line.rstrip(
                "\n"
            ) != self.MARK:
                lines.append(line)
        output = "".join(lines).strip()
        if not line or output.startswith("ERROR"):
            raise AssertionError(f"probe {function} failed: {output}")
        return json.loads(output)

    def close(self):
        if self.process.stdin:
            self.process.stdin.close()
        try:
            self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()


class Measurement:
    def __init__(self, app):
        self.app = app
        self.probe = Probe(app)
        self.probe.call_json("start")
        self.peak_pss = 0
        self.peak_uss = 0
        self.samples = 0
        self.errors = []
        self.done = threading.Event()
        self.lock = threading.Lock()
        self.thread = threading.Thread(target=self.sample, daemon=True)
        self.thread.start()

    def sample(self):
        while not self.done.is_set():
            started = time.monotonic()
            try:
                items = tree(self.app)
                with self.lock:
                    self.peak_pss = max(
                        self.peak_pss, sum(item["pss"] for item in items)
                    )
                    self.peak_uss = max(
                        self.peak_uss, sum(item["uss"] for item in items)
                    )
                    self.samples += 1
            except Exception as error:
                self.errors.append(str(error))
                return
            self.done.wait(max(0, 0.05 - (time.monotonic() - started)))

    def retained(self):
        # Session actors hibernate after two quiet 100 ms ticks. No adaptive
        # settling or minimum selection: every checkpoint follows the same rule.
        time.sleep(0.3)
        snapshot = self.probe.call_json("snapshot")
        snapshot["processes"] = tree(self.app)
        snapshot["tree_pss"] = sum(item["pss"] for item in snapshot["processes"])
        snapshot["tree_uss"] = sum(item["uss"] for item in snapshot["processes"])
        by_pid = {item["pid"]: item for item in snapshot["processes"]}
        for session, pid in snapshot["kernels"].items():
            if pid not in by_pid:
                raise RuntimeError(f"live kernel {pid} missing from measured tree")
            snapshot["sessions"].setdefault(session, {"bytes": 0, "processes": 0})[
                "kernel_uss"
            ] = by_pid[pid]["uss"]
        return snapshot

    def kernels(self):
        """Held session kernels by session id, and the tree's processes."""
        return self.probe.call_json("kernels"), tree(self.app)

    def peaks(self):
        beam = self.probe.call_json("peak")["total"]
        with self.lock:
            values = {
                "tree_pss": self.peak_pss,
                "tree_uss": self.peak_uss,
                "beam": beam,
                "samples": self.samples,
            }
            self.peak_pss = self.peak_uss = self.samples = 0
        return values

    def close(self):
        self.done.set()
        self.thread.join()
        self.probe.call_json("stop")
        self.probe.close()
        if self.errors:
            raise RuntimeError(self.errors)
