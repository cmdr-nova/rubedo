"""A live job pins its kernel through the idle sweep, and a job that ends after
a daemon restart still wakes its idle, unloaded session.

Where a job notice is delivered (steered into a running turn, or a turn of its
own) is checked in process by apps/albedo/test/albedo/session/queue_test.gleam
and input_cancellation_test.gleam; the kernel's side of a wake by
test/harness/job_wake_test.py."""

import json
import os
import unittest
from collections.abc import Callable
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    exclusive,
    latest_user,
    python,
    release_fifo,
    text,
    wait_until,
)

# A daemon under this limit sweeps every half second, so the detached job
# below outlives several sweeps.
IDLE_SECONDS = 2


def wait_for(predicate: Callable[[], Any], timeout: float = 40) -> Any:
    return wait_until(predicate, timeout, "background job did not wake session")


# exclusive: changes daemon idle sweep timing and restarts the daemon
@exclusive
class JobWakeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.job_gate: Path | None = None

        def script(request: dict[str, Any]) -> Reply:
            last = request["messages"][-1]
            user = latest_user(request)
            if last.get("role") == "user" and "start a slow job" in user:
                seconds = IDLE_SECONDS * 2.5 if "detached" in user else 1.2
                program = (
                    f"open({str(self.job_gate)!r}, 'rb').read(1); print('wake-done')"
                    if self.job_gate is not None
                    else f"import time; time.sleep({seconds}); print('wake-done')"
                )
                code = (
                    f"import sys\njob = run(sys.executable, '-c', {program!r})\njob.id"
                )
                return python(code)
            return text("finished")

        def prepare(app: Albedo) -> None:
            app.env["ALBEDO_IDLE_SECONDS"] = str(IDLE_SECONDS)

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def users(self) -> list[str]:
        return [latest_user(record["request"]) for record in self.provider.requests]

    def wake_requests(self) -> list[str]:
        return [user for user in self.users() if "background job finished" in user]

    def recent_jobs(self, session: str) -> list[dict[str, Any]]:
        path = f"/extensions/run/sessions/{session}/jobs/recent"
        return json.loads(self.app.api(path).read())["items"]

    def test_live_job_survives_idle_kernel_sweep_and_restart(self) -> None:
        session = self.app.session()
        self.app.prompt(session, "start a slow job, detached").close()
        self.app.idle(session)
        self.assertEqual(len(self.users()), 2)
        # No daemon contact while detached: a live job must pin its kernel.
        wait_for(lambda: len(self.users()) >= 3)
        self.app.idle(session)
        self.assertEqual(len(self.users()), 3)
        self.assertIn("background job finished", self.users()[2])

        # A job that ends after a restart still wakes its session: the restart
        # leaves the session idle and unloaded, and only its kernel comes back.
        restart_gate = self.app.workspace / "job-release-restart"
        self.job_gate = restart_gate
        os.mkfifo(restart_gate)
        self.app.prompt(session, "start a slow job").close()
        self.app.idle(session)
        job = next(
            item["id"]
            for item in self.recent_jobs(session)
            if item["state"] == "running"
        )
        self.app.restart()
        wait_for(lambda: release_fifo(restart_gate))
        wait_for(lambda: len(self.wake_requests()) >= 2)
        self.app.idle(session)
        self.assertIn(job, self.wake_requests()[-1])
