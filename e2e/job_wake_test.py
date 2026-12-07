"""Unread background job results wake idle sessions once, even across idle
reaping and a daemon restart."""

import json
import os
import threading
import time
import unittest
import urllib.error
import urllib.parse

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


def wait_for(predicate, timeout=40):
    return wait_until(predicate, timeout, "background job did not wake session")


class JobWakeCase(unittest.TestCase):
    idle_seconds = None

    def setUp(self):
        self.job_gate = None
        self.holding = threading.Event()
        self.hold = threading.Event()
        self.addCleanup(self.hold.set)

        def script(request):
            last = request["messages"][-1]
            user = latest_user(request)
            if last.get("role") == "user" and "read the job while busy" in user:
                self.holding.set()
                self.hold.wait(30)
                return python("[job.tail() for job in jobs.values()]")
            if "start a job and keep working" in user:
                # The prompt's own steps: start the job, then one more cell
                # held until the job finished, then nothing left to do.
                if last.get("role") == "user":
                    program = f"open({str(self.job_gate)!r}, 'rb').read(1)"
                    return python(
                        "import sys\n"
                        f"job = run(sys.executable, '-c', {program!r})\n"
                        "job.id"
                    )
                if not self.holding.is_set():
                    self.holding.set()
                    self.hold.wait(30)
                    return python("1 + 1")
                return text("finished without the notice")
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
            if last.get("role") == "user" and "start a chatty job" in user:
                gate = str(self.job_gate)
                program = (
                    "print('first é', flush=True)\n"
                    f"open({gate!r}, 'rb').read(1)\n"
                    "print('second 漢', flush=True)"
                )
                return python(
                    f"import sys\njob = run(sys.executable, '-c', {program!r})\njob.id"
                )
            if last.get("role") == "user" and "start a noisy job" in user:
                gate = str(self.job_gate)
                program = (
                    f"print('é' * 75000, flush=True)\nopen({gate!r}, 'rb').read(1)"
                )
                return python(
                    f"import sys\njob = run(sys.executable, '-c', {program!r})\njob.id"
                )
            if last.get("role") == "user" and "await a slow job past its cell" in user:
                program = (
                    f"open({str(self.job_gate)!r}, 'rb').read(1); print('wake-done')"
                )
                code = f"import sys\nawait run(sys.executable, '-c', {program!r})"
                return Reply(
                    "python", tool_arguments={"code": code, "timeout_ms": 1500}
                )
            return text("finished")

        def prepare(app):
            if self.idle_seconds:
                app.env["ALBEDO_IDLE_SECONDS"] = str(self.idle_seconds)

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def users(self):
        return [latest_user(record["request"]) for record in self.provider.requests]

    def wake_requests(self):
        return [user for user in self.users() if "background job finished" in user]

    def job_api(self, session, tail, **query):
        path = f"/extensions/run/sessions/{session}/jobs/{tail}"
        if query:
            path += "?" + urllib.parse.urlencode(query)
        return json.loads(self.app.api(path).read())


