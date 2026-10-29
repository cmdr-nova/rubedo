"""Lazy kernels: a turn holds no Python kernel until its first tool call."""

import json
from pathlib import Path
import subprocess
import threading
import time
import unittest

from harness import Albedo, Provider, exclusive, latest_user, python, text
from kernel_support import editable_daemon

IDLE_SECONDS = 2


def kernels(home):
    """Pids of the kernels whose run directory is under this daemon's home."""
    listing = subprocess.run(
        ["ps", "-axo", "pid=,command="], capture_output=True, text=True, check=True
    ).stdout
    return [
        int(line.split(None, 1)[0])
        for line in listing.splitlines()
        if "albedo_kernel.py" in line and f"{home}/run/" in line
    ]


def wait_until(predicate, timeout=20):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return True
        time.sleep(0.05)
    return predicate()


def inputs(record):
    return record["request"]["input"]


# exclusive: lazy kernels and the idle timeout are daemon-wide, and the tests
# count every kernel the daemon runs
@exclusive
class KernelLazyTests(unittest.TestCase):
    def setUp(self):
        self.model_gate = threading.Event()
        self.model_waiting = threading.Event()
        self.cells = {}

        def script(request):
            if request["input"][-1].get("role") == "user":
                prompt = latest_user(request).split("<system-note>")[0]
                if prompt in self.cells:
                    return python(self.cells[prompt])
                if prompt.startswith("wait for the model"):
                    self.model_waiting.set()
                    self.model_gate.wait(60)
                    return text("waited")
            return text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

    def start(self, slow_marker=None):
        def prepare(app):
            app.env.update(
                ALBEDO_KERNEL_LAZY="1",
                ALBEDO_TEST_TIME_SCALE="100",
                ALBEDO_IDLE_SECONDS=str(IDLE_SECONDS),
            )
            if slow_marker is not None:
                launcher, bundle = editable_daemon(app.root)
                kernel = bundle / "albedo_kernel.py"
                kernel.write_text(
                    "import os as _os, time as _time\n"
                    f"if _os.path.exists({str(slow_marker)!r}):\n"
                    "    _time.sleep(3)\n" + kernel.read_text()
                )
                app.env.update(ALBEDO_DAEMON=str(launcher))

        app = Albedo(self.provider, protocol="responses", prepare=prepare)
        app.__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        return app

    def turn(self, app, session, prompt):
        app.prompt(session, prompt).close()
        app.idle(session)

    def test_text_turns_and_model_waits_hold_no_kernel(self):
        app = self.start()
        existing = set(kernels(app.home))
        session = app.session()
        self.turn(app, session, "just talk")
        self.assertEqual(set(kernels(app.home)) - existing, set())

        self.cells["remember"] = "answer = 7\nrows = [1, 2, 3]"
        self.turn(app, session, "remember")
        self.assertEqual(len(set(kernels(app.home)) - existing), 1)
        self.assertTrue(
            wait_until(lambda: not set(kernels(app.home)) - existing),
            "idle kernel outlived its limit",
        )

        app.prompt(session, "wait for the model").close()
        self.assertTrue(self.model_waiting.wait(30))
        time.sleep(0.5)
        self.assertEqual(
            set(kernels(app.home)) - existing,
            set(),
            "a turn waiting on its model must not hold a kernel",
        )
        self.model_gate.set()
        app.idle(session)

        self.cells["recall"] = "print('recalled', answer, rows)"
        self.turn(app, session, "recall")
        after = inputs(self.provider.requests[-1])
        self.assertTrue(
            any("recalled 7 [1, 2, 3]" in item.get("output", "") for item in after),
            after,
        )
        notices = [
            json.dumps(item)
            for item in after
            if item.get("role") == "user" and "restored from disk" in json.dumps(item)
        ]
        self.assertEqual(len(notices), 1, after)

    def test_interrupt_while_the_kernel_starts_runs_no_cell(self):
        slow = Path("/tmp") / f"albedo-slow-{time.monotonic_ns()}"
        self.addCleanup(lambda: slow.unlink(missing_ok=True))
        app = self.start(slow_marker=slow)
        session = app.session()
        written = app.workspace / "written"
        self.cells["write"] = f"open({str(written)!r}, 'w').write('x')"
        slow.touch()
        start = len(self.provider.requests)
        with app.prompt(session, "write") as response:
            input_id = json.load(response)["id"]
        self.assertTrue(wait_until(lambda: len(self.provider.requests) > start))
        with app.api(f"/sessions/{session}?tail=0") as response:
            captured = json.load(response)
        # The cell is now waiting on the slow kernel.
        time.sleep(0.5)
        interrupted = time.monotonic()
        app.api(
            f"/sessions/{session}/interrupt",
            {
                "run_id": captured["status"]["run_id"],
                "through_input_order": captured["input_order"],
            },
        ).close()

        def receipt():
            with app.api(f"/sessions/{session}/inputs/{input_id}") as response:
                return json.load(response).get("turn") or {}

        # The run ends at once, not when the kernel it was waiting on starts.
        self.assertTrue(
            wait_until(lambda: receipt().get("state") == "interrupted", timeout=2)
        )
        self.assertLess(time.monotonic() - interrupted, 2.0)
        app.idle(session)
        time.sleep(4)
        self.assertFalse(written.exists(), "a cancelled turn ran its cell")
        slow.unlink()
        self.cells["after"] = "print('after', 6 * 7)"
        self.turn(app, session, "after")
        self.assertTrue(
            any(
                "after 42" in item.get("output", "")
                for item in inputs(self.provider.requests[-1])
            )
        )


if __name__ == "__main__":
    unittest.main()
