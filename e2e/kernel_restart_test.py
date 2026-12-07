"""`/kernel restart` replaces a kernel that no longer answers with an empty one.

A cell can wedge its kernel so that nothing the model or the daemon sends gets
through: it swallows KeyboardInterrupt in a loop, or holds the GIL in C code
while the daemon restarts, which leaves the kernel busy and waited for. The
restart stops the running turn as esc does, ends the kernel and its jobs without
asking it anything, and the next turn gets an empty namespace and a notice that
names what ended. Saved variables are discarded, not restored.
"""

import ast
import json
import os
import re
import signal
import unittest
from collections.abc import Callable
from contextlib import suppress
from typing import Any

import harness
from harness import Albedo, Provider, Reply, alive, exclusive, latest_user, python, text
from kernel_support import ModelCells

# Writes its marker, then ignores every interrupt the daemon sends.
WEDGE = (
    "import pathlib, time\n"
    "pathlib.Path({marker!r}).touch()\n"
    "while True:\n"
    "    try:\n"
    "        time.sleep(0.05)\n"
    "    except KeyboardInterrupt:\n"
    "        pass"
)

PROBE = "import os\n(globals().get('survivor'), os.getpid())"

NOTICE = "The user restarted the python kernel with /kernel restart"


def end(pid: int) -> None:
    with suppress(OSError):
        os.kill(pid, signal.SIGKILL)


