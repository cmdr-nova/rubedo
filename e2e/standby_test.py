"""A daemon booted through a standby VM is the daemon a cold boot gives.

Catches a handover that changes the daemon (its home, storage or log) and a
CLI that takes a standby another CLI already took. Only the real CLI, standby
and daemon together show these. A standby of another build, or one started
with other VM flags, is refused on both sides by tier-1 tests: the CLI's
record selection in cli/internal/localdaemon/homelock_unix_test.go and the
standby's checks in
apps/albedo/test/albedo/lifecycle/standby_environment_test.gleam.
"""

import contextlib
import json
import os
import shutil
import signal
import tempfile
import threading
import unittest
from collections.abc import Collection
from pathlib import Path
from typing import Any

import harness
from harness import Albedo, Provider, alive, text, wait_until


def snapshot() -> Path:
    assert harness._executable is not None, "the runner snapshots the daemon first"
    return Path(harness._executable).parent


def snapshot_digest() -> str:
    return (snapshot() / "albedo" / ".build-digest-v2").read_text().strip()


class Standbys:
    """A private standby directory, so no other test takes this test's standby."""

    def __init__(self, test: unittest.TestCase) -> None:
        self.test = test
        self.dir = Path(tempfile.mkdtemp(prefix="sb-", dir="/tmp"))
        test.addCleanup(self.stop)

    def daemon(self, name: str, **env: str) -> harness.Daemon:
        daemon = harness.Daemon(name)
        daemon.env["ALBEDO_STANDBY_DIR"] = str(self.dir)
        daemon.env.update(env)
        self.test.addCleanup(daemon.shutdown)
        return daemon

    def records(self) -> list[dict[str, Any]]:
        records = []
        for path in self.dir.glob("*.json"):
            with contextlib.suppress(OSError, ValueError):
                records.append(json.loads(path.read_text()))
        return records

    def ready(self, other_than: Collection[int] = ()) -> dict[str, Any]:
        """The live standby of a build once its socket is up."""
        digest = snapshot_digest()
        found: dict[str, Any] = {}

        def listening() -> bool:
            for record in self.records():
                if (
                    record["digest"] == digest
                    and record["pid"] not in other_than
                    and alive(record["pid"])
                    and os.path.exists(record["socket"])
                ):
                    found.update(record)
                    return True
            return False

        wait_until(listening, 30, "no standby came up")
        return found

    def stop(self) -> None:
        for record in self.records():
            with contextlib.suppress(ProcessLookupError):
                os.kill(record["pid"], signal.SIGKILL)
        shutil.rmtree(self.dir, ignore_errors=True)


def pid(daemon: harness.Daemon) -> int:
    return json.loads((daemon.home / "daemon.json").read_text())["pid"]


class StandbyTests(unittest.TestCase):
    def setUp(self) -> None:
        self.standbys = Standbys(self)

    def test_a_boot_through_a_standby_keeps_its_sessions_like_a_cold_one(self) -> None:
        first = self.standbys.daemon("first")
        first.boot()
        standby = self.standbys.ready()
        second = self.standbys.daemon("second")
        second.boot()
        self.assertEqual(pid(second), standby["pid"])
        self.assertFalse(os.path.exists(standby["socket"]))
        record = json.loads((second.home / "daemon.json").read_text())
        self.assertEqual(record["digest"], snapshot_digest())
        # The CLI left the next launch a standby of its own, and of two
        # launches racing for it exactly one takes it.
        left = self.standbys.ready(other_than={standby["pid"]})
        racers = [self.standbys.daemon(f"racer-{n}") for n in range(2)]
        failures: list[BaseException] = []

        def boot(daemon: harness.Daemon) -> None:
            try:
                daemon.boot()
            except BaseException as error:  # noqa: BLE001
                failures.append(error)

        threads = [threading.Thread(target=boot, args=(daemon,)) for daemon in racers]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(failures, [])
        pids = [pid(daemon) for daemon in racers]
        self.assertEqual(pids.count(left["pid"]), 1, pids)
        self.assertEqual(len(set(pids)), 2, pids)

        provider = Provider(lambda _: text("from the handed-over daemon"))
        try:
            with harness.on_daemon(second), Albedo(provider) as app:
                session = app.session()
                app.prompt(session, "hello").close()
                app.idle(session)
                self.assertTrue(provider.requests)
                second.restart()
                self.assertIn(
                    "from the handed-over daemon", json.dumps(app.history(session))
                )
        finally:
            provider.close()
        self.assertTrue((second.home / "albedo.sqlite").exists())
        log = (second.home / "daemon.log").read_bytes()
        self.assertTrue(log)
        self.assertNotIn(b"\0", log)


if __name__ == "__main__":
    unittest.main()
