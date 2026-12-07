"""Worktrees and worktree-backed agents through the real daemon and kernel.

Catches a child whose kernel starts outside its worktree, a worktree handle that
loses its session or paths, and a work item or memory lost when the worktree
goes. Only a real repository, a real daemon and the kernel's `worktrees` and
`agents` bindings together show these.
"""

import json
import os
import shutil
import subprocess
import unittest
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
    subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True)


def system_text(request: dict[str, Any]) -> str:
    messages = request.get("messages", [])
    return "\n".join(
        json.dumps(item.get("content", ""))
        for item in messages
        if item.get("role") in ("system", "developer")
    ) + json.dumps(system_prompt(request))


class WorktreesTests(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(lambda request: text("ok"))
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.repo = str(self.app.workspace)
        run_git(self.repo, "init", "-q", "-b", "main")
        run_git(self.repo, "config", "user.email", "t@example.com")
        run_git(self.repo, "config", "user.name", "t")
        run_git(self.repo, "config", "commit.gpgsign", "false")
        with (self.app.workspace / "README").open("w") as readme:
            readme.write("hello\n")
        run_git(self.repo, "add", "README")
        run_git(self.repo, "commit", "-q", "-m", "init")
        self.parent = self.app.session()
        self.addCleanup(self.drop_worktrees)

    def drop_worktrees(self) -> None:
        """Delete what a failed test left under the shared daemon's worktree dir."""
        base = os.path.realpath(self.app.home / "wt")
        listing = subprocess.run(
            ["git", "worktree", "list", "--porcelain"],
            cwd=self.repo,
            capture_output=True,
            text=True,
        ).stdout
        for line in listing.splitlines():
            path = os.path.realpath(line.removeprefix("worktree "))
            if line.startswith("worktree ") and path.startswith(base + os.sep):
                shutil.rmtree(path, ignore_errors=True)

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
        self.assertEqual(execution["status"], "ok", execution)
        return execution["output"]

    def cell(self, source: str) -> Any:
        model = f"{self.app.profile}/fixture-model"
        prelude = f"MODEL = {model!r}\nawait agents.models()\n"
        return json.loads(self.turn(self.parent, prelude + source))

    def child_probe_script(self, marker: str, source: str) -> None:
        answer = self.provider.script
        self.child_systems: list[str] = []

        def dispatch(request: dict[str, Any]) -> Reply:
            if marker in fresh_prompt(request):
                self.child_systems.append(system_text(request))
                return python(source)
            return answer(request)

        self.provider.script = dispatch
        self.addCleanup(setattr, self.provider, "script", answer)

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

    def test_a_child_runs_in_its_worktree_and_shares_work_and_memory(self) -> None:
        probe = (
            "import json, os\n"
            "item = await work.create('filed in the worktree')\n"
            "await memory.append('worktree-memory-note')\n"
            "origin = str(memory.read())\n"
            "print(json.dumps(dict(cwd=os.getcwd(), work=item.id,\n"
            "  origin='parent-origin-note' in origin)))\n"
            "await mail.submit('parent', 'done')\n"
        )
        self.cell("await memory.append('parent-origin-note')\nprint('{}')\n")
        out = self.spawn_in_worktree("wt", probe)
        h = out["h"]
        self.assertEqual(h["id"], out["wt"])
        self.assertEqual(h["session"], out["kid"])
        self.assertEqual(h["path"], out["wt_path"])
        self.assertEqual(h["workspace"], out["wt_workspace"])
        self.assertEqual(h["repo"], out["repo"])
        self.assertTrue(h["origin"] and h["kind"] and h["name"] == "kid-tree")
        seen = json.loads(self.last_output(out["kid"]))
        self.assertEqual(
            os.path.realpath(seen["cwd"]), os.path.realpath(out["wt_workspace"])
        )
        self.assertTrue(seen["origin"])
        self.assertTrue(any(out["wt"] in text_ for text_ in self.child_systems))

        shared = self.cell(
            "import json\n"
            "items = await work.list()\n"
            "print(json.dumps(dict(titles=[i.title for i in items],\n"
            "  memory='worktree-memory-note' in str(memory.read()))))\n"
        )
        self.assertIn("filed in the worktree", shared["titles"])
        self.assertTrue(shared["memory"])

        after = self.cell(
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
        self.assertTrue(after["memory"])
        self.assertTrue(after["origin"])
        title = "filed in the worktree"
        self.assertEqual(
            os.path.realpath(after["before"][title]),
            os.path.realpath(out["wt_workspace"]),
        )
        self.assertEqual(
            os.path.realpath(after["after"][title]), os.path.realpath(self.repo)
        )
        self.assertIn("filed in the main checkout", after["after"])


if __name__ == "__main__":
    unittest.main()
