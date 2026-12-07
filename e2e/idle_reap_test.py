"""Idle kernel reaping persists Python state, and only a restore that lost
something is told to the model or shown on the stream."""

import sqlite3
import subprocess
import tempfile
import time
import unittest
from pathlib import Path
from typing import Any

from harness import (
    ROOT,
    Albedo,
    Provider,
    Reply,
    alive,
    exclusive,
    latest_user,
    python,
    text,
)
from inspect_support import Inspection


def notes_for(app: Albedo, session: str, cursor: dict[str, Any]) -> list[str]:
    return [
        event["data"]["text"]
        for event in app.stream_page(session, cursor)["events"]
        if event.get("type") == "note"
    ]


# Short enough that the test waits seconds, long enough to outlast a turn.
IDLE_SECONDS = 2


def kernels(home: Path) -> list[int]:
    """Pids of the kernels whose run directory is under this daemon's home."""
    listing = subprocess.run(
        ["ps", "-axo", "pid=,command="], capture_output=True, text=True, check=True
    ).stdout
    return [
        int(line.split(None, 1)[0])
        for line in listing.splitlines()
        if "albedo_kernel.py" in line and f"{home}/run/" in line
    ]


def identity(path: Path) -> tuple[int, int]:
    stat = path.stat()
    return stat.st_mtime_ns, stat.st_size


def write_bytes(pid: int) -> int | None:
    """Bytes the process sent to storage, where Linux counts them; else None."""
    try:
        io = Path(f"/proc/{pid}/io").read_text()
    except OSError:
        return None
    return next(
        int(line.split()[1])
        for line in io.splitlines()
        if line.startswith("write_bytes")
    )


