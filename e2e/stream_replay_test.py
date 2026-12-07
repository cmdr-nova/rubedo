"""A cursor from a daemon that crashed resets onto durable history.

Replay within one actor, a replaced actor's cursor, an evicted cursor and a
reset that cannot read history are checked in process by
apps/albedo/test/albedo/session/stream_replay_test.gleam. Only a real daemon
restart shows the generation changing across processes. `restart_actor` stays
for tool_progress_test.py.
"""

import json
import unittest
from collections.abc import Sequence
from typing import Any

from harness import ROOT, Albedo, Provider, exclusive, text
from inspect_support import Inspection


def restart_actor(app: Albedo, session: str) -> None:
    inspection = Inspection(app, ROOT / "e2e/albedo_stream_replay_probe.erl")
    result = inspection.call("restart", f"[<<{json.dumps(session)}>>]")
    if result != "actor_stopped":
        raise AssertionError(result)


class StreamReplayTest(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(lambda _: text("answer"))
        self.addCleanup(self.provider.close)

    def turn(self, app: Albedo, session: str, prompt: str) -> None:
        app.prompt(session, prompt).close()
        app.idle(session)

    def assert_reset_history(
        self, page: dict[str, Any], prompts: Sequence[str]
    ) -> None:
        self.assertEqual(page["events"][0]["type"], "reset")
        self.assertEqual(
            [
                part["text"]
                for entry in page["snapshot"]["history"]["items"]
                if entry["kind"] == "user"
                for part in entry["content"]
                if part["kind"] == "text"
            ],
            prompts,
        )

    # exclusive: restarts the daemon
    @exclusive
    def test_old_daemon_cursor_resets_durable_history(self) -> None:
        with Albedo(self.provider) as app:
            session = app.session()
            self.turn(app, session, "before daemon restart")
            old = app.stream_page(session)
            app.restart(crash=True)
            self.turn(app, session, "after daemon restart")
            current = app.stream_page(session)
            replay = app.stream_page(session, old)
            self.assert_reset_history(
                replay, ["before daemon restart", "after daemon restart"]
            )
            self.assertNotEqual(replay["generation"], old["generation"])
            self.assertEqual(replay["generation"], current["generation"])


if __name__ == "__main__":
    unittest.main()
