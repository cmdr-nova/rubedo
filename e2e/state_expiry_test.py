"""Saved Python state expires with its idle session, and only then.

Expiry deletes files the daemon cannot recreate, so the bugs worth catching are
the ones that delete too much (a live kernel's file) or nothing at all (a type
mismatch once made the sweep a no-op), and only the real daemon exercises both.
"""

import os
from pathlib import Path
import shutil
import tempfile
import time
import unittest

from harness import is_note, latest_user, prompt_text, turn_notes, wait_until
from harness import Albedo, Provider, exclusive, python, text

IDLE_SECONDS = 1
EXPIRY_SECONDS = 3
LOST = "<system-notice>The python kernel got reset and all variables are lost</system-notice>"


# exclusive: changes daemon idle/expiry sweep timing and tests startup cleanup
@exclusive
class StateExpiryTests(unittest.TestCase):
    def setUp(self):
        def script(request):
            last = request["input"][-1]
            if last.get("role") == "user" and not is_note(last):
                prompt = prompt_text(request)
                if prompt.startswith("remember"):
                    return python("answer = 7")
                if prompt.startswith("pin"):
                    return python("job = run('sleep', '25')\nanswer = 8")
                if prompt.startswith("recall"):
                    return python("answer")
            return text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        # Kernels boot slower than the retention, as on a busy machine: a
        # session's next turn then boots while its saved state is expired.
        slow = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, slow)
        python3 = slow / "python3"
        python3.write_text(
            f'#!/bin/sh\nsleep {EXPIRY_SECONDS}\nexec {shutil.which("python3")} "$@"\n'
        )
        python3.chmod(0o755)
        self.app = Albedo(
            self.provider,
            protocol="responses",
            prepare=lambda app: app.env.update(
                ALBEDO_TEST_TIME_SCALE="100",
                ALBEDO_IDLE_SECONDS=str(IDLE_SECONDS),
                ALBEDO_STATE_EXPIRY_SECONDS=str(EXPIRY_SECONDS),
                ALBEDO_KERNEL_PYTHON=str(python3),
                PATH=f"{slow}{os.pathsep}{app.env['PATH']}",
            ),
        )
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def state(self, session):
        return self.app.home / "kernels" / f"{session}.state"

    def turn(self, session, prompt):
        self.app.prompt(session, prompt).close()
        self.app.idle(session)
        return latest_user(self.provider.requests[-1]["request"])

    @exclusive
    def test_an_idle_session_loses_its_state_and_a_live_kernel_keeps_it(self):
        idle, live = self.app.session(), self.app.session()
        # A saved state lasts from its idle save to its expiry, a few wall
        # seconds, so each session is checked straight after its own turn:
        # the other session's turn (a kernel boot) may outlast that window.
        self.turn(live, "remember this")
        wait_until(
            lambda: self.state(live).exists(), 15, "an idle kernel was never saved"
        )
        # a background job pins this session's kernel, so it is not idle
        self.turn(live, "pin this")
        self.turn(idle, "remember this")
        wait_until(
            lambda: self.state(idle).exists(), 15, "an idle kernel was never saved"
        )
        wait_until(
            lambda: not self.state(idle).exists(), 30, "an idle session kept its state"
        )
        self.assertTrue(self.state(live).exists(), "a live kernel lost its state")
        self.turn(idle, "recall it")
        self.assertEqual(turn_notes(self.provider.requests[-1]["request"]), [LOST])

    def test_old_orphan_state_goes_at_startup_and_a_young_one_stays(self):
        kernels = self.app.home / "kernels"
        kernels.mkdir(exist_ok=True)
        old, young = kernels / "orphan-old.state", kernels / "orphan-young.state"
        for path in (old, young):
            path.write_bytes(b"x")
        kept = Path(f"{young}.originals")
        with_primary = Path(f"{old}.originals")
        archive_only = kernels / "retired-swap.state.originals"
        for folder in (kept, with_primary, archive_only):
            folder.mkdir()
            (folder / "original.state").write_bytes(b"original")
        two_days_ago = time.time() - 2 * 86400
        os.utime(archive_only, (two_days_ago, two_days_ago))
        os.utime(old, (two_days_ago, two_days_ago))
        self.app.restart()
        self.assertFalse(old.exists(), "an old orphan survived startup")
        self.assertTrue(young.exists(), "a young orphan was deleted")
        self.assertTrue((kept / "original.state").exists())
        self.assertFalse(with_primary.exists())
        self.assertFalse(archive_only.exists())


# exclusive: changes daemon retention/idle timing and restarts the daemon
@exclusive
class StateRetentionTests(unittest.TestCase):
    def setUp(self):
        self.provider = Provider(
            lambda request: (
                python("answer = 7")
                if request["input"][-1].get("role") == "user"
                else text("ok")
            )
        )
        self.addCleanup(self.provider.close)
        self.app = Albedo(
            self.provider,
            protocol="responses",
            prepare=lambda app: app.env.update(
                ALBEDO_TEST_TIME_SCALE="100",
                ALBEDO_IDLE_SECONDS=str(IDLE_SECONDS),
                ALBEDO_STATE_EXPIRY_SECONDS=str(10 * 86400),
                # Image and state expiry share the shorter retention cadence.
                ALBEDO_IMAGE_RETENTION_SECONDS="1",
            ),
        )
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def test_saved_pastes_older_than_the_retention_are_deleted(self):
        folder = self.app.home / "pastes" / "some-session"
        folder.mkdir(parents=True)
        old, young = folder / "old-1.md", folder / "young-1.md"
        for path in (old, young):
            path.write_text("pasted")
        eleven_days_ago = time.time() - 11 * 86400
        os.utime(old, (eleven_days_ago, eleven_days_ago))
        self.app.restart()
        wait_until(lambda: not old.exists(), 15, "an expired paste was kept")
        self.assertTrue(young.exists(), "a paste inside its retention was deleted")

    def test_a_session_inside_its_retention_keeps_an_old_file(self):
        session = self.app.session()
        self.app.prompt(session, "remember this").close()
        self.app.idle(session)
        state = self.app.home / "kernels" / f"{session}.state"
        wait_until(state.exists, 15, "the idle kernel was never saved")
        two_days_ago = time.time() - 2 * 86400
        os.utime(state, (two_days_ago, two_days_ago))
        self.app.restart()
        # Create the expired control after startup so only a periodic sweep
        # can remove it. The sweep logs its reclaim count once it has walked
        # every state file, so the retained file has been judged by then.
        log = self.app.home / "daemon.log"
        offset = log.stat().st_size
        expired = state.with_name("expired-control.state")
        expired.write_bytes(b"expired orphan")
        os.utime(expired, (two_days_ago, two_days_ago))

        def reclaimed():
            with log.open("rb") as stream:
                stream.seek(offset)
                return b"python state expiry: reclaimed" in stream.read()

        wait_until(reclaimed, 15, "the expiry sweep never ran")
        self.assertFalse(expired.exists(), "the expired control survived the sweep")
        self.assertTrue(state.exists(), "a session inside its retention lost its state")
