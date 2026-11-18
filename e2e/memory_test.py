"""Project memories survive sessions and can be recalled without scanning the workspace."""

import json
import re
import unittest
from datetime import date, timedelta

from harness import Albedo, Provider, python, strip_timestamp, text


class MemoryTests(unittest.TestCase):
    def test_project_memory_and_journal_are_searchable_and_loaded_into_new_sessions(
        self,
    ):
        def script(request):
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
            slug = re.sub(r"[^A-Za-z0-9]", "-", str(workspace))
            root = app.home / "memories" / slug
            self.assertIn(slug, [entry.name for entry in root.parent.iterdir()])
            self.assertEqual(
                (root / "memory.md").read_text(),
                "Prefer narrow adapters for VioletStore.\n\n"
                "VioletStore supports durable receipts\n",
            )
            second = app.session(workspace)
            app.prompt(second, "what do we know?").close()
            app.idle(second)
            sent = provider.requests[-1]["request"]
            self.assertIn("memory.search", sent["instructions"])
            self.assertNotIn("VioletStore", sent["instructions"])
            # The notes open the conversation in the model's own voice, after
            # the system prompt and the workspace context.
            turns = [(item.get("role"), item.get("content")) for item in sent["input"]]
            asked = turns.index(
                (
                    "user",
                    "These are the notes you have written for yourself in this workspace's memory.",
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

    def test_journal_rejects_overflow_without_hiding_earlier_entries(self):
        def script(request):
            last = request["input"][-1]
            if last.get("role") == "user":
                return python(
                    "print(memory.journal('boundary marker'))\n"
                    "try:\n"
                    "    memory.journal('overflow marker')\n"
                    "except Exception as error:\n"
                    "    print(error)\n"
                    "print(memory.grep('boundary marker'))"
                )
            return text("done")

        provider = Provider(script)
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            slug = re.sub(r"[^A-Za-z0-9]", "-", str(app.workspace))
            journal = app.home / "memories" / slug / "journal"
            journal.mkdir(parents=True)
            # Seed every possible local day for this fixture, so the model
            # binding can pick its own date even when the test spans midnight.

            size = 1024 * 1024
            existing = b"x" * (size - len(b"\nboundary marker\n"))
            for offset in (-1, 0, 1):
                day = date.today() + timedelta(days=offset)
                (journal / f"{day}.md").write_bytes(existing)
            session = app.session()
            app.prompt(session, "write journal").close()
            app.idle(session)
            output = next(
                json.loads(part["value"])["output"]
                for entry in app.history(session)["items"]
                if entry["kind"] == "tool_result"
                for part in entry["content"]
                if part["kind"] == "json" and part["field"] == "result"
            )
            self.assertIn("journal file cannot exceed 1 MiB", output)
            self.assertIn(".md:2: boundary marker", output)
            self.assertEqual(
                max(path.stat().st_size for path in journal.iterdir()), size
            )
