"""Catch orphaned cleanup workers with deterministic gates inside unlink and VACUUM.

The real CLI and daemon E2E tests cannot pause these operations. These tests
run the production helper, replacing only the operation's scheduling with an
acknowledged gate. EOF or death must stop that one process and release its lock.
"""

import json
import os
import sqlite3
import subprocess
import sys
from collections.abc import Generator
from contextlib import closing, contextmanager
from pathlib import Path
from typing import Any

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from storage_helper_support import maintenance_command

OWNER = """
import json, signal, subprocess, sys
helper = subprocess.Popen(sys.argv[1:],
    stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
helper.stdin.write(json.dumps({'paths': []}) + '\\n')
helper.stdin.flush()
assert json.loads(helper.stdout.readline()) == {'ready': True}
print(helper.pid, flush=True)
signal.pause()
"""


def assert_released(home: Path) -> None:
    with closing(sqlite3.connect(home / "daemon.lock", timeout=0)) as db:
        db.execute("BEGIN EXCLUSIVE")


def assert_owned(home: Path) -> None:
    with closing(sqlite3.connect(home / "daemon.lock", timeout=0)) as db:
        with pytest.raises(sqlite3.OperationalError) as refused:
            db.execute("BEGIN EXCLUSIVE")
        assert refused.value.sqlite_errorcode in (
            sqlite3.SQLITE_BUSY,
            sqlite3.SQLITE_LOCKED,
        )


def close_process(process: subprocess.Popen[Any]) -> None:
    if process.poll() is None:
        process.kill()
    process.wait(timeout=10)
    for pipe in (process.stdin, process.stdout, process.stderr):
        if pipe and not pipe.closed:
            pipe.close()


@contextmanager
def started(command: list[str], **options: Any) -> Generator[subprocess.Popen[str]]:
    """A process that is killed and reaped when the block ends."""
    process = subprocess.Popen(command, text=True, **options)  # noqa: S603
    try:
        yield process
    finally:
        close_process(process)


@pytest.mark.parametrize("death", ["helper killed", "owner EOF"])
@pytest.mark.parametrize("operation", ["delete", "vacuum"])
def test_death_or_eof_during_delete_and_vacuum_releases_ownership(
    operation: str, death: str, tmp_path: Path
) -> None:
    home = tmp_path
    candidate = home / "candidate"
    candidate.write_bytes(b"approved")
    with closing(sqlite3.connect(home / "albedo.sqlite")) as db, db:
        db.execute("CREATE TABLE reclaim(data BLOB)")
        db.execute("INSERT INTO reclaim VALUES(zeroblob(262144))")
        db.execute("DELETE FROM reclaim")
    before = (home / "albedo.sqlite").read_bytes()
    with started(
        maintenance_command(home, operation=operation),
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    ) as worker:
        assert worker.stdin is not None and worker.stdout is not None
        worker.stdin.write(json.dumps({"paths": [str(candidate)]}) + "\n")
        worker.stdin.flush()
        line = worker.stdout.readline()
        if not line:
            pytest.fail(worker.stderr.read() if worker.stderr is not None else "")
        assert json.loads(line) == {"ready": True}
        worker.stdin.write(
            json.dumps(
                {
                    "apply": True,
                    "vacuum": operation == "vacuum",
                    "before": len(before),
                    "free_pages": 1,
                }
            )
            + "\n"
        )
        worker.stdin.flush()
        line = worker.stdout.readline()
        if not line:
            pytest.fail(worker.stderr.read() if worker.stderr is not None else "")
        assert json.loads(line) == {"working": operation}
        assert_owned(home)
        if death == "helper killed":
            worker.kill()
        else:
            worker.stdin.close()
        assert worker.wait(timeout=10) != 0
        assert_released(home)
        if operation == "delete":
            assert candidate.read_bytes() == b"approved"
        else:
            assert not candidate.exists()
            assert (home / "albedo.sqlite").read_bytes() == before


@pytest.mark.skipif(not hasattr(os, "pidfd_open"), reason="requires Linux pidfds")
def test_owner_killed_before_authorization_releases_helper(tmp_path: Path) -> None:
    import select

    home = tmp_path
    with started(
        [sys.executable, "-c", OWNER, *maintenance_command(home)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    ) as owner:
        assert owner.stdout is not None
        helper_pid = int(owner.stdout.readline())
        descriptor = os.pidfd_open(helper_pid)
        try:
            owner.kill()
            owner.wait(timeout=10)
            readable, _, _ = select.select([descriptor], [], [], 10)
            assert readable == [descriptor], "helper survived its owner"
            assert_released(home)
        finally:
            os.close(descriptor)