class JobWakeTests(JobWakeCase):
    def test_an_unread_job_wakes_an_idle_session_once(self):
        # A job left running wakes its idle session once when it ends, and is
        # observed as running until then.
        session = self.start_blocked_job()
        self.check_running(session)
        [job] = self.job_api(session, "recent")["items"]
        job_id = job["id"]
        before = self.app.stream_page(session)
        gate = self.job_gate
        assert gate is not None
        wait_for(lambda: release_fifo(gate))
        wait_for(lambda: len(self.users()) >= 3)
        self.app.idle(session)
        self.assertEqual(len(self.users()), 3)
        self.check_wake(session, job_id, before)
        after = json.loads(self.app.api(f"/sessions/{session}?tail=0").read())["kernel"]
        self.assertEqual((after["live_job_count"], after["running_jobs"]), (0, []))
        self.assertEqual(self.jobs_resource(session)["items"], [])

        # An await the cell's deadline cut short leaves the job running, says
        # where to reach it, and the job still wakes the session.
        self.job_gate = self.app.workspace / "job-release-cut"
        os.mkfifo(self.job_gate)
        self.app.prompt(session, "await a slow job past its cell deadline").close()
        self.app.idle(session)
        results = [
            json.loads(part["value"])
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool_result"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        self.assertEqual(results[-1]["status"], "interrupted")
        cut = next(
            item["id"]
            for item in self.job_api(session, "recent")["items"]
            if item["state"] == "running"
        )
        self.assertIn(f"job {cut} is still running", results[-1]["output"])
        self.assertIn(f"jobs[{cut!r}]", results[-1]["output"])
        wait_for(lambda: release_fifo(self.job_gate))
        wait_for(lambda: len(self.wake_requests()) >= 2)
        self.app.idle(session)

        # A notice read before the step that would deliver it is withdrawn: it
        # neither joins the turn nor starts one of its own.
        self.job_gate = self.app.workspace / "job-release-read"
        os.mkfifo(self.job_gate)
        self.app.prompt(session, "start a slow job").close()
        self.app.idle(session)
        self.app.prompt(session, "read the job while busy").close()
        self.assertTrue(self.holding.wait(10))
        wait_for(lambda: release_fifo(self.job_gate))
        waiting = wait_for(
            lambda: [
                item for item in self.queue(session)["items"] if item["source"] == "job"
            ]
        )
        self.assertEqual(
            [(item["kind"], item["from"], item["delivery"]) for item in waiting],
            [("job", "job", "steer")],
        )
        self.hold.set()
        self.app.idle(session)
        self.assertEqual(self.queue(session)["items"], [])
        time.sleep(2.5)
        self.assertEqual(len(self.wake_requests()), 2, self.users())

    def test_a_job_finishing_mid_turn_is_reported_at_the_next_step(self):
        # The model is told of a finished job where it can still act on it.
        # Held until the turn ended, the notice reached a model that had
        # already reported, and started a turn of its own to say so.
        self.job_gate = self.app.workspace / "job-release-step"
        os.mkfifo(self.job_gate)
        session = self.app.session()
        self.app.prompt(session, "start a job and keep working").close()
        self.assertTrue(self.holding.wait(10))
        wait_for(lambda: release_fifo(self.job_gate))
        waiting = wait_for(
            lambda: [
                item for item in self.queue(session)["items"] if item["source"] == "job"
            ]
        )
        self.assertEqual(
            [(item["kind"], item["from"], item["delivery"]) for item in waiting],
            [("job", "job", "steer")],
        )
        self.hold.set()
        self.app.idle(session)
        users = self.users()
        self.assertEqual(len(users), 3, users)
        self.assertIn("background job finished", users[2])
        self.assertEqual(self.queue(session)["items"], [])
        time.sleep(2.5)
        self.assertEqual(len(self.users()), 3, self.users())

    def check_running(self, session):
        kernel = json.loads(self.app.api(f"/sessions/{session}?tail=0").read())[
            "kernel"
        ]
        self.assertEqual(kernel["live_job_count"], 1)
        running = kernel["running_jobs"]
        self.assertEqual(len(running), 1)
        self.assertIsInstance(running[0]["pid"], int)
        self.assertIn(str(self.job_gate), running[0]["command"])
        # The row says when the owner recorded the job, in wall-clock
        # milliseconds, so a client can tell fresh work from settled work.
        started = running[0]["started_at"]
        self.assertIsInstance(started, int)
        self.assertGreater(started, 0)
        self.assertLess(abs(started - time.time() * 1000), 60_000)

        resource = self.jobs_resource(session)
        self.assertEqual(resource["items"], running)
        self.assertEqual(resource["live_job_count"], 1)
        page = resource["page"]
        self.assertEqual(page["title"], "jobs")
        self.assertEqual(page["summary"], "1 background job running")
        self.assertEqual(len(page["rows"]), 1)
        self.assertIn(str(self.job_gate), page["rows"][0]["text"])
        # A row resource is a validated representation or nothing; clients
        # reject one without an etag.
        row_resource = page["rows"][0]["resource"]
        self.assertTrue(
            row_resource is None or isinstance(row_resource.get("etag"), str),
            row_resource,
        )
        stop = page["actions"][0]["operation"]
        self.assertEqual(stop["method"], "POST")
        self.assertEqual(
            stop["path_template"],
            "/extensions/run/sessions/{session_id}/jobs/{job_id}/stop",
        )
        self.assertEqual(
            stop["path"],
            {
                "session_id": {"source": "literal", "value": session},
                "job_id": {"source": "row", "pointer": "/id"},
            },
        )

    def check_wake(self, session, job_id, before):
        wake = self.users()[2]
        self.assertIn("background job finished", wake)
        self.assertIn(f"jobs[{job_id!r}].tail()", wake)
        self.assertIn(f"output.read({job_id!r})", wake)
        live = self.app.stream_page(session, before)["events"]
        notices = [
            event["data"]["entry"]
            for event in live
            if event["type"] == "message"
            and event["data"]["entry"]["kind"] == "note"
            and any(
                part["kind"] == "text" and "job finished" in part["text"]
                for part in event["data"]["entry"]["content"]
            )
        ]
        self.assertEqual(
            len(notices),
            1,
            {"live": live, "history": self.app.history(session)},
        )
        # The transcript shows the one-line display; the model's notice with the
        # handle and advice stays in the request above.
        shown = "".join(
            part["text"] for part in notices[0]["content"] if part["kind"] == "text"
        )
        self.assertTrue(shown.startswith("job finished (exit_code=0"), shown)
        self.assertNotIn("\n", shown)
        self.assertNotIn("jobs[", shown)
        durable = [
            entry
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "note"
            and any(
                part["kind"] == "text" and "job finished" in part["text"]
                for part in entry["content"]
            )
        ]
        self.assertEqual(len(durable), 1)
        self.assertEqual(durable[0]["id"], notices[0]["id"])
        self.assertEqual(durable[0]["turn_id"], notices[0]["turn_id"])
        self.assertIsNotNone(durable[0]["turn_id"])
        self.assertEqual(durable[0]["input_id"], notices[0]["input_id"])
        for entry in [notices[0], durable[0]]:
            self.assertEqual(
                [
                    part["value"]
                    for part in entry["content"]
                    if part["kind"] == "json" and part["field"] == "origin"
                ],
                ["job"],
            )

    def queue(self, session):
        return json.loads(
            self.app.api(f"/extensions/mail/sessions/{session}/queue").read()
        )

    def start_blocked_job(self, prompt="start a slow job"):
        session = self.app.session()
        self.job_gate = self.app.workspace / "job-release"
        os.mkfifo(self.job_gate)
        self.app.prompt(session, prompt).close()
        self.app.idle(session)
        self.assertEqual(len(self.users()), 2)
        return session

    def jobs_resource(self, session):
        return json.loads(
            self.app.api(f"/extensions/run/sessions/{session}/jobs").read()
        )


# exclusive: changes daemon idle sweep timing
@exclusive
class IdleSweepTests(JobWakeCase):
    idle_seconds = IDLE_SECONDS

    def test_live_job_survives_idle_kernel_sweep_and_restart(self):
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
        self.job_gate = self.app.workspace / "job-release-restart"
        os.mkfifo(self.job_gate)
        self.app.prompt(session, "start a slow job").close()
        self.app.idle(session)
        job = next(
            item["id"]
            for item in self.job_api(session, "recent")["items"]
            if item["state"] == "running"
        )
        self.app.restart()
        wait_for(lambda: release_fifo(self.job_gate))
        wait_for(lambda: len(self.wake_requests()) >= 2)
        self.app.idle(session)
        self.assertIn(job, self.wake_requests()[-1])
