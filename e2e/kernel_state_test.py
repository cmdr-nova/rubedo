"""A kernel restored after a daemon upgrade gets back its source and state.

What a snapshot keeps and restores is the kernel's own and is checked in a
kernel with no daemon (test/harness/kernel_snapshot_test.py). These need
the daemon: the release that writes the snapshot, the restore across
interpreter minors, and the resting checkpoint.

Saved state is written when an idle kernel is released and read when the next
turn opens a new one, so these scenarios run through the real daemon: the
restore path lives in the kernel and the notice in the daemon.
"""

import hashlib
import os
import pickle
import signal
import sqlite3
import subprocess
import sys
import unittest
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    alive,
    before_note,
    exclusive,
    latest_user,
    python,
    text,
    turn_notes,
    wait_until,
)

IDLE_SECONDS = 1


# exclusive: requires the daemon-wide idle-kernel timing knob
@exclusive
class KernelStateTests(unittest.TestCase):
    def setUp(self) -> None:
        self.cells: dict[str, str] = {}

        def script(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("role") == "user":
                prompt = before_note(latest_user(request))
                if prompt in self.cells:
                    return python(self.cells[prompt])
            return text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(
            self.provider,
            protocol="responses",
            # A budget of 0 keeps the daemon pressed, whose release drops the
            # values too big to save; unpressed, the kernel would be kept.
            prepare=lambda app: app.env.update(
                ALBEDO_IDLE_SECONDS=str(IDLE_SECONDS), ALBEDO_KERNEL_BUDGET_MB="0"
            ),
        )
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def state(self, session: str) -> Path:
        return self.app.home / "kernels" / f"{session}.state"

    def turn(self, session: str, prompt: str) -> None:
        self.app.prompt(session, prompt).close()
        self.app.idle(session)

    def released(self, session: str) -> None:
        """Wait for the pressed sweep to stop the session's kernel."""
        with sqlite3.connect(self.app.home / "albedo.sqlite") as database:
            row = database.execute(
                "SELECT pid FROM kernel_links WHERE session=?", (session,)
            ).fetchone()
        # No row: the release already forgot the kernel.
        if row:
            wait_until(lambda: not alive(row[0]), 15, "the kernel was not released")
        self.assertTrue(self.state(session).exists())

    def outputs(self) -> str:
        return "".join(
            item.get("output", "")
            for item in self.provider.requests[-1]["request"]["input"]
        )

    @exclusive
    def test_upgrade_recovers_source_and_preserves_the_original_after_checkpoint(
        self,
    ) -> None:
        self.cells.update(
            {
                "seed": (
                    "answer = 41\n"
                    "double = lambda x: x * 2\n"
                    "def increment(x):\n    return x + 1"
                ),
                "same minor": "print('SAME', double(21))",
                "recover": (
                    "import sys\n"
                    "print('RECOVER', sys.implementation.cache_tag, increment(answer), "
                    "'double' in globals())\n"
                    "new_answer = answer + 1"
                ),
                "next turn": "print('ALIVE', new_answer)",
            }
        )
        sessions = [self.app.session(), self.app.session()]
        for session in sessions:
            self.turn(session, "seed")
            self.released(session)
        self.turn(sessions[0], "same minor")
        self.assertIn("SAME 42", self.outputs())
        self.released(sessions[0])

        # Point the replacement daemon at a second Python to run this same
        # scenario across actual minors. Single-interpreter CI can still
        # exercise the stored-format boundary by changing the writer tag.
        replacement = os.environ.get("ALBEDO_TEST_UPGRADE_PYTHON")
        reader = replacement or os.environ.get("ALBEDO_KERNEL_PYTHON", sys.executable)
        tag = subprocess.check_output(
            [reader, "-c", "import sys; print(sys.implementation.cache_tag)"], text=True
        ).strip()
        originals: dict[str, bytes] = {}

        def upgrade(app: Albedo) -> None:
            app.env["ALBEDO_KERNEL_PYTHON"] = reader
            app.env["ALBEDO_IDLE_SECONDS"] = "600"
            app.env["ALBEDO_KERNEL_BUDGET_MB"] = "1024"
            for i, session in enumerate(sessions):
                path = self.state(session)
                original = path.read_bytes()
                saved = pickle.loads(original)
                if replacement:
                    self.assertNotEqual(saved["writer_python"], tag)
                if i == 1:
                    del saved["writer_python"]
                    original = pickle.dumps(saved)
                elif not replacement:
                    saved["writer_python"] = "cpython-310"
                    original = pickle.dumps(saved)
                path.write_bytes(original)
                originals[session] = original

        self.app.restart(prepare=upgrade)
        for session in sessions:
            with self.subTest(session=session):
                self.turn(session, "recover")
                self.assertIn(f"RECOVER {tag} 42 False", self.outputs())
                notes = turn_notes(self.provider.requests[-1]["request"])
                self.assertIn("double", " ".join(notes))
                path = self.state(session)
                original = originals[session]
                wait_until(
                    lambda path=path, original=original: path.read_bytes() != original,
                    15,
                    "resting kernel never checkpointed its recovered state",
                )
                checkpoint = pickle.loads(path.read_bytes())
                self.assertEqual(checkpoint["writer_python"], tag)
                self.assertIn("new_answer", checkpoint["names"])
                self.assertNotIn("double", checkpoint["names"])
                digest = hashlib.sha256(original).hexdigest()
                backup = path.with_name(path.name + ".originals") / f"{digest}.state"
                self.assertEqual(backup.read_bytes(), original)
                self.turn(session, "next turn")
                self.assertIn("ALIVE 42", self.outputs())


@exclusive
class KernelCheckpointTests(unittest.TestCase):
    def test_resting_kernel_checkpoints_state_before_release(self) -> None:
        def script(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("role") == "user":
                prompt = before_note(latest_user(request))
                if prompt == "remember":
                    return python("answer = 42")
                if prompt == "recall":
                    return python("print('GOT', answer)")
            return text("ok")

        provider = Provider(script)
        self.addCleanup(provider.close)
        with Albedo(
            provider,
            protocol="responses",
            prepare=lambda app: app.env.update(
                ALBEDO_IDLE_SECONDS="600", ALBEDO_KERNEL_BUDGET_MB="1024"
            ),
        ) as app:
            session = app.session()
            app.prompt(session, "remember").close()
            app.idle(session)
            state_file = app.home / "kernels" / f"{session}.state"
            wait_until(state_file.exists, 15, "resting kernel never checkpointed state")
            with sqlite3.connect(app.home / "albedo.sqlite") as database:
                row = database.execute(
                    "SELECT pid FROM kernel_links WHERE session=?", (session,)
                ).fetchone()
            self.assertIsNotNone(row)
            self.assertTrue(alive(row[0]))
            os.kill(row[0], signal.SIGKILL)
            wait_until(lambda: not alive(row[0]), 10, "kernel did not die")
            app.prompt(session, "recall").close()
            app.idle(session)
            output = "".join(
                item.get("output", "")
                for item in provider.requests[-1]["request"]["input"]
            )
            self.assertIn("GOT 42", output)

    def test_cell_starting_during_resting_checkpoint_parks_instead_of_failing_busy(
        self,
    ) -> None:
        def script(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("role") == "user":
                prompt = before_note(latest_user(request))
                if prompt == "define slow":
                    return python(
                        "class SlowState:\n"
                        "    def __getstate__(self):\n"
                        "        import pathlib, time\n"
                        "        pathlib.Path('snap_started').write_text('1')\n"
                        "        time.sleep(2.0)\n"
                        "        return {}\n"
                        "slow = SlowState()\n"
                    )
                if prompt == "run while saving":
                    return python("print('CELL_RAN_OK')")
            return text("ok")

        provider = Provider(script)
        self.addCleanup(provider.close)
        with Albedo(
            provider,
            protocol="responses",
            prepare=lambda app: app.env.update(
                ALBEDO_IDLE_SECONDS="600", ALBEDO_KERNEL_BUDGET_MB="1024"
            ),
        ) as app:
            session = app.session()
            app.prompt(session, "define slow").close()
            app.idle(session)
            wait_until(
                (app.workspace / "snap_started").exists,
                15,
                "resting checkpoint never started",
            )
            app.prompt(session, "run while saving").close()
            app.idle(session)
            output = "".join(
                item.get("output", "")
                for item in provider.requests[-1]["request"]["input"]
            )
            self.assertIn("CELL_RAN_OK", output)
            self.assertNotIn("already executing a cell", output)
