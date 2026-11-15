"""Side inference must stay outside the parent turn and continue only once."""

import json
import sqlite3
import threading
import unittest
import urllib.error

from harness import (
    Albedo,
    Provider,
    error,
    exclusive,
    operation_id,
    python,
    text,
    wait_until,
)


class SideQuestionTests(unittest.TestCase):
    def setUp(self):
        self.turn_waiting = threading.Event()
        self.turn_release = threading.Event()
        self.side_waiting = threading.Event()
        self.side_release = threading.Event()
        self.hold_side = False
        self.side_reply = text("side answer")

        def script(request):
            last = json.dumps(request["input"][-1])
            if "side-question" in last:
                self.side_waiting.set()
                if self.hold_side:
                    self.side_release.wait(20)
                return self.side_reply
            if "hold parent" in last:
                self.turn_waiting.set()
                self.turn_release.wait(20)
            return text("parent answer")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses")
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.addCleanup(self.side_release.set)
        self.addCleanup(self.turn_release.set)
        self.session = self.app.session()

    def put(self, identity, question="side question"):
        with self.app.api(
            f"/sessions/{self.session}/side-questions/{identity}",
            {"question": question},
            method="PUT",
        ) as response:
            return json.load(response)["side_question"]

    def snapshot(self):
        with self.app.api(f"/sessions/{self.session}?tail=0") as response:
            return json.load(response)

    def done(self, identity):
        observed = []

        def finished():
            observed[:] = [self.snapshot()["side_question"]]
            return (
                observed[0]
                and observed[0]["id"] == identity
                and observed[0]["status"] != "running"
            )

        wait_until(finished, 15, "side question did not settle")
        return observed[0]

    def prepared(self):
        self.app.prompt(self.session, "first message").close()
        self.app.idle(self.session)

    def refusal(self, code, action):
        with self.assertRaises(urllib.error.HTTPError) as caught:
            action()
        self.assertEqual(json.load(caught.exception)["code"], code)

    def test_unprepared_session_does_not_call_provider(self):
        self.refusal("side_question_no_context", lambda: self.put(operation_id()))
        self.assertEqual(self.provider.requests, [])

    def test_answer_beside_turn_has_same_prefix_and_never_enters_history(self):
        self.app.prompt(self.session, "hold parent").close()
        self.assertTrue(self.turn_waiting.wait(10))
        identity = operation_id()
        self.assertEqual(self.put(identity)["status"], "running")
        self.assertEqual(self.done(identity)["answer"], "side answer")
        self.assertEqual(self.snapshot()["status"]["phase"], "generating")
        parent, side = [record["request"] for record in self.provider.requests]
        self.assertEqual(parent.get("instructions"), side.get("instructions"))
        self.assertEqual(parent.get("tools"), side.get("tools"))
        self.assertEqual(parent["input"], side["input"][:-1])
        self.turn_release.set()
        self.app.idle(self.session)
        history = json.dumps(self.app.history(self.session))
        self.assertNotIn("side question", history)
        self.assertNotIn("side answer", history)
        with sqlite3.connect(self.app.home / "albedo.sqlite") as database:
            rows = database.execute(
                "SELECT kind,seq FROM provider_requests WHERE session=? AND kind='side'",
                (self.session,),
            ).fetchall()
        self.assertEqual(rows, [("side", None)])

    def test_tool_only_reply_cannot_execute(self):
        self.prepared()
        self.side_reply = python("raise Exception('must not execute')")
        identity = operation_id()
        self.put(identity)
        self.assertEqual(self.done(identity)["status"], "failed")
        self.assertNotIn("must not execute", json.dumps(self.app.history(self.session)))

    def test_provider_failure_leaves_parent_running(self):
        self.side_reply = error(500, "fixture failure")
        self.app.prompt(self.session, "hold parent").close()
        self.assertTrue(self.turn_waiting.wait(10))
        identity = operation_id()
        self.put(identity)
        self.assertEqual(self.done(identity)["status"], "failed")
        self.turn_release.set()
        self.app.idle(self.session)

    def test_replay_conflict_busy_and_cancel(self):
        self.prepared()
        self.hold_side = True
        identity = operation_id()
        first = self.put(identity)
        self.assertTrue(self.side_waiting.wait(10))
        self.assertEqual(self.put(identity), first)
        self.refusal("side_question_conflict", lambda: self.put(identity, "changed"))
        self.refusal("side_question_busy", lambda: self.put(operation_id()))
        with self.app.api(
            f"/sessions/{self.session}/side-questions/{identity}/cancel",
            {},
            method="POST",
        ) as response:
            self.assertEqual(
                json.load(response)["side_question"]["status"], "cancelled"
            )
        self.side_release.set()
        self.hold_side = False
        replacement = operation_id()
        self.put(replacement)
        done = self.done(replacement)
        self.assertEqual(done["status"], "answered")
        self.assertEqual(done["dismissed"], False)
        cursor = self.app.stream_page(self.session)
        with self.app.api(
            f"/sessions/{self.session}/side-questions/{replacement}",
            {"dismissed": True},
            method="PATCH",
        ) as response:
            self.assertEqual(json.load(response)["side_question"]["dismissed"], True)
        self.assertEqual(self.snapshot()["side_question"]["dismissed"], True)
        self.assertEqual(self.put(replacement)["dismissed"], True)
        # Idempotent repeat emits no extra event.
        with self.app.api(
            f"/sessions/{self.session}/side-questions/{replacement}",
            {"dismissed": True},
            method="PATCH",
        ) as response:
            self.assertEqual(json.load(response)["side_question"]["dismissed"], True)
        events = [
            e["data"]["side_question"]
            for e in self.app.stream_page(self.session, cursor)["events"]
            if e["type"] == "side_question"
        ]
        self.assertEqual(
            [(e["id"], e["dismissed"]) for e in events], [(replacement, True)]
        )
        with self.app.api(
            f"/sessions/{self.session}/side-questions/{replacement}",
            {"dismissed": False},
            method="PATCH",
        ) as response:
            self.assertEqual(json.load(response)["side_question"]["dismissed"], False)
        self.assertEqual(self.snapshot()["side_question"]["dismissed"], False)
        self.refusal(
            "side_question_not_found",
            lambda: self.app.api(
                f"/sessions/{self.session}/side-questions/{operation_id()}",
                {"dismissed": True},
                method="PATCH",
            ),
        )
        with self.assertRaises(urllib.error.HTTPError) as method_not_allowed:
            self.app.api(f"/sessions/{self.session}/side-questions/{replacement}")
        self.assertEqual(method_not_allowed.exception.code, 405)
        self.assertEqual(method_not_allowed.exception.headers["Allow"], "PUT, PATCH")
        next_question = operation_id()
        self.put(next_question)
        self.assertEqual(self.done(next_question)["dismissed"], False)

    def test_continue_copies_question_answer_once_without_provider_call(self):
        self.prepared()
        identity = operation_id()
        self.put(identity)
        self.done(identity)
        self.app.prompt(self.session, "later parent message").close()
        self.app.idle(self.session)
        before = len(self.provider.requests)
        target = operation_id()
        body = {
            "kind": "side_question",
            "source_session_id": self.session,
            "side_question_id": identity,
            "name": None,
        }

        def create(session):
            return self.app.api(
                f"/sessions/{session}",
                body,
                method="PUT",
                headers={"If-None-Match": "*"},
            )

        with create(target) as response:
            self.assertEqual(json.load(response)["id"], target)
        self.addCleanup(self.app.delete_tree, target)
        self.assertEqual(len(self.provider.requests), before)
        history = json.dumps(self.app.history(target))
        self.assertIn("side question", history)
        self.assertIn("side answer", history)
        self.assertNotIn("later parent message", history)
        with self.assertRaises(urllib.error.HTTPError) as retry:
            create(target)
        self.assertEqual(retry.exception.code, 412)
        self.refusal("side_question_continued", lambda: create(operation_id()))
        self.assertEqual(
            self.snapshot()["side_question"]["continuation_session_id"], target
        )
        self.app.prompt(target, "follow up in continuation").close()
        self.app.idle(target)
        followup = json.dumps(self.provider.requests[-1]["request"]["input"])
        self.assertIn("side question", followup)
        self.assertIn("side answer", followup)

    def test_invalid_and_conflicting_targets_leave_the_exchange_available(self):
        self.prepared()
        question = operation_id()
        self.put(question)
        self.done(question)
        body = {
            "kind": "side_question",
            "source_session_id": self.session,
            "side_question_id": question,
            "name": None,
        }

        def create(target):
            return self.app.api(
                f"/sessions/{target}",
                body,
                method="PUT",
                headers={"If-None-Match": "*"},
            )

        self.refusal("identity_invalid", lambda: create("not-a-uuid"))
        unrelated = self.app.session()
        with self.assertRaises(urllib.error.HTTPError) as conflict:
            create(unrelated)
        self.assertEqual(conflict.exception.code, 412)
        target = operation_id()
        with create(target) as response:
            self.assertEqual(json.load(response)["id"], target)
        self.addCleanup(self.app.delete_tree, target)