# exclusive: changes the daemon idle timeout and counts all its kernels
@exclusive
class IdleReapTests(unittest.TestCase):
    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        modules = directory.name
        (Path(modules) / "reap_helper.py").write_text("VALUE = 'helper'\n")

        def script(request: dict[str, Any]) -> Reply:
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

    def turn(self, session: str, prompt: str) -> None:
        self.app.prompt(session, prompt).close()
        self.app.idle(session)

    def test_idle_kernel_restores_path_imports_modules_and_job_handles(self) -> None:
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
    def test_reattached_kernel_without_a_loaded_session_is_released(self) -> None:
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

    def kernel_of(self, session: str) -> int:
        """The pid of the kernel the session's last turn ran its cell in. The
        link is written before the kernel boots and is kept while the kernel
        lives, so a missing one means the cell never reached a kernel or the
        kernel ended; the turn's tool output says which."""
        with sqlite3.connect(self.app.home / "albedo.sqlite") as database:
            row = database.execute(
                "SELECT pid FROM kernel_links WHERE session=?", (session,)
            ).fetchone()
        outputs = [
            item["output"]
            for item in self.provider.requests[-1]["request"]["input"]
            if "output" in item
        ]
        self.assertIsNotNone(row, f"no kernel link after the turn: {outputs}")
        return row[0]

    def first_save(self, session: str) -> tuple[Path, tuple[int, int]]:
        """The state file once a release has written it, with its identity."""
        saved = self.app.home / "kernels" / f"{session}.state"
        deadline = time.monotonic() + IDLE_SECONDS * 5
        while time.monotonic() < deadline and not saved.exists():
            time.sleep(0.1)
        self.assertTrue(saved.exists(), "the idle kernel was never saved")
        time.sleep(0.5)  # past the rename, so the identity below is final
        return saved, identity(saved)

    def assert_idle_and_kept(
        self, kernel: int, saved: Path, before: tuple[int, int]
    ) -> None:
        """Several sweeps pass a kept kernel without stopping it or writing."""
        written = write_bytes(kernel)
        time.sleep(IDLE_SECONDS * 2)
        self.assertTrue(alive(kernel), "a kernel with an unsaved value was stopped")
        self.assertEqual(identity(saved), before, "an idle kept kernel saved again")
        self.assertEqual(write_bytes(kernel), written, "an idle kept kernel wrote")

    def assert_advanced(self, count: int) -> None:
        inputs = self.provider.requests[-1]["request"]["input"]
        self.assertTrue(
            any(f"advanced {count} 42" in item.get("output", "") for item in inputs),
            inputs,
        )

    def test_idle_sweep_keeps_a_loaded_kernel_holding_an_unsaved_value(self) -> None:
        session = self.app.session()
        self.turn(session, "keep a generator")
        kernel = self.kernel_of(session)
        saved, before = self.first_save(session)
        # Past the idle limit, the sweep's own release keeps it too.
        self.assert_idle_and_kept(kernel, saved, before)
        self.turn(session, "advance the generator")
        self.assert_advanced(0)

    def keep_a_generator_then_crash(self, idle_ms: int = 0) -> tuple[str, int]:
        """A kernel holding a generator, reattached by a daemon that never
        loads its session, whose last turn is set `idle_ms` further back."""
        app = self.app
        app.restart(
            prepare=lambda a: a.env.update(
                ALBEDO_IDLE_SECONDS="600", ALBEDO_TEST_TIME_SCALE="1"
            )
        )
        session = app.session()
        self.turn(session, "keep a generator")
        kernel = self.kernel_of(session)

        def prepare(a: Albedo) -> None:
            a.env.update(
                ALBEDO_IDLE_SECONDS=str(IDLE_SECONDS), ALBEDO_TEST_TIME_SCALE="100"
            )
            with sqlite3.connect(a.home / "albedo.sqlite") as database:
                database.execute(
                    "UPDATE sessions SET activity_at=activity_at-? WHERE id=?",
                    (idle_ms, session),
                )

        app.restart(crash=True, prepare=prepare)
        return session, kernel

    @exclusive
    def test_reattached_kernel_holding_an_unsaved_value_is_kept(self) -> None:
        session, kernel = self.keep_a_generator_then_crash()
        saved, before = self.first_save(session)
        self.assert_idle_and_kept(kernel, saved, before)
        self.turn(session, "advance the generator")
        self.assert_advanced(0)

    @exclusive
    def test_kept_kernel_outlives_a_day_and_goes_only_over_budget(self) -> None:
        session, kernel = self.keep_a_generator_then_crash()
        saved, before = self.first_save(session)
        self.assertTrue(alive(kernel), "the kernel was not kept at first")
        # Scaled by 100, a day is 864 s of idling: age alone loses nothing.
        with sqlite3.connect(self.app.home / "albedo.sqlite") as database:
            database.execute(
                "UPDATE sessions SET activity_at=activity_at-? WHERE id=?",
                (86_400_000 // 100, session),
            )
        self.assert_idle_and_kept(kernel, saved, before)

        def over_budget(a: Albedo) -> None:
            a.env.update(
                ALBEDO_KERNEL_BUDGET_MB="0",
                ALBEDO_IDLE_SECONDS=str(IDLE_SECONDS),
                ALBEDO_TEST_TIME_SCALE="100",
            )

        self.app.restart(crash=True, prepare=over_budget)
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and alive(kernel):
            time.sleep(0.1)
        self.assertFalse(alive(kernel), "an over-budget pool kept a kernel")
        # Nothing ran, so the releasing save wrote nothing either.
        self.assertEqual(identity(saved), before)
        self.app.restart(prepare=lambda a: a.env.update(ALBEDO_TEST_TIME_SCALE="1"))
        cursor = self.app.stream_page(session)
        self.turn(session, "advance the generator")
        prompt = latest_user(self.provider.requests[-1]["request"])
        self.assertIn("These were not restored: pending", prompt)
        # A restore that lost something still says so on the stream.
        notes = notes_for(self.app, session, cursor)
        self.assertTrue(any("1 could not be read" in note for note in notes), notes)

    def test_blocked_sweep_admits_one_worker_and_continues_after_owner_death(
        self,
    ) -> None:
        app = self.app
        held, survivor = app.session(), app.session()
        self.turn(held, "remember held values")
        self.turn(survivor, "remember surviving values")
        probe = Inspection(app, ROOT / "e2e/albedo_maintenance_probe.erl")
        result = probe.call_json("maintenance_json", f'[<<"{held}">>]')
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
