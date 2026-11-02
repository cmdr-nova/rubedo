"""Idle kernel reaping persists Python state and explains restoration to the model."""

import sqlite3
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from harness import alive, latest_user
from harness import Albedo, Provider, exclusive, python, text
from stream_support import StreamProbe


def notes_for(app, session, cursor):
    return [
        event["data"]["text"]
        for event in app.stream_page(session, cursor)["events"]
        if event.get("type") == "note"
    ]


# Short enough that the test waits seconds, long enough to outlast a turn.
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


# exclusive: changes the daemon idle timeout and counts all its kernels
@exclusive
class IdleReapTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        modules = directory.name
        (Path(modules) / "reap_helper.py").write_text("VALUE = 'helper'\n")

        def script(request):
            if request["input"][-1].get("role") == "user":
                prompt = latest_user(request)
                if prompt.startswith("remember handles"):
                    return python(
                        "import sys, json\n"
                        f"sys.path.insert(0, {modules!r})\n"
                        "import reap_helper\n"
                        "codec = json\n"
                        "done = run('true')\n"
                        "await done"
                    )
                if prompt.startswith("recall handles"):
                    return python(
                        "print('handles', reap_helper.VALUE, codec.dumps([1]), "
                        "done.exit_code, done.command, type(done).__name__)"
                    )
                if prompt.startswith("keep a generator"):
                    return python("pending = (i for i in range(3))\nplain = 42")
                if prompt.startswith("advance the generator"):
                    return python("print('advanced', next(pending), plain)")
                if prompt.startswith("remember"):
                    return python("answer = 7\nrows = [1, 2, 3]")
                if prompt.startswith("recall"):
                    return python("print('recalled', answer, rows)")
            return text("ok")

        provider = Provider(script)
        self.addCleanup(provider.close)
        self.provider = provider
        self.app = Albedo(
            provider,
            protocol="responses",
            prepare=lambda app: app.env.update(
                ALBEDO_TEST_TIME_SCALE="100",
                ALBEDO_IDLE_SECONDS=str(IDLE_SECONDS),
                ALBEDO_INSPECT="1",
            ),
        )
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def turn(self, session, prompt):
        self.app.prompt(session, prompt).close()
        self.app.idle(session)

    @exclusive
    def test_idle_kernel_reaps_and_restores_variables_with_notices(self):
        app = self.app
        existing = set(kernels(app.home))
        session = app.session()
        cursor = app.stream_page(session)
        self.assertEqual(
            set(kernels(app.home)) - existing,
            set(),
            "session must not eagerly open a kernel",
        )
        # The scaled idle window may release the cell's kernel as the turn ends;
        # the notes below show it held the variables.
        self.turn(session, "remember this")
        deadline = time.monotonic() + IDLE_SECONDS * 4
        while time.monotonic() < deadline and set(kernels(app.home)) - existing:
            time.sleep(0.1)
        self.assertEqual(
            set(kernels(app.home)) - existing, set(), "idle kernel outlived its limit"
        )
        notes = notes_for(app, session, cursor)
        self.assertIn("released", notes[-1])
        self.assertIn("2 variables saved to disk", notes[-1])
        self.assertTrue((app.home / "kernels" / f"{session}.state").exists())

        self.turn(session, "recall them")
        prompt = latest_user(self.provider.requests[-1]["request"])
        # A restore that lost nothing tells the model nothing.
        self.assertEqual(prompt, "recall them")
        self.assertTrue(
            any(
                "recalled 7 [1, 2, 3]" in item.get("output", "")
                for item in self.provider.requests[-1]["request"]["input"]
            )
        )
        notes = notes_for(app, session, cursor)
        self.assertTrue(
            any("restored 2 variables from disk" in note for note in notes), notes
        )

    def test_idle_kernel_restores_path_imports_modules_and_job_handles(self):
        app = self.app
        existing = set(kernels(app.home))
        session = app.session()
        self.turn(session, "remember handles")
        deadline = time.monotonic() + IDLE_SECONDS * 4
        while time.monotonic() < deadline and set(kernels(app.home)) - existing:
            time.sleep(0.1)
        self.assertEqual(set(kernels(app.home)) - existing, set())
        self.turn(session, "recall handles")
        prompt = latest_user(self.provider.requests[-1]["request"])
        self.assertNotIn("not restored", prompt)
        outputs = [
            item.get("output", "")
            for item in self.provider.requests[-1]["request"]["input"]
        ]
        self.assertTrue(
            any("handles helper [1] 0 true Job" in output for output in outputs),
            outputs,
        )

    @exclusive
    def test_reattached_kernel_without_a_loaded_session_is_released(self):
        app = self.app
        # Unscaled, so the session keeps its kernel until the crash below.
        app.restart(
            prepare=lambda a: a.env.update(
                ALBEDO_IDLE_SECONDS="600", ALBEDO_TEST_TIME_SCALE="1"
            )
        )
        session = app.session()
        self.turn(session, "remember this")
        with sqlite3.connect(app.home / "albedo.sqlite") as database:
            (kernel,) = database.execute(
                "SELECT pid FROM kernel_links WHERE session=?", (session,)
            ).fetchone()
        saved = app.home / "kernels" / f"{session}.state"
        self.assertFalse(saved.exists())
        # A crash leaves the kernel waiting; the next daemon reattaches it
        # without loading the session.
        app.restart(
            crash=True,
            prepare=lambda a: a.env.update(
                ALBEDO_IDLE_SECONDS=str(IDLE_SECONDS), ALBEDO_TEST_TIME_SCALE="100"
            ),
        )
        deadline = time.monotonic() + IDLE_SECONDS * 5
        while time.monotonic() < deadline and alive(kernel):
            time.sleep(0.1)
        self.assertFalse(alive(kernel), "reattached kernel outlived its limit")
        self.assertTrue(saved.exists())
        self.turn(session, "recall them")
        self.assertTrue(
            any(
                "recalled 7 [1, 2, 3]" in item.get("output", "")
                for item in self.provider.requests[-1]["request"]["input"]
            )
        )

    def test_idle_sweep_keeps_a_loaded_kernel_holding_an_unsaved_value(self):
        app = self.app
        session = app.session()
        self.turn(session, "keep a generator")
        with sqlite3.connect(app.home / "albedo.sqlite") as database:
            (kernel,) = database.execute(
                "SELECT pid FROM kernel_links WHERE session=?", (session,)
            ).fetchone()
        saved = app.home / "kernels" / f"{session}.state"
        # The resting release saves first; saves past the idle limit are the
        # sweep's, which kept the kernel only if it is still alive after them.
        deadline = time.monotonic() + IDLE_SECONDS * 5
        while time.monotonic() < deadline and not saved.exists():
            time.sleep(0.1)
        self.assertTrue(saved.exists(), "the idle kernel was never saved")
        time.sleep(IDLE_SECONDS)
        first = saved.stat().st_mtime_ns
        while time.monotonic() < deadline and saved.stat().st_mtime_ns == first:
            time.sleep(0.1)
        self.assertTrue(alive(kernel), "a kernel with an unsaved value was stopped")
        self.assertNotEqual(saved.stat().st_mtime_ns, first, "the sweep never saved")
        self.turn(session, "advance the generator")
        self.assertTrue(
            any(
                "advanced 0 42" in item.get("output", "")
                for item in self.provider.requests[-1]["request"]["input"]
            ),
            self.provider.requests[-1]["request"]["input"],
        )

    @exclusive
    def test_reattached_kernel_holding_an_unsaved_value_is_kept(self):
        app = self.app
        app.restart(
            prepare=lambda a: a.env.update(
                ALBEDO_IDLE_SECONDS="600", ALBEDO_TEST_TIME_SCALE="1"
            )
        )
        session = app.session()
        self.turn(session, "keep a generator")
        with sqlite3.connect(app.home / "albedo.sqlite") as database:
            (kernel,) = database.execute(
                "SELECT pid FROM kernel_links WHERE session=?", (session,)
            ).fetchone()
        saved = app.home / "kernels" / f"{session}.state"
        app.restart(
            crash=True,
            prepare=lambda a: a.env.update(
                ALBEDO_IDLE_SECONDS=str(IDLE_SECONDS), ALBEDO_TEST_TIME_SCALE="100"
            ),
        )
        # The sweep saves what it can; the generator cannot be pickled, so
        # stopping the kernel would lose it.
        deadline = time.monotonic() + IDLE_SECONDS * 5
        while time.monotonic() < deadline and not saved.exists():
            time.sleep(0.1)
        self.assertTrue(saved.exists(), "the idle sweep never saved the kernel")
        # A later sweep saving again shows the kernel was kept for it.
        first = saved.stat().st_mtime_ns
        deadline = time.monotonic() + IDLE_SECONDS * 5
        while time.monotonic() < deadline and saved.stat().st_mtime_ns == first:
            time.sleep(0.1)
        self.assertTrue(alive(kernel), "a kernel with an unsaved value was stopped")
        self.assertNotEqual(saved.stat().st_mtime_ns, first, "no later sweep saved")
        self.turn(session, "advance the generator")
        self.assertTrue(
            any(
                "advanced 0 42" in item.get("output", "")
                for item in self.provider.requests[-1]["request"]["input"]
            ),
            self.provider.requests[-1]["request"]["input"],
        )

    def test_blocked_sweep_admits_one_worker_and_continues_after_owner_death(self):
        app = self.app
        held, survivor = app.session(), app.session()
        self.turn(held, "remember held values")
        self.turn(survivor, "remember surviving values")
        probe = StreamProbe(app)
        result = probe.call("maintenance_json", f'[<<"{held}">>]')
        self.assertEqual(result["admitted"], 1)
        self.assertEqual(result["outcome"], "completed")
        saved = app.home / "kernels" / f"{survivor}.state"
        deadline = time.monotonic() + IDLE_SECONDS * 4
        while not saved.exists() and time.monotonic() < deadline:
            time.sleep(0.1)
        self.assertTrue(saved.exists(), "one dead owner prevented survivor release")
        self.turn(survivor, "recall surviving values")
        self.assertTrue(
            any(
                "recalled 7 [1, 2, 3]" in item.get("output", "")
                for item in self.provider.requests[-1]["request"]["input"]
            )
        )
