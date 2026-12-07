"""What a stopped turn leaves for its tool calls: a result for every call
nothing answered, from a real kernel cell.

Streamed text and thinking kept on a stop, and a broken stream resumed from
its output, are checked in process by
apps/albedo/test/albedo/session/turn_transcript_test.gleam."""

import json
import threading
import time
import unittest
from pathlib import Path

from harness import Albedo, Provider, Reply, python, text
from tool_progress_test import tool_events


def interrupt(app: Albedo, session: str) -> None:
    with app.api(f"/sessions/{session}?tail=0") as response:
        state = json.load(response)
    app.api(
        f"/sessions/{session}/interrupt",
        {
            "run_id": state["status"]["run_id"],
            "through_input_order": state["input_order"],
        },
    ).close()


def wait_for(path: Path, seconds: float = 20) -> None:
    deadline = time.monotonic() + seconds
    while not path.exists():
        if time.monotonic() > deadline:
            raise AssertionError(f"{path} never appeared")
        time.sleep(0.02)


def history(app: Albedo, session: str) -> list[tuple[str, str]]:
    """(kind, text of the item's content) for every history item."""
    return [
        (item["kind"], json.dumps(item["content"]))
        for item in app.history(session)["items"]
    ]


def results(app: Albedo, session: str) -> list[str]:
    return [text for kind, text in history(app, session) if kind == "tool_result"]


class TurnSalvageTest(unittest.TestCase):
    def test_a_cell_that_outlives_the_stop_still_gets_a_result(self) -> None:
        code = (
            "from pathlib import Path\nimport time\n"
            "Path('stubborn-started').write_text('x')\n"
            "end = time.monotonic() + 4\n"
            "while time.monotonic() < end:\n"
            "    try:\n        time.sleep(0.05)\n"
            "    except KeyboardInterrupt:\n        pass"
        )
        provider = Provider(lambda _: [python(code), text("after")])
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "run a stubborn cell").close()
            wait_for(app.workspace / "stubborn-started")
            interrupt(app, session)
            app.idle(session)
            [result] = results(app, session)
            self.assertIn("may have had effects", result)
            self.assertEqual([kind for kind, _ in history(app, session)][-1], "note")

    def test_calls_the_stop_kept_from_starting_are_answered_as_not_run(self) -> None:
        first = (
            "from pathlib import Path\nimport time\n"
            "Path('first-started').write_text('x')\n"
            "while True:\n    time.sleep(0.05)"
        )
        second = "from pathlib import Path\nPath('second-ran').write_text('x')"
        ready, release = threading.Event(), threading.Event()
        release.set()
        reply = Reply(
            "text",
            events=tool_events(
                "chat_completions",
                [(0, "first-call", first), (1, "second-call", second)],
                ready,
                release,
            ),
        )
        provider = Provider(lambda _: [reply, text("after")])
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "run two cells").close()
            wait_for(app.workspace / "first-started")
            interrupt(app, session)
            app.idle(session)
            interrupted, refused = results(app, session)
            self.assertIn("interrupted", interrupted)
            self.assertIn("not run", refused)
            self.assertFalse((app.workspace / "second-ran").exists())


if __name__ == "__main__":
    unittest.main()
