"""A reader that stops reading cannot hold up publication or other readers.

The bounded queues and wake rule behind this are checked exactly in
apps/albedo/test/albedo/observation/bus_queues_test.gleam. What only the
assembled daemon shows is the socket: a client that stops reading a session
stream and the collection stream while a long answer streams must not block
the session's turn or a responsive collection reader, and a reconnect from the
stalled cursor resets onto durable history rather than replaying a gap.
"""

import json
import threading
import unittest
from typing import Any

from harness import Albedo, Provider, Reply, latest_user, text
from stream_support import unread_stream

LONG_ANSWER = "session pressure " * 250000
SHORT_ANSWER = "model completed under pressure"


class StreamPressureTest(unittest.TestCase):
    def setUp(self) -> None:
        def script(request: dict[str, Any]) -> Reply:
            if "long" in latest_user(request):
                return text(LONG_ANSWER, delay=0.002)
            return text(SHORT_ANSWER)

        self.provider = Provider(script)
        self.provider.chunk_size = 4096
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def test_stalled_readers_block_neither_the_turn_nor_a_responsive_reader(
        self,
    ) -> None:
        app = self.app
        loud, quiet = app.session(), app.session()
        before = app.stream_page(loud)
        for stalled in (
            unread_stream(app, f"/sessions/{loud}/events"),
            unread_stream(app, "/sessions?scope=all"),
        ):
            self.addCleanup(stalled.close)
        ready = threading.Event()
        completed = threading.Event()

        def consume() -> None:
            with app.api(
                "/sessions?scope=all", headers={"Accept": "text/event-stream"}
            ) as response:
                for line in response:
                    if not line.startswith(b"data: "):
                        continue
                    ready.set()
                    for event in json.loads(line[6:])["events"]:
                        if (
                            event["type"] == "activity"
                            and event["data"]["session_id"] == quiet
                            and any(
                                row["text"] == SHORT_ANSWER
                                for row in event["data"]["activity"]["lines"]
                            )
                        ):
                            completed.set()
                            return

        threading.Thread(target=consume, daemon=True).start()
        self.assertTrue(ready.wait(5), "responsive feed never subscribed")
        app.prompt(loud, "a long durable prompt under pressure").close()
        app.prompt(quiet, "short").close()
        app.idle(quiet)
        self.assertTrue(completed.wait(10), "responsive feed lost model completion")
        app.idle(loud)
        recovered = app.stream_page(loud, before, tail=2)
        self.assertEqual(recovered["generation"], before["generation"])
        self.assertEqual(recovered["events"][0]["type"], "reset")
        self.assertLessEqual(len(json.dumps(recovered).encode()), 1048576)
        # The reset carries the newest history; the prompt sits on the page
        # before it, behind the long answer.
        snapshot = recovered["snapshot"]
        self.assertIsNotNone(snapshot["history"]["older"])
        earliest = min(entry["position"] for entry in snapshot["history"]["items"])
        with app.api(f"/sessions/{loud}/history?before={earliest}&limit=2") as response:
            history = json.load(response)
        self.assertIn(
            "a long durable prompt under pressure",
            [
                part["text"]
                for entry in history["items"]
                if entry["kind"] == "user"
                for part in entry["content"]
                if part["kind"] == "text"
            ],
        )


if __name__ == "__main__":
    unittest.main()
