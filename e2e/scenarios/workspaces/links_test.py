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
from scenario_support.memory_support import memory_dir


class Links:
    def __init__(self) -> None:
        self.app: Albedo
        self.provider: Provider
        self.cells: list[str] = []

    def __call__(self, request: dict[str, Any]) -> Reply:
        if request["input"][-1].get("role") == "user" and self.cells:
            return python(self.cells.pop(0))
        return text("ok")

    def cell(self, session: str, code: str) -> dict[str, Any]:
        self.cells.append(code)
        self.app.prompt(session, "run it").close()
        self.app.idle(session)
        results = [
            json.loads(part["value"])
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        assert results[-1]["status"] == "ok", results[-1]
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


def test_linked_workspaces_read_each_other_and_write_their_own() -> None:
    links = Links()
    with Provider(links) as provider, Albedo(provider, protocol="responses") as app:
        links.app, links.provider = app, provider
        laptop, server = app.root / "laptop", app.root / "server"
        laptop.mkdir()
        server.mkdir()
        first = app.session(laptop)
        links.cell(
            first,
            "memory.append('the cache key is the prefix hash')\n"
            "await work.create('ship the picker')",
        )

        app.session(server)
        added = links.merge(server, laptop)
        assert set(added["resource"]["value"]["members"]) == {str(server), str(laptop)}
        group = links.group(server)
        assert set(group["configuration_resource"]["value"]["members"]) == {
            str(server),
            str(laptop),
        }

        # A session opened after the link starts with the linked memory and
        # is told it is linked.
        later = app.session(server)
        read = links.cell(
            later,
            "memory.append('chernobog runs the gate')\n"
            "await work.create('profile the gate')\n"
            "print(memory.grep('cache key'))\n"
            "print(sorted((i.title, i.workspace) for i in await work.list()))",
        )
        assert "[" + str(laptop) + "] memory.md:1: the cache key" in read["output"]
        assert f"('ship the picker', '{laptop}')" in read["output"]
        assert f"('profile the gate', '{server}')" in read["output"]
        request = provider.requests[-1]["request"]
        assert "This workspace is linked with " + str(laptop) in system_prompt(request)
        # Linked memory is part of the notes the conversation opens with.
        assert "the cache key is the prefix hash" in json.dumps(conversation(request))
        assert "the cache key" not in system_prompt(request)
        # Writes stayed where they were made.
        assert links.memory_file(server).read_text() == "chernobog runs the gate\n"
        assert (
            links.memory_file(laptop).read_text()
            == "the cache key is the prefix hash\n"
        )

        # The laptop checkout goes away: it is shown as gone and still read.
        shutil.rmtree(laptop)
        presence = {item["workspace"]: item for item in links.group(server)["presence"]}
        assert presence[str(laptop)]["exists"] is False
        kept = links.cell(later, "print(memory.grep('cache key'))")
        assert "the cache key" in kept["output"]

        # Removing it stops the reads and deletes nothing.
        links.unlink(server, laptop)
        assert links.group(server)["configuration_resource"]["value"]["members"] == [
            str(server)
        ]
        alone = links.cell(
            later,
            "print(memory.grep('cache key'))\n"
            "print([i.title for i in await work.list()])",
        )
        assert "the cache key" not in alone["output"]
        assert "ship the picker" not in alone["output"]
        assert links.memory_file(laptop).exists()
