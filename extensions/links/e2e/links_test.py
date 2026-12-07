"""Linked workspaces: one project in several places.

A workspace linked with another reads that one's memory and work items as
well as its own, while everything it writes is filed under itself. A member
whose folder is gone keeps what it had until the user removes it, and
unlinking deletes nothing. The links, memory and work extensions meet only in
the assembled daemon and kernel. The group ledger, its validators and the
legacy worktree rows are checked without a daemon in
apps/albedo/test/albedo/workspace (links_ledger_test, links_legacy_test), and
the link note each session receives in linked_summaries_test.
"""

import json
import shutil
import unittest
import urllib.parse
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    conversation,
    python,
    system_prompt,
    text,
)
from memory_support import memory_dir


class LinkTests(unittest.TestCase):
    def setUp(self) -> None:
        self.cells: list[str] = []

        def script(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("role") == "user" and self.cells:
                return python(self.cells.pop(0))
            return text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses")
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def cell(self, session: str, code: str) -> dict[str, Any]:
        self.cells.append(code)
        self.app.prompt(session, "run it").close()
        self.app.idle(session)
        results = [
            json.loads(part["value"])
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool_result" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        self.assertEqual(results[-1]["status"], "ok", results[-1])
        return results[-1]

    def group(self, workspace: Path | str) -> dict[str, Any]:
        query = urllib.parse.urlencode({"workspace": str(workspace)})
        with self.app.api(f"/extensions/links/groups?{query}") as response:
            return json.load(response)

    def merge(self, workspace: Path | str, other: Path | str) -> dict[str, Any]:
        group = self.group(workspace)["configuration_resource"]
        other_group = self.group(other)["configuration_resource"]
        with self.app.api(
            group["url"],
            {"other_workspace": str(other), "other_etag": other_group["etag"]},
            headers={"If-Match": group["etag"]},
        ) as response:
            return json.load(response)

    def unlink(self, workspace: Path | str, member: Path | str) -> dict[str, Any]:
        group = self.group(workspace)["configuration_resource"]
        with self.app.api(
            group["url"] + "&" + urllib.parse.urlencode({"member": str(member)}),
            method="DELETE",
            headers={"If-Match": group["etag"]},
        ) as response:
            return json.load(response)

    def memory_file(self, workspace: Path | str) -> Path:
        return memory_dir(self.app.home, str(workspace)) / "memory.md"

    def test_linked_workspaces_read_each_other_and_write_their_own(self) -> None:
        laptop, server = self.app.root / "laptop", self.app.root / "server"
        laptop.mkdir()
        server.mkdir()
        first = self.app.session(laptop)
        self.cell(
            first,
            "memory.append('the cache key is the prefix hash')\n"
            "await work.create('ship the picker')",
        )

        self.app.session(server)
        added = self.merge(server, laptop)
        self.assertEqual(
            set(added["resource"]["value"]["members"]), {str(server), str(laptop)}
        )
        group = self.group(server)
        self.assertEqual(
            set(group["configuration_resource"]["value"]["members"]),
            {str(server), str(laptop)},
        )

        # A session opened after the link starts with the linked memory and
        # is told it is linked.
        later = self.app.session(server)
        read = self.cell(
            later,
            "memory.append('chernobog runs the gate')\n"
            "await work.create('profile the gate')\n"
            "print(memory.grep('cache key'))\n"
            "print(sorted((i.title, i.workspace) for i in await work.list()))",
        )
        self.assertIn(
            "[" + str(laptop) + "] memory.md:1: the cache key", read["output"]
        )
        self.assertIn(f"('ship the picker', '{laptop}')", read["output"])
        self.assertIn(f"('profile the gate', '{server}')", read["output"])
        request = self.provider.requests[-1]["request"]
        self.assertIn(
            "This workspace is linked with " + str(laptop), system_prompt(request)
        )
        # Linked memory is part of the notes the conversation opens with.
        self.assertIn(
            "the cache key is the prefix hash", json.dumps(conversation(request))
        )
        self.assertNotIn("the cache key", system_prompt(request))
        # Writes stayed where they were made.
        self.assertEqual(
            self.memory_file(server).read_text(), "chernobog runs the gate\n"
        )
        self.assertEqual(
            self.memory_file(laptop).read_text(), "the cache key is the prefix hash\n"
        )

        # The laptop checkout goes away: it is shown as gone and still read.
        shutil.rmtree(laptop)
        presence = {item["workspace"]: item for item in self.group(server)["presence"]}
        self.assertEqual(presence[str(laptop)]["exists"], False)
        kept = self.cell(later, "print(memory.grep('cache key'))")
        self.assertIn("the cache key", kept["output"])

        # Removing it stops the reads and deletes nothing.
        self.unlink(server, laptop)
        self.assertEqual(
            self.group(server)["configuration_resource"]["value"]["members"],
            [str(server)],
        )
        alone = self.cell(
            later,
            "print(memory.grep('cache key'))\n"
            "print([i.title for i in await work.list()])",
        )
        self.assertNotIn("the cache key", alone["output"])
        self.assertNotIn("ship the picker", alone["output"])
        self.assertTrue(self.memory_file(laptop).exists())


if __name__ == "__main__":
    unittest.main()
