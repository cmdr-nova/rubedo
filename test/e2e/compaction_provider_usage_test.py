"""Compaction decisions use the last request's usage without corrupting replay."""

import json
import unittest

from harness import Albedo, Provider, Reply, text


class CompactionProviderUsageTest(unittest.TestCase):
    def session_with_window(self, app, tokens=50000):
        session = app.session()
        route = f"/sessions/{session}?view=configuration"
        with app.api(route) as response:
            etag = response.headers["ETag"]
        app.api(
            route,
            {"context_window": tokens},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()
        return session


    def exercise(self, usage, payload_size, expect_compaction, missing_after_low=False):
        opaque = "opaque:" + "x" * payload_size
        summaries = []
        followups = []
        observations = []
        armed = False
        called = 0

        def reply(request):
            nonlocal called
            inputs = request["input"]
            last = inputs[-1] if inputs else {}
            content = last.get("content", "")
            if isinstance(content, list):
                content = "".join(part.get("text", "") for part in content)
            replayed_summary = last.get("role") == "user" and (
                '<system-note origin="compaction">' in content
            )
            if request.get("tool_choice") == "none" or replayed_summary:
                summaries.append(called)
                return text("older history summarized")
            if armed and (called == 0 or (missing_after_low and called == 1)):
                called += 1
                response = {
                    "id": "response",
                    "status": "completed",
                    "output": [
                        {
                            "type": "reasoning",
                            "id": "reasoning",
                            "summary": [],
                            "encrypted_content": opaque,
                        },
                        {
                            "type": "function_call",
                            "id": "call",
                            "call_id": f"call-{called}",
                            "name": "python",
                            "arguments": '{"code":"print(123)"}',
                            "status": "completed",
                        },
                    ],
                }
                if usage is not None and not (missing_after_low and called == 2):
                    response["usage"] = usage
                return Reply(
                    "raw", events=[{"type": "response.completed", "response": response}]
                )
            if armed:
                followups.append(called)
            if armed and not expect_compaction:
                with app.api(f"/sessions/{session}/context") as response:
                    observations.append(json.load(response)["compaction"])
            return text("done")

        provider = Provider(reply, chunk_size=64000)
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            route = f"/sessions/{session}?view=configuration"
            with app.api(route) as response:
                etag = response.headers["ETag"]
            app.api(
                route,
                {"context_window": 50000},
                method="PATCH",
                headers={"If-Match": etag},
            ).close()
            for prompt in ("older one", "older two", "older three"):
                prompt += " history" * 4000
                app.prompt(session, prompt).close()
                app.idle(session)
            summaries.clear()
            armed = True
            app.prompt(session, "run a tool").close()
            app.idle(session)
            if missing_after_low:
                self.assertEqual(called, 2)
            if expect_compaction:
                self.assertTrue(summaries)
                self.assertEqual(summaries[0], 2 if missing_after_low else 1)
                self.assertIn(called, followups)
            self.assertEqual(called, 2 if missing_after_low else 1)
            self.assertEqual(bool(summaries), expect_compaction)
            if not expect_compaction:
                self.assertTrue(observations)
                self.assertEqual(observations[-1]["estimated_input_tokens"], 12)
                self.assertIn("provider-reported", observations[-1]["estimate_method"])
                request = provider.requests[-1]["request"]
                replay = [
                    item for item in request["input"] if item.get("type") == "reasoning"
                ]
                self.assertTrue(
                    any(item.get("encrypted_content") == opaque for item in replay)
                )
                self.assertTrue(
                    any(
                        item.get("type") == "function_call_output"
                        for item in request["input"]
                    )
                )

    def test_low_usage_preserves_large_opaque_replay(self):
        self.exercise({"input_tokens": 10, "output_tokens": 2}, 400000, False)

    def test_high_usage_compacts_small_projection(self):
        self.exercise({"input_tokens": 50000, "output_tokens": 2}, 10, True)

    def test_missing_usage_falls_back_to_estimate(self):
        self.exercise(
            {"input_tokens": 10, "output_tokens": 2},
            40000,
            True,
            missing_after_low=True,
        )

    def test_high_usage_without_evictable_history_keeps_the_turn_running(self):
        def reply(request):
            if request["input"][-1].get("type") == "function_call_output":
                return text("continued without dropping the newest unit")
            return Reply(
                "python",
                "print(123)",
                usage={"input_tokens": 40000, "output_tokens": 2},
            )

        provider = Provider(reply)
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = self.session_with_window(app)
            app.prompt(session, "run a tool").close()
            app.idle(session)
            self.assertIn(
                "continued without dropping the newest unit",
                json.dumps(app.history(session)),
            )
            self.assertEqual(len(provider.requests), 2)
