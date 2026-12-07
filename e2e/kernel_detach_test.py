"""A session's kernel outlives its daemon and its connection.

The kernel runs detached and the daemon connects to its socket directly; it
reattaches after a restart (graceful or crash) and after the connection drops
mid-cell, so the namespace, the kernel process, and an in-flight cell's result
all survive. Stopping the daemon with its kernels ends them instead.

The reattach, wedge and orphan verdicts are checked on a test clock in
apps/albedo/test/albedo/kernel/kernel_policy_test.gleam and
driver_model_test.gleam.
"""

import ast
import json
import os
import signal
import subprocess
import unittest
from contextlib import suppress
from pathlib import Path
from typing import Any

import harness
from harness import Albedo, Provider, Reply, alive, exclusive, python, text


def bridges(home: Path) -> list[int]:
    """Pids of the bridges whose kernel lives under this daemon's home."""
    listing = subprocess.run(
        ["ps", "-axo", "pid=,command="], capture_output=True, text=True, check=True
    ).stdout
    return [
        int(line.split(None, 1)[0])
        for line in listing.splitlines()
        if "albedo_bridge.py" in line and str(home) in line
    ]


def kill(*pids: int) -> None:
    for pid in pids:
        with suppress(OSError):
            os.kill(pid, signal.SIGKILL)


# exclusive: restarts the daemon
@exclusive
class KernelDetachTests(unittest.TestCase):
    def setUp(self) -> None:
        self.cells: list[str] = []
        self.cell_timeout_ms = 60_000

        def script(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("role") == "user" and self.cells:
                return python(self.cells.pop(0), timeout_ms=self.cell_timeout_ms)
            return text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

        self.app = Albedo(
            self.provider,
            protocol="responses",
            prepare=lambda app: app.env.update(
                ALBEDO_TEST_TIME_SCALE="5", ALBEDO_IDLE_SECONDS="600"
            ),
        )
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def cell(self, code: str) -> dict[str, Any]:
        """Run one cell through a model turn and return its tool result."""
        self.cells.append(code)
        self.app.prompt(self.session, "run it").close()
        self.app.idle(self.session)
        results = [
            json.loads(part["value"])
            for entry in self.app.history(self.session)["items"]
            if entry["kind"] == "tool_result" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        return results[-1]

    @exclusive
    def test_a_kernel_carries_on_across_restarts_drops_and_sigterm(self) -> None:
        """One kernel, its namespace and its job through every way the daemon
        lets go of it: graceful and crash restarts, a connection dropped
        mid-cell, and SIGTERM. Each restart's first request says what carried
        on, once."""
        first = self.cell("import os\nsurvivor = 41\nos.getpid()")
        kernel = first["value"]
        self.app.restart()
        self.cells.append("survivor")
        self.app.prompt(self.session, "run it").close()
        self.app.idle(self.session)
        self.assertIn(
            "The python kernel reattached; its variables and jobs carried on."
            " Nothing was running.",
            self.last_prompt(),
        )

        # A live job keeps the kernel between turns and rides the notice.
        started = self.cell(
            "import asyncio\nhold = run('sleep', '120')\n"
            "await asyncio.sleep(0.3)\nhold.id"
        )
        job = started["value"].strip("'\"")
        self.app.restart()
        after_stop = self.cell("survivor += 1\n(survivor, os.getpid())")
        self.assertEqual(after_stop["value"], f"(42, {kernel})")
        prompt = self.last_prompt()
        self.assertIn("<system-notice>The python kernel reattached", prompt)
        self.assertIn("Jobs still running: " + job, prompt)
        self.assertIn("sleep 120", prompt)
        self.cell("pass")
        self.assertNotIn("The python kernel reattached", self.last_prompt())

        self.app.restart(crash=True)
        after_crash = self.cell("survivor += 1\n(survivor, os.getpid())")
        self.assertEqual(after_crash["value"], f"(43, {kernel})")

        # The kernel drops the daemon's connection from its side a second in;
        # the cell's result still arrives, over no bridge.
        self.assertEqual(bridges(self.app.home), [], "a local kernel kept a bridge")
        slept = self.cell(
            "import socket, sys, threading\n"
            "link = sys.modules['albedo_cells'].LINK\n"
            "threading.Timer(1, link.connection.shutdown, [socket.SHUT_RDWR]).start()\n"
            "threading.Event().wait(3)\nprint('woke')\nos.getpid()"
        )
        self.assertEqual(slept["status"], "ok", slept)
        self.assertEqual(slept["output"].strip(), "woke")
        self.assertEqual(slept["value"], kernel)
        self.assertEqual(bridges(self.app.home), [])

        # SIGTERM closes the session's shell command and keeps its kernel:
        # kernel jobs survive detach, a person's shell command does not.
        marker = self.app.workspace / "sigterm-shell-pid"
        command_id = harness.operation_id()
        with self.app.api(
            f"/sessions/{self.session}/shell-commands/{command_id}",
            {"command": "echo $$ > sigterm-shell-pid; exec sleep 120"},
            method="PUT",
        ) as response:
            json.load(response)
        harness.wait_until(
            lambda: marker.exists() and marker.read_text().strip(),
            10,
            "the shell command did not start",
        )
        shell_pid = int(marker.read_text())
        self.addCleanup(kill, shell_pid)
        log = self.app.home / "daemon.log"
        offset = log.stat().st_size
        pid = self.app.connection["pid"]
        os.kill(pid, signal.SIGTERM)
        # The first signal may already have ended the VM.
        with suppress(ProcessLookupError):
            os.kill(pid, signal.SIGTERM)
        # The backstop forces a halt after 15 s, with room for scheduling.
        if not self.app.daemon._gone(timeout=20):
            self.fail("the daemon outlived SIGTERM")
        tail = log.read_text(errors="replace")[offset:]
        drains = [line for line in tail.splitlines() if line.startswith("shutdown: ")]
        self.assertEqual(len(drains), 1, tail)
        self.assertNotIn("SIGTERM received - shutting down", tail)
        # The shell helper finishes group cleanup after its daemon port closes.
        harness.wait_until(
            lambda: not alive(shell_pid), 10, "the session shell outlived the drain"
        )
        # The daemon is gone already, so restarting only boots the next one.
        self.app.restart()
        after = self.cell("survivor += 1\n(survivor, os.getpid())")
        self.assertEqual(after["value"], f"(44, {kernel})")
        notes = [
            part["text"]
            for entry in self.app.history(self.session)["items"]
            if entry["kind"] == "note"
            for part in entry["content"]
            if part["kind"] == "text"
        ]
        self.assertFalse([note for note in notes if "variables are gone" in note])

        # `daemon --stop --kernels` ends the kernel instead of leaving it; the
        # next daemon starts a fresh one with the variables the session saved.
        self.app.cli("daemon", "--stop", "--kernels")
        harness.wait_until(
            lambda: not alive(int(kernel)),
            15,
            "the kernel outlived daemon --stop --kernels",
        )
        self.app.restart()
        fresh = self.cell("survivor += 1\n(survivor, os.getpid())")
        survivor, pid = ast.literal_eval(fresh["value"])
        self.assertEqual(survivor, 45)
        self.assertNotEqual(str(pid), kernel)

    def last_prompt(self) -> str:
        """The newest model request's user text: where a notice would ride."""
        request = next(
            record["request"]
            for record in reversed(self.provider.requests)
            if any(
                item.get("role") == "user"
                for item in record["request"].get("input", [])
            )
        )
        return [
            item["content"] for item in request["input"] if item.get("role") == "user"
        ][-1]


if __name__ == "__main__":
    unittest.main()
