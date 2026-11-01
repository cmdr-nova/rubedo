"""Retained major-GC BEAM bytes and Linux tree PSS/USS, reusing density accounting."""

from __future__ import annotations

from pathlib import Path
import sys
import threading
import time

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


class Measurement:
    def __init__(self, app):
        self.app = app
        self.probe = Inspection(app, Path(__file__).with_name("albedo_perf_probe.erl"))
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
        if self.errors:
            raise RuntimeError(self.errors)
