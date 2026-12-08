"""Worktrees and worktree-backed agents through the real daemon and kernel.

Catches a child whose kernel starts outside its worktree, a worktree handle that
loses its session or paths, and a work item or memory lost when the worktree
goes. Only a real repository, a real daemon and the kernel's `worktrees` and
`agents` bindings together show these.
"""

import json
import os
import subprocess
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    fresh_prompt,
    operation_id,
    python,
    system_prompt,
    text,
)


def run_git(cwd: Path | str, *args: str) -> None:
    subprocess.run(  # noqa: S603
        ["git", *args],  # noqa: S607
        cwd=cwd,
        check=True,
        capture_output=True,
    )


def system_text(request: dict[str, Any]) -> str:
    messages = request.get("messages", [])
    return "\n".join(
        json.dumps(item.get("content", ""))
        for item in messages
        if item.get("role") in ("system", "developer")
    ) + json.dumps(system_prompt(request))


class Worktrees:
    """A repository in the fixture's workspace and the parent session that
    runs cells in it."""

    def __init__(self, app: Albedo, provider: Provider) -> None:
        self.app = app
        self.provider = provider
        self.child_systems: list[str] = []
        self.repo = str(app.workspace)
        run_git(self.repo, "init", "-q", "-b", "main")
        run_git(self.repo, "config", "user.email", "t@example.com")
        run_git(self.repo, "config", "user.name", "t")
        run_git(self.repo, "config", "commit.gpgsign", "false")
        with (app.workspace / "README").open("w") as readme:
            readme.write("hello\n")
        run_git(self.repo, "add", "README")
        run_git(self.repo, "commit", "-q", "-m", "init")
        self.parent = app.session()

    def turn(self, session: str, source: str) -> str:
        """Run `source` as one python cell of `session` and return its output."""
        marker = "worktrees fixture cell " + operation_id()
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            if fresh_prompt(request) == marker:
                return python(source)
            return answer(request)

        self.provider.script = dispatch
        try:
            self.app.prompt(session, marker)
            self.app.idle(session)
        finally:
            self.provider.script = answer
        return self.last_output(session)

    def last_output(self, session: str) -> str:
        result = [
            entry
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool_result"
        ][-1]
        execution = next(
            json.loads(part["value"])
            for part in result["content"]
            if part["kind"] == "json" and part["field"] == "result"
        )
        assert execution["status"] == "ok", execution
        return execution["output"]

    def cell(self, source: str) -> Any:
        model = f"{self.app.profile}/fixture-model"
        prelude = f"MODEL = {model!r}\nawait agents.models()\n"
        return json.loads(self.turn(self.parent, prelude + source))

    def child_probe_script(self, marker: str, source: str) -> None:
        answer = self.provider.script
        self.child_systems.clear()

        def dispatch(request: dict[str, Any]) -> Reply:
            if marker in fresh_prompt(request):
                self.child_systems.append(system_text(request))
                return python(source)
            return answer(request)

        self.provider.script = dispatch

    def spawn_in_worktree(self, argument: str, probe: str) -> dict[str, Any]:
        marker = "worktree child probe " + operation_id()
        self.child_probe_script(marker, probe)
        out = self.cell(
            "import json\nfrom dataclasses import asdict\n"
            "wt = await worktrees.create('kid-tree')\n"
            f"kid = await agents.self.spawn({marker!r}, name='kid', model=MODEL, "
            f"worktree={argument})\n"
            "print(json.dumps(dict(kid=kid.id, wt=wt.id, wt_path=wt.path,\n"
            "  wt_workspace=wt.workspace, repo=wt.repo,\n"
            "  h=asdict(kid.worktree) if kid.worktree else None)))\n"
        )
        self.app.idle(out["kid"], timeout=60)
        return out


def test_a_child_runs_in_its_worktree_and_shares_work_and_memory() -> None:
    with (
        Provider(lambda request: text("ok")) as provider,
        Albedo(provider) as app,
    ):
        worktrees = Worktrees(app, provider)
        probe = (
            "import json, os\n"
            "item = await work.create('filed in the worktree')\n"
            "await memory.append('worktree-memory-note')\n"
            "origin = str(memory.read())\n"
            "print(json.dumps(dict(cwd=os.getcwd(), work=item.id,\n"
            "  origin='parent-origin-note' in origin)))\n"
            "await mail.submit('parent', 'done')\n"
        )
        worktrees.cell("await memory.append('parent-origin-note')\nprint('{}')\n")
        out = worktrees.spawn_in_worktree("wt", probe)
        h = out["h"]
        assert h["id"] == out["wt"]
        assert h["session"] == out["kid"]
        assert h["path"] == out["wt_path"]
        assert h["workspace"] == out["wt_workspace"]
        assert h["repo"] == out["repo"]
        assert h["origin"] and h["kind"] and h["name"] == "kid-tree"
        seen = json.loads(worktrees.last_output(out["kid"]))
        assert os.path.realpath(seen["cwd"]) == os.path.realpath(out["wt_workspace"])
        assert seen["origin"]
        assert any(out["wt"] in text_ for text_ in worktrees.child_systems)

        shared = worktrees.cell(
            "import json\n"
            "items = await work.list()\n"
            "print(json.dumps(dict(titles=[i.title for i in items],\n"
            "  memory='worktree-memory-note' in str(memory.read()))))\n"
        )
        assert "filed in the worktree" in shared["titles"]
        assert shared["memory"]

        after = worktrees.cell(
            "import json\n"
            "await work.create('filed in the main checkout')\n"
            "before = {i.title: i.workspace for i in await work.list()}\n"
            f"await worktrees.remove({out['wt']!r}, force=True)\n"
            "after = {i.title: i.workspace for i in await work.list()}\n"
            "memory_after = 'worktree-memory-note' in str(memory.read())\n"
            "origin_after = 'parent-origin-note' in str(memory.read())\n"
            "print(json.dumps(dict(before=before, after=after,\n"
            "  memory=memory_after, origin=origin_after)))\n"
        )
        assert after["memory"]
        assert after["origin"]
        title = "filed in the worktree"
        assert os.path.realpath(after["before"][title]) == os.path.realpath(
            out["wt_workspace"]
        )
        assert os.path.realpath(after["after"][title]) == os.path.realpath(
            worktrees.repo
        )
        assert "filed in the main checkout" in after["after"]
