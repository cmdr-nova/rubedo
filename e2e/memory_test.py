"""Project memories survive sessions and can be recalled without scanning the workspace.

The journal's cap (an entry past 1 MiB refused whole, earlier entries kept and
readable) is checked against a model in
apps/albedo/test/albedo/composition/memory_journal_test.gleam."""

import json
import unittest
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    python,
    strip_timestamp,
    system_prompt,
    text,
)
from memory_support import memory_dir


class MemoryTests(unittest.TestCase):
    def test_project_memory_and_journal_are_searchable_and_loaded_into_new_sessions(
        self,
    ) -> None:
        def script(request: dict[str, Any]) -> Reply:
            last = request["input"][-1]
            if last.get("role") == "user" and "save notes" in str(last.get("content")):
                return python(
                    "memory.save('Prefer narrow adapters for VioletStore.\\n')\n"
                    "memory.append('VioletStore supports durable receipts')\n"
                    "memory.journal('Fixed VioletStore receipt replay')\n"
                    "print(memory.read())\n"
                    "print(memory.grep('receipt'))\n"
                    "print(memory.search('receipts'))\n"
                    "print(memory.search('replay'))"
                )
            return text("done")

        provider = Provider(script)
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            workspace = app.root / "MiXeD-workspace"
            workspace.mkdir()
            first = app.session(workspace)
            app.prompt(first, "save notes").close()
            app.idle(first)
            output = next(
                json.loads(part["value"])["output"]
                for entry in app.history(first)["items"]
                if entry["kind"] == "tool_result" and entry["tool"]["name"] == "python"
                for part in entry["content"]
                if part["kind"] == "json" and part["field"] == "result"
            )
            self.assertIn("memory.md:3:", output)
            self.assertRegex(output, r"journal/\d{4}-\d{2}-\d{2}\.md:1:")
            self.assertIn("VioletStore supports durable receipts", output)
            root = memory_dir(app.home, str(workspace))
            self.assertIn(root.name, [entry.name for entry in root.parent.iterdir()])
            self.assertEqual(
                (root / "memory.md").read_text(),
                "Prefer narrow adapters for VioletStore.\n\n"
                "VioletStore supports durable receipts\n",
            )
            second = app.session(workspace)
            app.prompt(second, "what do we know?").close()
            app.idle(second)
            sent = provider.requests[-1]["request"]
            self.assertIn("memory.search", system_prompt(sent))
            self.assertNotIn("VioletStore", system_prompt(sent))
            # The notes open the conversation in the model's own voice, after
            # the system prompt and the workspace context.
            turns = [(item.get("role"), item.get("content")) for item in sent["input"]]
            asked = turns.index(
                (
                    "user",
                    (
                        "These are the notes you have written for yourself in this "
                        "workspace's memory."
                    ),
                )
            )
            role, notes = turns[asked + 1]
            self.assertEqual(role, "assistant")
            self.assertTrue(
                notes.startswith(
                    "<memory.md>\nPrefer narrow adapters for VioletStore."
                ),
                notes,
            )
            self.assertTrue(notes.endswith("</memory.md>"), notes)
            role, asked_msg = turns[asked + 2]
            self.assertEqual(role, "user")
            self.assertEqual(strip_timestamp(asked_msg), "what do we know?")
            other = app.root / "other-workspace"
            other.mkdir()
            isolated = app.session(workspace=other)
            app.prompt(isolated, "what do we know?").close()
            app.idle(isolated)
            self.assertNotIn(
                "VioletStore", json.dumps(provider.requests[-1]["request"])
            )