class Restarts(ModelCells, unittest.TestCase):
    def boot(self, prepare: Callable[[Albedo], Any] | None = None) -> None:
        self.cells = []

        def script(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("role") == "user" and self.cells:
                return python(self.cells.pop(0))
            return text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def restart_kernel(self) -> dict[str, Any]:
        with self.app.api(f"/sessions/{self.session}/kernel/restart", {}) as response:
            return json.load(response)

    def assert_ended(self, *pids: int) -> None:
        harness.wait_until(
            lambda: not any(alive(pid) for pid in pids),
            15,
            "the old kernel or its job outlived the restart",
        )

    def assert_empty(self, *old: int) -> str:
        after, prompt = self.cell(PROBE)
        survivor, pid = ast.literal_eval(after["value"])
        self.assertIsNone(survivor, "the restart kept or restored a variable")
        self.assertNotIn(pid, old)
        self.assertIn(NOTICE, prompt)
        return prompt


class KernelRestartTests(Restarts):
    def setUp(self) -> None:
        self.boot()

    def test_restart_stops_a_turn_whose_cell_ignores_interrupts(self) -> None:
        first, _ = self.cell(
            "import asyncio, os\nsurvivor = 41\nhold = run('sleep', '120')\n"
            "while hold.process is None:\n    await asyncio.sleep(0.01)\n"
            "(os.getpid(), hold.process.pid)"
        )
        self.assertEqual(first["status"], "ok", first)
        kernel, job = ast.literal_eval(first["value"])
        marker = self.app.workspace / "wedged"
        self.cells.append(WEDGE.format(marker=str(marker)))
        self.app.prompt(self.session, "wedge it").close()
        harness.wait_until(marker.exists, 30, "the wedging cell never started")

        result = self.restart_kernel()

        self.assertIsNotNone(result["old_kernel_id"], result)
        self.assertEqual(len(result["stopped_jobs"]), 1, result)
        self.assertEqual(len(result["ended_cells"]), 1, result)
        self.assert_ended(kernel, job)
        self.app.idle(self.session)
        prompt = self.assert_empty(kernel)
        self.assertIn("Jobs stopped by the restart", prompt)
        self.assertIn("Cells ended by the restart", prompt)


# exclusive: restarts the daemon
@exclusive
class KernelRestartAfterDaemonRestartTests(Restarts):
    def setUp(self) -> None:
        self.boot()

    def test_restart_discards_variables_saved_to_disk(self) -> None:
        first, _ = self.cell("import os\nsurvivor = 41\nos.getpid()")
        kernel = int(first["value"])
        # Closing sessions save their variables; the next kernel would restore them.
        self.app.cli("daemon", "--stop", "--kernels")
        self.assert_ended(kernel)
        self.app.restart()

        result = self.restart_kernel()

        self.assertIsNone(result["old_kernel_id"], result)
        self.assert_empty(kernel)

    def test_restart_ends_a_kernel_busy_since_the_daemon_restarted(self) -> None:
        """The daemon waits for a busy kernel indefinitely and never ends it
        itself; the restart does, without the kernel ever answering."""
        gate = self.app.workspace / "busy-gate"
        first, _ = self.cell(
            "import ctypes, os, threading, time\n"
            "def hold():\n"
            f"    while not os.path.exists({str(gate)!r}):\n"
            "        time.sleep(0.05)\n"
            "    ctypes.PyDLL(None).sleep(600)  # libc sleep, GIL held\n"
            "threading.Thread(target=hold, daemon=True).start()\n"
            "survivor = 41\nos.getpid()"
        )
        kernel = int(first["value"])
        self.addCleanup(end, kernel)

        self.app.restart(prepare=lambda _: gate.touch())
        self.restart_kernel()

        self.assert_ended(kernel)
        self.assert_empty(kernel)


LEAD_SPAWN = """kid = await agents.self.spawn(
    'hold a variable', name='kid', model=(await agents.models())[0]
)
print('KID=' + kid.id)
"""
LEAD_RESTART = """try:
    await commands.kernel('restart')
except CommandsError as error:
    print('SELF', error)
print('STATUS', sorted(await commands.kernel()))
report = await commands.kernel('restart', 'kid')
print('RESTARTED', sorted(report))
"""
OUTSIDER = """try:
    await commands.kernel('restart', {kid!r})
except CommandsError as error:
    print('OUTSIDER', error)
"""


class ParentRestartTests(unittest.TestCase):
    def test_a_parent_restarts_its_childs_kernel_and_no_one_else_may(self) -> None:
        def script(request: dict[str, Any]) -> Reply:
            last = request["messages"][-1]
            if last.get("role") != "user":
                return text("ok")
            user = latest_user(request)
            if user == "spawn a kid":
                return python(LEAD_SPAWN)
            if 'kind="task"' in user:
                return python("survivor = 41\nprint('HELD')")
            if user == "restart the kid":
                return python(LEAD_RESTART)
            if user.startswith("probe"):
                return python("print('SURVIVOR', globals().get('survivor'))")
            if user.startswith("restart "):
                return python(OUTSIDER.format(kid=user.split()[1]))
            return text("ok")

        provider = Provider(script)
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            lead = app.session()
            app.prompt(lead, "spawn a kid").close()
            spawned = tool_output(provider, "KID=", "no spawn")
            match = re.search(r"KID=([0-9a-f-]+)", spawned)
            assert match is not None
            kid = match.group(1)
            tool_output(provider, "HELD", "the child never ran its cell")
            app.idle(kid)
            app.idle(lead)

            app.prompt(lead, "restart the kid").close()
            restarted = tool_output(provider, "RESTARTED", "no restart")
            self.assertIn(
                "the model may only restart a child's or peer's kernel", restarted
            )
            self.assertIn(
                "STATUS ['build', 'instance_id', 'live_job_count', 'state']", restarted
            )
            self.assertIn(
                "RESTARTED ['ended_cells', 'old_kernel_id', 'stopped_jobs']", restarted
            )
            app.idle(lead)

            app.prompt(kid, "probe").close()
            probed = tool_output(provider, "SURVIVOR", "no probe")
            self.assertIn("SURVIVOR None", probed)
            seen = next(
                " ".join(str(m.get("content", "")) for m in r["request"]["messages"])
                for r in provider.requests
                if latest_user(r["request"]).startswith("probe")
            )
            self.assertIn("which started you, restarted the python kernel", seen)

            outsider = app.session()
            app.prompt(outsider, f"restart {kid}").close()
            refused = tool_output(provider, "OUTSIDER", "no outsider turn")
            self.assertIn(
                "you can only restart the kernels of your own children or peers",
                refused,
            )


def tool_output(provider: Provider, marker: str, missing: str) -> str:
    """The first tool result any session sent that holds `marker`, once one has."""

    def found() -> str | None:
        for record in provider.requests:
            for message in record["request"]["messages"]:
                content = str(message.get("content", ""))
                if message.get("role") == "tool" and marker in content:
                    return content
        return None

    try:
        harness.wait_until(found, 60, missing)
    except AssertionError:
        seen = [
            str(message.get("content", ""))[-600:]
            for record in provider.requests[-2:]
            for message in record["request"]["messages"][-2:]
        ]
        raise AssertionError(f"{missing}; requests ended with: {seen[-6:]}") from None
    result = found()
    assert result is not None
    return result