@exclusive
class SideQuestionRecoveryTests(unittest.TestCase):
    def test_answered_and_running_side_questions_survive_daemon_crash(self):
        hold = threading.Event()
        started = threading.Event()
        self.addCleanup(hold.set)

        def script(request):
            last = json.dumps(request["input"][-1])
            if "hold side" in last:
                started.set()
                hold.wait(20)
                return text("never reached")
            if "quick side" in last:
                return text("surviving side answer")
            return text("parent answer")

        provider = Provider(script)
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            app.prompt(session, "prepare context").close()
            app.idle(session)

            answered_id = operation_id()
            app.api(
                f"/sessions/{session}/side-questions/{answered_id}",
                {"question": "quick side question"},
                method="PUT",
            ).close()
            wait_until(
                lambda: (
                    (
                        json.load(app.api(f"/sessions/{session}?tail=0"))[
                            "side_question"
                        ]
                        or {}
                    ).get("status")
                    == "answered"
                ),
                10,
                "side question did not answer",
            )
            app.restart(crash=True)
            with app.api(f"/sessions/{session}?tail=0") as response:
                side = json.load(response)["side_question"]
            self.assertEqual(side["id"], answered_id)
            self.assertEqual(side["status"], "answered")
            self.assertEqual(side["answer"], "surviving side answer")

            running_id = operation_id()
            app.api(
                f"/sessions/{session}/side-questions/{running_id}",
                {"question": "hold side question"},
                method="PUT",
            ).close()
            self.assertTrue(started.wait(10))
            app.restart(crash=True)
            hold.set()
            with app.api(f"/sessions/{session}?tail=0") as response:
                side = json.load(response)["side_question"]
            self.assertEqual(side["id"], running_id)
            self.assertEqual(side["status"], "failed")
            self.assertIn("restart", side["error"])

            followup_id = operation_id()
            app.api(
                f"/sessions/{session}/side-questions/{followup_id}",
                {"question": "quick side after restart"},
                method="PUT",
            ).close()
            wait_until(
                lambda: (
                    (
                        json.load(app.api(f"/sessions/{session}?tail=0"))[
                            "side_question"
                        ]
                        or {}
                    ).get("status")
                    == "answered"
                ),
                10,
                "unloaded session did not accept side question after restart",
            )
            target = operation_id()
            app.api(
                f"/sessions/{target}",
                {
                    "kind": "side_question",
                    "source_session_id": session,
                    "side_question_id": followup_id,
                    "name": None,
                },
                method="PUT",
                headers={"If-None-Match": "*"},
            ).close()
            app.delete_tree(target)
            app.restart(crash=True)
            with app.api(f"/sessions/{session}?tail=0") as response:
                side = json.load(response)["side_question"]
            self.assertIsNone(side["continuation_session_id"])
            checkpoint = next(
                item["checkpoint_id"]
                for item in app.history(session)["items"]
                if item["kind"] == "user"
            )
            app.api(
                f"/sessions/{session}/rewind",
                {"checkpoint_id": checkpoint},
                method="POST",
            ).close()
            with app.api(f"/sessions/{session}?tail=0") as response:
                self.assertIsNone(json.load(response)["side_question"])
