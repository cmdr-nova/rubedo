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
from collections.abc import Collection
from pathlib import Path
from types import TracebackType
from typing import Any, Self

import harness
from harness import Albedo, Provider, alive, text, wait_until


def snapshot() -> Path:
    return Path(harness.snapshot_daemon()).parent


def snapshot_digest() -> str:
    return (snapshot() / "albedo" / ".build-digest-v2").read_text().strip()


class Standbys:
    """A private standby directory, so no other test takes this test's
    standby. Its daemons and standbys are stopped when its block ends."""

    def __enter__(self) -> Self:
        self.dir = Path(tempfile.mkdtemp(prefix="sb-", dir="/tmp"))
        self.stack = contextlib.ExitStack()
        self.stack.callback(self.stop)
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.stack.__exit__(exc_type, exc, tb)

    def daemon(self, name: str, **env: str) -> harness.Daemon:
        daemon = harness.Daemon(name)
        daemon.env["ALBEDO_STANDBY_DIR"] = str(self.dir)
        daemon.env.update(env)
        self.stack.callback(daemon.shutdown)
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
                    and Path(record["socket"]).exists()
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


def test_a_boot_through_a_standby_keeps_its_sessions_like_a_cold_one() -> None:
    with Standbys() as standbys:
        first = standbys.daemon("first")
        first.boot()
        standby = standbys.ready()
        second = standbys.daemon("second")
        second.boot()
        assert pid(second) == standby["pid"]
        assert not Path(standby["socket"]).exists()
        record = json.loads((second.home / "daemon.json").read_text())
        assert record["digest"] == snapshot_digest()
        # The CLI left the next launch a standby of its own, and of two
        # launches racing for it exactly one takes it.
        left = standbys.ready(other_than={standby["pid"]})
        racers = [standbys.daemon(f"racer-{n}") for n in range(2)]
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
        assert failures == []
        pids = [pid(daemon) for daemon in racers]
        assert pids.count(left["pid"]) == 1, pids
        assert len(set(pids)) == 2, pids

        reply = Provider(lambda _: text("from the handed-over daemon"))
        with reply as provider, Albedo(provider, daemon=second) as app:
            session = app.session()
            app.prompt(session, "hello").close()
            app.idle(session)
            assert provider.requests
            second.restart()
            assert "from the handed-over daemon" in json.dumps(app.history(session))
        assert (second.home / "albedo.sqlite").exists()
        log = (second.home / "daemon.log").read_bytes()
        assert log
        assert b"\0" not in log
