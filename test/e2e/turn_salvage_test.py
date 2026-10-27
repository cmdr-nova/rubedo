"""What a stopped or broken turn leaves in the transcript: the text and
thinking it streamed, a result for every call nothing answered, and a note
saying where it ended, which the next request carries too."""

import json
import threading
import time
import unittest

from harness import Albedo, Provider, Reply, python, text
from tool_progress_test import tool_events


def delta(value, thinking=False):
    return {
        "id": "fixture",
        "choices": [
            {
                "index": 0,
                "delta": {"reasoning_content" if thinking else "content": value},
                "finish_reason": None,
            }
        ],
    }


def interrupt(app, session):
    with app.api(f"/sessions/{session}?tail=0") as response:
        state = json.load(response)
    app.api(
        f"/sessions/{session}/interrupt",
        {
            "run_id": state["status"]["run_id"],
            "through_input_order": state["input_order"],
        },
    ).close()


def wait_for(path, seconds=20):
    deadline = time.monotonic() + seconds
    while not path.exists():
        if time.monotonic() > deadline:
            raise AssertionError(f"{path} never appeared")
        time.sleep(0.02)


def history(app, session):
    """(kind, text of the item's content) for every history item."""
    return [
        (item["kind"], json.dumps(item["content"]))
        for item in app.history(session)["items"]
    ]


def results(app, session):
    return [text for kind, text in history(app, session) if kind == "tool_result"]


def messages(provider):
    return [
        (message["role"], message.get("content") or "")
        for message in provider.requests[-1]["request"]["messages"]
    ]


def reasoning(text):
    return (
        "<system-note>Your reasoning before this response was cut off, "
        f"which the user did not see:\n{text}</system-note>"
    )


class TurnSalvageTest(unittest.TestCase):
    def test_a_stop_keeps_streamed_thinking_and_text_for_the_next_turn(self):
        release = threading.Event()
        self.addCleanup(release.set)
        streamed = threading.Event()

        def response():
            yield delta("weighing the options", True)
            yield delta("partial visible answer")
            streamed.set()
            release.wait(30)
            yield delta(" never shown")

        provider = Provider(lambda _: [Reply("text", events=response()), text("ok")])
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "think for a while").close()
            self.assertTrue(streamed.wait(20))
            time.sleep(0.3)
            interrupt(app, session)
            release.set()
            app.idle(session)
            kinds = history(app, session)
            self.assertEqual(
                [kind for kind, _ in kinds], ["user", "thinking", "assistant", "note"]
            )
            self.assertIn("weighing the options", kinds[1][1])
            self.assertIn("partial visible answer", kinds[2][1])
            self.assertIn("The user stopped this response here.", kinds[3][1])

            app.prompt(session, "go on").close()
            app.idle(session)
            sent = messages(provider)
            thought = sent.index(("user", reasoning("weighing the options")))
            self.assertEqual(sent[thought + 1], ("assistant", "partial visible answer"))
            self.assertIn(
                (
                    "user",
                    "<system-note>The user stopped this response here.</system-note>",
                ),
                sent,
            )

    def test_a_cell_that_outlives_the_stop_still_gets_a_result(self):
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

    def test_calls_the_stop_kept_from_starting_are_answered_as_not_run(self):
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

    def test_a_stream_that_breaks_after_output_resumes_from_it(self):
        def broken():
            yield delta("first thoughts", True)
            yield delta("half an ans")
            raise ConnectionResetError("scripted provider stream broke")

        provider = Provider(
            lambda _: [Reply("text", events=broken()), text("finished answer")]
        )
        with Albedo(provider) as app:
            session = app.session()
            app.prompt(session, "answer me").close()
            app.idle(session)
            self.assertEqual(len(provider.requests), 2)
            sent = messages(provider)
            thought = sent.index(("user", reasoning("first thoughts")))
            self.assertEqual(sent[thought + 1], ("assistant", "half an ans"))
            role, note = sent[thought + 2]
            self.assertEqual(role, "user")
            self.assertIn("Continue from where it stopped", note)
            kinds = history(app, session)
            self.assertEqual(
                [kind for kind, _ in kinds],
                ["user", "thinking", "assistant", "note", "assistant"],
            )
            self.assertIn("half an ans", kinds[2][1])
            self.assertIn("finished answer", kinds[4][1])


if __name__ == "__main__":
    unittest.main()
