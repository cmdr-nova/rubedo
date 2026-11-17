"""Long cells detach without losing output, deadlines, or completion wakes."""

import json
import sqlite3
import time
import unittest

from harness import (
    Albedo,
    cell_result,
    exclusive_class,
    has_note,
    is_note,
    latest_user,
    Provider,
    python,
    Reply,
    text,
)


def wait_for(predicate, timeout=40):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if result := predicate():
            return result
        time.sleep(0.1)
    raise AssertionError("background cell did not wake session")


@exclusive_class
class CellBackgroundTests(unittest.TestCase):
    def setUp(self):
        self.results = []
        self.read_before_idle = False
        self.deadline = False
        self.synchronous = False
        self.with_job = False
        self.stop_job_on_release = False
        self.cell_title = ""
        self.cell_padding = ""
        self.cell_code = None
        self.cell_id = None

        def script(request):
            # A note the kernel's arrival left follows the cell's result.
            last = next(m for m in reversed(request["messages"]) if not is_note(m))
            user = latest_user(request)
            if last.get("role") == "tool":
                result = cell_result(last["content"])
                self.results.append(result)
                if result.get("status") == "backgrounded":
                    self.cell_id = result["cell_id"]
                return text("waiting for the background cell")
            if "background python cells finished" in user:
                return text("completion received")
            if "start cell" in user:
                code = (
                    "import asyncio\n"
                    "cell_gate = asyncio.Event()\n"
                    "cell_done = asyncio.Event()\n"
                    "print('before detach')\n"
                    "await cell_gate.wait()\n"
                    "print('after detach')\n"
                    "cell_done.set()\n"
                    "{'answer': 42}"
                )
                if self.stop_job_on_release:
                    code = code.replace(
                        "cell_done.set()", "await held.stop()\ncell_done.set()"
                    )
                if self.with_job:
                    code = "held = run('sleep', '30')\n" + code
                if self.cell_title:
                    code = f"# {self.cell_title}\n" + code
                if self.cell_padding:
                    code = code + f"\n# {self.cell_padding}"
                if self.synchronous:
                    code = "import threading\nprint('before detach')\nthreading.Event().wait(10)\nprint('after detach')"
                self.cell_code = code
                if self.deadline:
                    return Reply(
                        "python", tool_arguments={"code": code, "timeout_ms": 1800}
                    )
                return python(code)
            if "release cell" in user:
                code = "print('other cell output')\ncell_gate.set()"
                if self.read_before_idle:
                    code += f"\nawait cell_done.wait()\nprint(output.read({self.cell_id!r}))"
                return python(code)
            if "cancel itself" in user:
                return python(
                    "own = next(c['id'] for c in await cells.list() if c['status'] == 'started')\n"
                    "print(await cells.cancel(own))"
                )
            if "still alive" in user:
                return python("print('alive')")
            if "cancel cell" in user:
                return python(f"print(await cells.cancel({self.cell_id!r}))")
            if "inspect cell" in user:
                return python(
                    f"print(await cells.info({self.cell_id!r}))\nprint(output.read({self.cell_id!r}))"
                )
            return text("done")

        def prepare(app):
            app.env["ALBEDO_CELL_BACKGROUND_SECONDS"] = "0.5"
            app.env["ALBEDO_IDLE_SECONDS"] = "2"

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def prompt(self, session, message):
        self.app.prompt(session, message).close()
        self.app.idle(session)

    def wakes(self):
        return [
            record
            for record in self.provider.requests
            if "background python cells finished" in latest_user(record["request"])
        ]

    def start(self):
        session = self.app.session()
        self.prompt(session, "start cell")
        result = self.results[0]
        self.assertEqual(result["status"], "backgrounded")
        self.assertIn("before detach", result["output"])
        self.assertIn("instead of polling or sleeping", result["output"])
        self.assertIn("wake automatically", result["output"])
        return session

    def test_a_cell_that_cancels_itself_leaves_the_kernel_running(self):
        session = self.app.session()
        self.prompt(session, "cancel itself")
        self.assertEqual(
            self.results[-1].get("status"), "interrupted", self.results[-1]
        )
        self.prompt(session, "still alive")
        self.assertEqual(self.results[-1].get("status"), "ok", self.results[-1])
        self.assertEqual(self.results[-1]["output"].strip(), "alive")

    def test_cell_wakes_once_and_keeps_its_capture_separate(self):
        session = self.start()
        self.prompt(session, "inspect cell")
        self.assertIn("'status': 'started'", self.results[-1]["output"])
        self.assertIn("before detach", self.results[-1]["output"])
        self.prompt(session, "release cell")
        self.assertEqual(self.results[-1]["output"].strip(), "other cell output")
        wait_for(lambda: self.wakes())
        self.app.idle(session)
        self.assertEqual(len(self.wakes()), 1)
        notes = [
            entry
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "note"
            and any(
                part["kind"] == "text" and "cell finished" in part["text"]
                for part in entry["content"]
            )
        ]
        self.assertEqual(len(notes), 1)
        shown = next(
            part["text"] for part in notes[0]["content"] if part["kind"] == "text"
        )
        self.assertTrue(shown.startswith("cell finished (status=ok"), shown)
        # the transcript names the code, the model's notice the cell id
        self.assertTrue(shown.endswith("import asyncio"), shown)
        self.assertFalse(has_note(shown), shown)
        self.assertIn(self.cell_id, latest_user(self.wakes()[0]["request"]))
        self.prompt(session, "inspect cell")
        self.assertIn("'status': 'ok'", self.results[-1]["output"])
        self.assertIn("after detach", self.results[-1]["output"])
        self.assertIn("{'answer': 42}", self.results[-1]["output"])
        self.assertNotIn("other cell output", self.results[-1]["output"])
        time.sleep(2.5)
        self.assertEqual(len(self.wakes()), 1)

    def test_a_result_the_journal_refuses_is_announced_as_not_journaled(self):
        session = self.start()
        refuse = (
            "CREATE TRIGGER refuse_cell_finish BEFORE UPDATE ON cells "
            f"WHEN NEW.id = '{self.cell_id}' AND NEW.status = 'finished' "
            "BEGIN SELECT RAISE(ABORT, 'journal write refused'); END"
        )
        with sqlite3.connect(self.app.home / "albedo.sqlite", timeout=10) as db:
            db.execute(refuse)

        def allow():
            with sqlite3.connect(self.app.home / "albedo.sqlite", timeout=10) as db:
                db.execute("DROP TRIGGER IF EXISTS refuse_cell_finish")

        self.addCleanup(allow)
        self.prompt(session, "release cell")
        wait_for(lambda: self.wakes())
        self.app.idle(session)
        wake = latest_user(self.wakes()[0]["request"])
        self.assertIn(f"{self.cell_id}: status=ok, result not journaled", wake)
        self.prompt(session, "inspect cell")
        shown = self.results[-1]["output"]
        self.assertIn("'status': 'started'", shown)
        self.assertIn("journal write refused", shown)
        self.assertIn("{'answer': 42}", shown)
        self.assertEqual(shown.count("after detach"), 1, shown)

    def test_reading_finished_output_suppresses_the_wake(self):
        self.read_before_idle = True
        session = self.start()
        self.prompt(session, "release cell")
        self.assertIn("after detach", self.results[1]["output"])
        time.sleep(2.5)
        self.assertEqual(self.wakes(), [])

    def test_original_deadline_interrupts_the_background_cell(self):
        self.deadline = True
        session = self.start()
        wait_for(lambda: self.wakes())
        self.app.idle(session)
        self.assertIn("status=interrupted", latest_user(self.wakes()[0]["request"]))
        self.prompt(session, "inspect cell")
        self.assertIn("'status': 'interrupted'", self.results[-1]["output"])

    def test_background_cell_survives_idle_reaping_and_daemon_restart(self):
        session = self.start()
        time.sleep(4)
        self.app.restart()
        self.prompt(session, "release cell")
        wait_for(lambda: self.wakes())
        self.app.idle(session)
        self.assertEqual(len(self.wakes()), 1)
        self.assertIn("status=ok", latest_user(self.wakes()[0]["request"]))

    def test_cancelled_background_cell_does_not_wake(self):
        session = self.start()
        self.prompt(session, "cancel cell")
        self.assertEqual(self.results[1]["output"].strip(), "True")
        time.sleep(2.5)
        self.prompt(session, "inspect cell")
        self.assertIn("'status': 'interrupted'", self.results[-1]["output"])
        self.assertEqual(self.wakes(), [])

    def test_a_cancel_names_the_jobs_the_cell_leaves_running(self):
        self.with_job = True
        session = self.start()
        self.prompt(session, "cancel cell")
        output = self.results[1]["output"]
        self.assertIn("started jobs that the cancel leaves running", output)
        self.assertIn("(sleep 30)", output)
        self.assertEqual(output.strip().splitlines()[-1], "True")

    def test_synchronous_cell_returns_early_and_keeps_its_deadline(self):
        self.synchronous = True
        self.deadline = True
        session = self.start()
        wait_for(lambda: self.wakes())
        self.app.idle(session)
        self.assertEqual(len(self.wakes()), 1)
        self.assertIn("status=interrupted", latest_user(self.wakes()[0]["request"]))

    def test_background_cell_appears_in_jobs_and_nests_its_runs(self):
        self.with_job = True
        self.stop_job_on_release = True
        self.cell_title = "watch CI pipelines"
        session = self.start()
        kernel = json.loads(self.app.api(f"/sessions/{session}?tail=0").read())[
            "kernel"
        ]
        self.assertEqual(kernel["live_job_count"], 1, kernel)
        running = {job["id"]: job for job in kernel["running_jobs"]}
        self.assertIn(self.cell_id, running)
        self.assertEqual(running[self.cell_id]["kind"], "cell")
        self.assertEqual(running[self.cell_id]["command"], "watch CI pipelines")
        self.assertIsNone(running[self.cell_id]["parent_id"])
        children = [j for j in running.values() if j["parent_id"] == self.cell_id]
        self.assertEqual(len(children), 1, running)
        self.assertEqual(children[0]["kind"], "command")
        self.assertEqual(children[0]["command"], "sleep 30")

        jobs_page = json.loads(
            self.app.api(f"/extensions/run/sessions/{session}/jobs").read()
        )
        self.assertEqual(jobs_page["live_job_count"], 1)
        self.assertEqual(jobs_page["page"]["summary"], "1 background job running")
        self.assertEqual(
            [row["id"] for row in jobs_page["page"]["rows"]],
            [self.cell_id, children[0]["id"]],
        )
        self.assertTrue(jobs_page["page"]["rows"][1]["text"].startswith("  └ "))

        recent = json.loads(
            self.app.api(f"/extensions/run/sessions/{session}/jobs/recent").read()
        )["items"]
        by_id = {item["id"]: item for item in recent}
        self.assertEqual(by_id[self.cell_id]["kind"], "cell")
        self.assertEqual(by_id[self.cell_id]["state"], "running")
        self.assertNotIn("source", by_id[self.cell_id])
        self.assertEqual(by_id[children[0]["id"]]["parent_id"], self.cell_id)

        # reading output through /jobs/{id}/output must not suppress the wake
        page = json.loads(
            self.app.api(
                f"/extensions/run/sessions/{session}/jobs/{self.cell_id}/output"
            ).read()
        )
        self.assertIn("before detach", page["text"])
        self.assertEqual(page["job"]["kind"], "cell")
        self.assertEqual(page["source"], self.cell_code)

        child_page = json.loads(
            self.app.api(
                f"/extensions/run/sessions/{session}/jobs/{children[0]['id']}/output"
            ).read()
        )
        self.assertIsNone(child_page["source"])

        self.prompt(session, "release cell")
        wait_for(lambda: self.wakes())
        self.app.idle(session)

        after = json.loads(self.app.api(f"/sessions/{session}?tail=0").read())["kernel"]
        self.assertEqual(after["live_job_count"], 0)
        self.assertEqual(after["running_jobs"], [])
        finished = {
            item["id"]: item
            for item in json.loads(
                self.app.api(f"/extensions/run/sessions/{session}/jobs/recent").read()
            )["items"]
        }
        self.assertEqual(finished[self.cell_id]["state"], "exited")
        self.assertEqual(finished[self.cell_id]["exit_code"], 0)
        self.assertEqual(finished[children[0]["id"]]["parent_id"], self.cell_id)
        finished_page = json.loads(
            self.app.api(
                f"/extensions/run/sessions/{session}/jobs/{self.cell_id}/output"
            ).read()
        )
        self.assertEqual(finished_page["source"], self.cell_code)

    def test_background_cell_source_on_output_page_is_bounded(self):
        self.cell_title = "long quiet cell"
        self.cell_padding = "x" * 20_000
        session = self.start()
        page = json.loads(
            self.app.api(
                f"/extensions/run/sessions/{session}/jobs/{self.cell_id}/output"
            ).read()
        )
        assert self.cell_code is not None
        self.assertEqual(page["source"], self.cell_code[:16_384])
        self.assertEqual(len(page["source"]), 16_384)

    def test_stopping_a_background_cell_promotes_its_surviving_child(self):
        self.with_job = True
        self.cell_title = "wait with child job"
        session = self.start()
        with self.app.api(
            f"/extensions/run/sessions/{session}/jobs/{self.cell_id}/stop",
            method="POST",
        ) as resp:
            self.assertEqual(json.load(resp), {"stopped": self.cell_id})

        def child_promoted():
            k = json.loads(self.app.api(f"/sessions/{session}?tail=0").read())["kernel"]
            jobs = k["running_jobs"]
            if (
                k["live_job_count"] == 1
                and len(jobs) == 1
                and jobs[0]["kind"] == "command"
                and jobs[0]["parent_id"] is None
            ):
                return jobs[0]
            return None

        child = wait_for(child_promoted, timeout=15)
        self.assertEqual(child["command"], "sleep 30")
        self.prompt(session, "inspect cell")
        self.assertIn("'status': 'interrupted'", self.results[-1]["output"])
        self.assertEqual(self.wakes(), [])
