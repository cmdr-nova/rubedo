"""A turn whose steps keep calling the same bindings with nearly the same code.

Catches: a model looping across the steps of one turn (each reply fine on its
own) going unnoticed. Only the real loop, kernel and trace together decide
which bindings a step called. When a run of steps is a repeat is checked in
apps/albedo/test/albedo/model_loop/repetition_test.gleam, and the similarity
ratio against difflib by the `similarity` contract.
"""

import unittest
from collections.abc import Sequence
from typing import Any

from harness import Albedo, Provider, Reply, python, text

NOTE = "you may be repeating yourself"


def repeating(step: int) -> str:
    return (
        f"found = await files.find('needle', '.', max_results=5)\n"
        f"print('pass', {step}, len(str(found)))"
    )


class RepetitionTest(unittest.TestCase):
    def run_turn(self, cells: Sequence[str]) -> tuple[list[list[Any]], list[str]]:
        def script(request: dict[str, Any]) -> Reply:
            done = sum(
                1 for item in request["input"] if item.get("type") == "function_call"
            )
            if done < len(cells):
                return python(cells[done])
            return text("done")

        provider = Provider(script)
        try:
            with Albedo(provider, protocol="responses") as app:
                session = app.session()
                app.prompt(session, "find the needle").close()
                app.idle(session)
                history = app.history(session)["items"]
        finally:
            provider.close()
        notes = [
            [
                item["content"]
                for item in entry["request"]["input"]
                if item.get("role") == "user" and NOTE in str(item.get("content"))
            ]
            for entry in provider.requests
        ]
        # The note is a transcript entry, so the user sees it too.
        shown = [
            part["text"]
            for entry in history
            if entry["kind"] == "note"
            for part in entry["content"]
            if part["kind"] == "text" and NOTE in part["text"]
        ]
        return notes, shown

    def test_eight_repeating_steps_tell_the_model_and_the_user(self) -> None:
        notes, shown = self.run_turn([repeating(step) for step in range(8)])
        self.assertEqual(len(notes), 9)
        # Only the request after the eighth step carries the note.
        self.assertEqual([bool(found) for found in notes], [False] * 8 + [True])
        self.assertIn("files.find", notes[8][0])
        self.assertTrue(shown, "the user sees no repetition note")

    def test_repeating_syntax_error_steps_still_trigger_the_note(self) -> None:
        notes, shown = self.run_turn(
            [
                f"# attempt {step}\n"
                "src = 'fn main() {}\n'\n"
                "errs = [line[:150] for line ;None]\n"
                for step in range(8)
            ]
        )
        self.assertEqual(len(notes), 9)
        self.assertEqual([bool(found) for found in notes], [False] * 8 + [True])
        self.assertIn("syntax_error", notes[8][0])
        self.assertTrue(shown, "the user sees no repetition note")


if __name__ == "__main__":
    unittest.main()
