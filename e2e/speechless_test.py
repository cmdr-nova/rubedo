"""`end_turn` and `no_reply` called from a real cell end a multi-cell turn
cleanly without the silent-turn nudge, unless the cell has output to return.

The nudge itself (asked once, never kept, an error when silent twice) is
checked in process by apps/albedo/test/albedo/session/turn_transcript_test.gleam.
"""

import base64
import json
import unittest
from collections.abc import Callable
from typing import Any

from _imagegen_support import png
from harness import Albedo, Provider, Reply, cell_result, python, text

NUDGE = "your previous response ended with no reply and no tool call"


def nudged(request: dict[str, Any]) -> bool:
    return NUDGE in json.dumps(request["input"][-1])


class SpeechlessTurnTest(unittest.TestCase):
    def run_turn(
        self, script: Callable[[dict[str, Any]], Reply]
    ) -> tuple[list[dict[str, Any]], str, list[str]]:
        provider = Provider(script)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            app.prompt(session, "what now").close()
            snapshot = app.idle(session)
            history = json.dumps(app.history(session))
        errors = [
            line["text"]
            for line in snapshot["activity"]["lines"]
            if line["kind"] == "error"
        ]
        return provider.requests, history, errors

    def test_end_turn_and_no_reply_finish_multi_cell_turns_cleanly(self) -> None:
        for call in ("await end_turn('done')", "await no_reply('alias')"):
            with self.subTest(call=call):

                def script(request: dict[str, Any], call: str = call) -> Reply:
                    last = request["input"][-1]
                    if last.get("type") == "function_call_output":
                        return python(f"assert step_one == 1\n{call}")
                    return python("step_one = 1\nprint('STEP_ONE')")

                requests, history, errors = self.run_turn(script)
                self.assertEqual(len(requests), 2)
                self.assertIn("STEP_ONE", history)
                self.assertNotIn(NUDGE, json.dumps(requests))
                self.assertNotIn(NUDGE, history)
                self.assertEqual(errors, [])

    def test_refusal_delivers_cell_output_and_media_to_the_provider(self) -> None:
        picture = png(2, 3)

        def script(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("type") == "function_call_output":
                return text("Read the cell result.")
            return python(
                "import sys\n"
                "print('printed output')\n"
                "_ = sys.stderr.write('stderr output\\n')\n"
                f"show_media({picture!r})\n"
                "await end_turn()"
            )

        requests, _, _ = self.run_turn(script)
        self.assertEqual(len(requests), 2)
        tool_output = requests[-1]["request"]["input"][-1]
        self.assertEqual(tool_output["type"], "function_call_output")
        message, image = tool_output["output"]
        self.assertEqual(message["type"], "input_text")
        result = cell_result(message["text"])
        self.assertEqual(result["status"], "error")
        self.assertTrue(result["output"].startswith("printed output\nstderr output\n"))
        self.assertIn(
            (
                "end_turn cannot run when the cell has stdout/stderr output or "
                "attached media"
            ),
            result["output"],
        )
        self.assertEqual(image["type"], "input_image")
        self.assertEqual(
            image["image_url"],
            "data:image/png;base64," + base64.b64encode(picture).decode(),
        )

    def test_force_ends_turn_without_sending_cell_result(self) -> None:
        picture = png(2, 3)
        for name in ("end_turn", "no_reply"):
            with self.subTest(name=name):

                def script(request: dict[str, Any], name: str = name) -> Reply:
                    if request["input"][-1].get("type") == "function_call_output":
                        return text("Unexpected extra step.")
                    return python(
                        "print('STEP_' + 'FORCED')\n"
                        f"show_media({picture!r})\n"
                        f"await {name}(force=True)"
                    )

                requests, history, errors = self.run_turn(script)
                self.assertEqual(len(requests), 1)
                self.assertIn("STEP_FORCED", history)
                self.assertEqual(errors, [])


if __name__ == "__main__":
    unittest.main()
