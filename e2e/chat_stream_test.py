"""A chat stream that ends with `[DONE]` before any finish reason is retried,
and its partial output salvaged and resumed, by the model loop.

How the chat reducer reads a stream is checked in
packages/albedo_openai/test/albedo_openai/chat_property_test.gleam.
"""

import json
import unittest

from harness import Albedo, Provider, Reply, text


def chunk(delta, finish=None):
    return {
        "id": "fixture",
        "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
    }


class ChatStreamTest(unittest.TestCase):
    def setUp(self):
        self.provider = Provider(lambda _: Reply("text"))
        self.addCleanup(self.provider.close)

    def test_done_before_finish_reason_retries_empty_and_resumes_partial_output(self):
        # Copilot's Gemini chat route can send an opening chunk and `[DONE]`
        # without ever emitting `finish_reason`, or cut off mid-answer with
        # `[DONE]`. Empty attempts retry transparently; partial output is
        # salvaged and resumed.
        replies = iter(
            [
                Reply(
                    "text",
                    events=[
                        {
                            "id": "opening-only",
                            "choices": [],
                        }
                    ],
                ),
                Reply(
                    "text",
                    events=[
                        chunk(
                            {
                                "role": "assistant",
                                "content": None,
                                "reasoning_text": "first thoughts",
                            }
                        ),
                        chunk({"content": "half an ans"}),
                    ],
                ),
                text("finished answer"),
            ]
        )
        self.provider.script = lambda _: next(replies)
        with Albedo(self.provider, protocol="chat_completions") as app:
            session = app.session(name="chat stream test")
            app.prompt(session, "answer me").close()
            app.idle(session)
            self.assertEqual(len(self.provider.requests), 3)
            with app.api(f"/sessions/{session}/requests") as response:
                rows = json.load(response)["items"]
            self.assertEqual(
                [row["outcome"] for row in rows],
                ["failed", "failed", "completed"],
            )
            kinds = [
                (entry["kind"], json.dumps(entry["content"]))
                for entry in app.history(session)["items"]
            ]
            self.assertEqual(
                [kind for kind, _ in kinds],
                ["user", "thinking", "assistant", "note", "assistant"],
            )
            self.assertIn("half an ans", kinds[2][1])
            self.assertIn("Continue from where it stopped", kinds[3][1])
            self.assertIn("finished answer", kinds[4][1])
