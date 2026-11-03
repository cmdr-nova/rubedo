"""`/kernel restart` replaces a kernel that no longer answers with an empty one.

A cell can wedge its kernel so that nothing the model or the daemon sends gets
through: it swallows KeyboardInterrupt in a loop, or holds the GIL in C code
while the daemon restarts, which leaves the kernel busy and waited for. The
restart stops the running turn as esc does, ends the kernel and its jobs without
asking it anything, and the next turn gets an empty namespace and a notice that
names what ended. Saved variables are discarded, not restored.
"""

import ast
from contextlib import suppress
import json
import os
import signal
import unittest

import harness
from harness import Albedo, Provider, alive, exclusive, python, text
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


def end(pid):
    with suppress(OSError):
        os.kill(pid, signal.SIGKILL)


class Restarts(ModelCells, unittest.TestCase):
    def boot(self, prepare=None):
        self.cells = []

        def script(request):
            if request["input"][-1].get("role") == "user" and self.cells:
                return python(self.cells.pop(0))
            return text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def restart_kernel(self):
        with self.app.api(f"/sessions/{self.session}/kernel/restart", {}) as response:
            return json.load(response)

    def assert_ended(self, *pids):
        harness.wait_until(
            lambda: not any(alive(pid) for pid in pids),
            15,
            "the old kernel or its job outlived the restart",
        )

    def assert_empty(self, *old):
        after, prompt = self.cell(PROBE)
        survivor, pid = ast.literal_eval(after["value"])
        self.assertIsNone(survivor, "the restart kept or restored a variable")
        self.assertNotIn(pid, old)
        self.assertIn(NOTICE, prompt)
        return prompt


class KernelRestartTests(Restarts):
    def setUp(self):
        self.boot()

    def test_restart_stops_a_turn_whose_cell_ignores_interrupts(self):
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
    def setUp(self):
        self.boot()

    def test_restart_discards_variables_saved_to_disk(self):
        first, _ = self.cell("import os\nsurvivor = 41\nos.getpid()")
        kernel = int(first["value"])
        # Closing sessions save their variables; the next kernel would restore them.
        self.app.cli("daemon", "--stop", "--kernels")
        self.assert_ended(kernel)
        self.app.restart()

        result = self.restart_kernel()

        self.assertIsNone(result["old_kernel_id"], result)
        self.assert_empty(kernel)

    def test_restart_ends_a_kernel_busy_since_the_daemon_restarted(self):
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
