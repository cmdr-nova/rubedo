"""Fresh spare kernels are single-use, bounded, and never adopted across a bundle edit."""

import ast
from pathlib import Path
import subprocess
import unittest

from harness import Albedo, Provider, alive, exclusive, python, text, wait_until
from inspect_support import Inspection
from kernel_support import MARKER, ModelCells, editable_daemon


@exclusive
class KernelPoolTests(ModelCells, unittest.TestCase):
    bundle: Path

    def boot(self, *, spares=1, release=False):
        self.cells = []

        def script(request):
            if request["input"][-1].get("role") == "user" and self.cells:
                return python(self.cells.pop(0))
            return text("ok")

        def prepare(app):
            launcher, self.bundle = editable_daemon(app.root)
            app.env.update(
                ALBEDO_DAEMON=str(launcher),
                ALBEDO_INSPECT="1",
                ALBEDO_KERNEL_SPARES=str(spares),
                ALBEDO_KERNEL_RELEASE_WITH_SPARE="1" if release else "0",
            )

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()
        self.inspection = Inspection(self.app)

    def spare_pids(self):
        """Pids of ready spares: children of a waiting `albedo_bridge.py spare`.

        An adopted kernel keeps the spare script's name but no helper parent."""
        rows = [
            line.split(None, 2)
            for line in subprocess.check_output(
                ["ps", "-axo", "pid=,ppid=,command="], text=True
            ).splitlines()
        ]
        script = str(self.bundle / "albedo_spare.py")
        helper = str(self.bundle / "albedo_bridge.py") + " spare"
        helpers = {int(pid) for pid, _, command in rows if helper in command}
        return {
            int(pid)
            for pid, ppid, command in rows
            if script in command and int(ppid) in helpers
        }

    def ready(self, *, excluding=()):
        found = set()

        def available():
            nonlocal found
            found = self.spare_pids() - set(excluding)
            if not found:
                return False
            return (
                self.inspection.evaluate(
                    "Names = Call(erlang, registered, []), "
                    '[Name] = [N || N <- Names, lists:prefix("albedo_registry", atom_to_list(N))], '
                    "Subject = Call('gleam@erlang@process', named_subject, [Name]), "
                    "{ok, Runtime} = Call('albedo@daemon@registry', host, [Subject]), "
                    "io:write(Call('albedo@harness@runtime', spare_available, [Runtime]))"
                )
                == "true"
            )

        wait_until(available, 15, "the runtime did not refill its fresh spare")
        return found

    def value(self, code):
        result, _ = self.cell(code)
        self.assertEqual(result["status"], "ok", result)
        return ast.literal_eval(result["value"])

    def test_spare_is_adopted_released_once_and_refilled(self):
        self.boot(release=True)
        before = self.ready()
        first = self.value("import os\nsentinel = 41\nos.getpid()")
        self.assertIn(first, before, "the first cell did not adopt a spare")
        wait_until(lambda: not alive(first), 15, "the resting kernel was not released")
        next_spares = self.ready()
        self.assertTrue(before.isdisjoint(next_spares))
        second, sentinel = self.value("(os.getpid(), sentinel)")
        self.assertIn(second, next_spares)
        self.assertNotEqual(first, second)
        self.assertEqual(sentinel, 41)
        wait_until(
            lambda: not alive(second), 15, "the adopted kernel returned to the pool"
        )
        self.assertTrue(self.ready().isdisjoint({first, second}))

    def test_live_background_work_keeps_the_adopted_kernel(self):
        self.boot(release=True)
        self.ready()
        gate = self.app.workspace / "background-gate"
        program = f"import pathlib, time; p = pathlib.Path({str(gate)!r}); exec('while not p.exists(): time.sleep(0.01)')"
        pid = self.value(
            f"import os, sys\njob = run(sys.executable, '-c', {program!r})\nos.getpid()"
        )
        self.assertTrue(alive(pid))
        self.assertEqual(self.value("(os.getpid(), job.exit_code)"), (pid, None))
        gate.touch()
        self.value("await job\n42")
        wait_until(lambda: not alive(pid), 15, "a finished job pinned its kernel")

    def test_an_empty_pool_uses_a_cold_kernel(self):
        self.boot(spares=0)
        pid = self.value("import os\nos.getpid()")
        self.assertTrue(alive(pid))
        self.assertEqual(self.spare_pids(), set())

    def test_a_changed_bundle_is_not_adopted(self):
        self.boot()
        before = self.ready()
        with (self.bundle / "albedo_bundle.py").open("a") as source:
            source.write(MARKER)
        pid, marker = self.value(
            "import os, albedo_bundle\n(os.getpid(), albedo_bundle.MARKER)"
        )
        self.assertNotIn(pid, before)
        self.assertEqual(marker, "new bundle")
        wait_until(
            lambda: all(not alive(old) for old in before),
            15,
            "the stale spare survived its rejected adoption",
        )

    def test_shutdown_stops_spares_but_detaches_an_adopted_kernel(self):
        self.boot()
        self.ready()
        adopted = self.value("import os\nos.getpid()")
        ready = self.ready(excluding={adopted})
        self.app.restart()
        wait_until(
            lambda: all(not alive(pid) for pid in ready),
            15,
            "a fresh spare survived daemon shutdown",
        )
        self.assertTrue(alive(adopted), "shutdown ended an adopted detached kernel")
