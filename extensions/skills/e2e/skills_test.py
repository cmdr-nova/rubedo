"""A workspace skill is discovered, loaded by the person and by the model
through a real kernel, and every load stays recorded across a restart.

The discovery, link, and reload rules are tested in
packages/albedo_sdk/test/albedo_sdk/skill_files_test.gleam, and mention
parsing by the skill_mentions contract. This scenario keeps the journey that
crosses the HTTP input route, the kernel's `skills` and `commands`
bindings, and a daemon restart.
"""

import json
import unittest
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    exclusive,
    operation_id,
    python,
    text,
)


@exclusive
class SkillLoadTests(unittest.TestCase):
    """A skill load is a durable fact of the session: the cell that loaded it
    names it in its trace, a user's slash activation names it in its entry,
    and the session's list of loads survives a restart."""

    def setUp(self) -> None:
        self.codes: list[str] = []
        self.provider = Provider(self.reply)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses")
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.source = self.app.workspace / ".agents/skills/demo/SKILL.md"
        self.source.parent.mkdir(parents=True)
        self.source.write_text("---\nname: demo\ndescription: demo\n---\nDEMO_BODY\n")
        (self.source.parent / "notes.txt").write_text("NOTES")
        self.session = self.app.session()

    def reply(self, request: dict[str, Any]) -> Reply:
        if request["input"][-1].get("type") == "function_call_output":
            return text("done")
        return python(self.codes.pop(0)) if self.codes else text("ok")

    def cell(self, code: str) -> None:
        self.codes.append(code + "\nprint('LOAD_PROBE_OK')")
        self.app.prompt(self.session, "use the demo skill").close()
        self.app.idle(self.session)

    def activate(self, arguments: str) -> None:
        """Runs /demo as the person would, through a skill input."""
        with self.app.api(f"/sessions/{self.session}/catalog?kind=skills") as response:
            discovery = json.load(response)["discovery"]
        candidate = next(r for r in discovery["candidates"] if r["title"] == "demo")
        with self.app.api(
            f"/sessions/{self.session}/inputs/{operation_id()}",
            {
                "kind": "skill",
                "candidate_id": candidate["id"],
                "catalog_revision": discovery["revision"],
                "arguments": arguments,
            },
            method="PUT",
        ):
            pass
        self.app.idle(self.session)

    def traces(self) -> list[dict[str, Any]]:
        return [
            part["trace"]
            for entry in self.app.history(self.session)["items"]
            if entry["kind"] == "tool_result"
            for part in entry["content"]
            if part["kind"] == "trace"
        ]

    def skill_activities(self, trace: dict[str, Any]) -> list[dict[str, Any]]:
        return [a for a in trace["activities"] if a["kind"] == "skill"]

    def loads(self) -> list[dict[str, Any]]:
        path = f"/extensions/skills/loads?session_id={self.session}"
        with self.app.api(path) as response:
            return json.load(response)["items"]

    def glance(self) -> dict[str, Any]:
        with self.app.api(f"/sessions/{self.session}/status") as response:
            glances = json.load(response)["glances"]
        return next(g for g in glances if g["title"] == "skills")

    def test_loads_are_traced_listed_and_survive_a_restart(self) -> None:
        expected = {"scope": "workspace", "source": str(self.source)}
        # a resource, or a later page of SKILL.md, is no load
        self.cell(
            "await skills.read('demo', 'notes.txt')\n"
            "await skills.read('demo', offset=4)"
        )
        self.assertEqual(self.skill_activities(self.traces()[-1]), [])
        self.assertEqual(self.loads(), [])
        # reading SKILL.md from the start loads it, noted once per cell and
        # counted per read; the model's page carries nothing extra
        self.cell(
            "page = await skills.read('demo')\n"
            "assert 'DEMO_BODY' in page.content and 'skill' not in page, page\n"
            "await skills.read('demo')"
        )
        self.assertEqual(
            self.skill_activities(self.traces()[-1]),
            [{"kind": "skill", "target": "demo", "skill": expected}],
        )
        self.cell(
            "activation = await commands.demo()\n"
            "assert activation['scope'] == 'workspace', activation"
        )
        self.assertEqual(
            self.skill_activities(self.traces()[-1]),
            [{"kind": "skill", "target": "demo", "skill": expected}],
        )
        # a user's slash activation names the skill in its own entry
        self.activate("go")

        def user_skill() -> list[dict[str, Any]]:
            return [
                part["value"]
                for entry in self.app.history(self.session)["items"]
                if entry["kind"] == "user"
                for part in entry["content"]
                if part["kind"] == "json" and part["field"] == "skill"
            ]

        self.assertEqual(user_skill(), [{"name": "demo", **expected}])
        self.assertEqual(
            [(row["name"], row["scope"], row["count"]) for row in self.loads()],
            [("demo", "workspace", 4)],
        )
        self.assertEqual(
            [(row["text"], row["badge"]) for row in self.glance()["rows"]],
            [("demo", "workspace")],
        )

        self.app.restart()
        self.assertEqual(len(self.skill_activities(self.traces()[1])), 1)
        self.assertEqual(user_skill(), [{"name": "demo", **expected}])
        self.assertEqual([row["name"] for row in self.loads()], ["demo"])
