"""Compaction identity survives response loss and daemon death without replay."""

import json
import threading
import unittest
import urllib.error

from harness import Albedo, Provider, exclusive, operation_id, text


class CompactionReceiptsTest(unittest.TestCase):
    def test_failed_compaction_retains_selection_and_same_identity(self):
        provider = Provider(lambda _: text("answer"))
        self.addCleanup(provider.close)
        with Albedo(provider) as app:
            session = app.session()
            action = operation_id()
            intent = {"strategy": "rolling"}
            result = app.compact(session, intent, action_id=action)
            self.assertEqual(result["state"], "failed")
            self.assertTrue(result["selection_applied"])
            route = f"/sessions/{session}/compactions/{action}"
            with app.api(route) as response:
                original = json.load(response)
            with app.api(route, intent, method="PUT") as response:
                self.assertEqual(json.load(response), original)
            with self.assertRaises(urllib.error.HTTPError) as conflict:
                app.api(route, {"strategy": "coding-lcm"}, method="PUT")
            self.assertEqual(conflict.exception.code, 409)
            self.assertEqual(json.load(conflict.exception)["code"], "id_conflict")
            with app.api(f"/sessions/{session}/configuration") as response:
                self.assertTrue(
                    json.load(response)["selection"]["extensions"]["rolling"]
                )

    @exclusive
    def test_crashed_compaction_is_interrupted_and_never_replayed(self):
        entered = threading.Event()
        release = threading.Event()
        compacting = threading.Event()
        calls = []

        def reply(request):
            calls.append(request)
            if compacting.is_set():
                entered.set()
                if not release.wait(30):
                    raise AssertionError("compaction provider was not released")
            return text("summary")

        provider = Provider(reply)
        self.addCleanup(provider.close)
        self.addCleanup(release.set)
        with Albedo(provider) as app:
            session = app.session()
            for prompt in ("older one", "older two", "newest"):
                app.prompt(session, prompt + " " + "x" * 6000).close()
                app.idle(session)
            action = operation_id()
            route = f"/sessions/{session}/compactions/{action}"
            intent = {"strategy": "coding-lcm"}
            compacting.set()
            # Discard the admission response, then recover by the same identity.
            app.api(route, intent, method="PUT").close()
            self.assertTrue(entered.wait(15), "compaction did not reach provider")
            with app.api(route) as response:
                running = json.load(response)
            self.assertEqual(running["state"], "running")
            with app.api(route, intent, method="PUT") as response:
                self.assertEqual(json.load(response), running)
            with self.assertRaises(urllib.error.HTTPError) as busy:
                app.api(
                    f"/sessions/{session}/compactions/{operation_id()}",
                    intent,
                    method="PUT",
                ).close()
            self.assertEqual(busy.exception.code, 409)
            busy.exception.close()
            count = len(calls)
            app.restart(crash=True)
            release.set()
            with app.api(route) as response:
                interrupted = json.load(response)
            self.assertEqual(interrupted["state"], "interrupted")
            self.assertIsNone(interrupted["result"])
            with app.api(route, intent, method="PUT") as response:
                self.assertEqual(json.load(response), interrupted)
            app.idle(session)
            self.assertEqual(len(calls), count)
            with app.api(f"/sessions/{session}/history") as response:
                self.assertTrue(json.load(response)["items"])
