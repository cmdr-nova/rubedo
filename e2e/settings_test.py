"""A settings save reaches loaded sessions only by the paths settings.md names.

Saving, refusing and recovering the settings documents is checked without a
daemon in apps/albedo/test/albedo/settings (settings_model_test,
settings_refusal_test, settings_update_test). This scenario keeps the wiring
from a save to the runtime's sessions, their catalogs and their next request.
"""

import json
import unittest
import urllib.error
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, exclusive, text


class SettingsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(lambda _request: text("ok"))
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    # exclusive: changes daemon-wide extension and capability defaults
    @exclusive
    def test_a_settings_save_reaches_sessions(self) -> None:
        """A save reaches loaded sessions only by the paths settings.md names:
        a declared setting at the session's next request, and a composition
        or capability change once the session reloads, which the needs-reload
        listing asks for. Nothing a save changes prepares a session."""
        instruction, skill = "CAPABILITY_INSTRUCTION_MARKER", "CAPABILITY_SKILL_MARKER"
        (self.app.workspace / "AGENTS.md").write_text(instruction)
        self.write_skill("preference-demo", skill)
        # More loaded sessions than one observation window, so the listing
        # gathers several windows.
        sessions = [self.session] + [self.app.session() for _ in range(3)]
        contexts = [self.turn(session=session) for session in sessions]
        self.assertIn(instruction, contexts[0])
        self.assertIn(skill, contexts[0])
        before = self.read(f"/sessions/{self.session}")

        def pending() -> set[str]:
            return {
                row["id"]
                for row in self.read("/sessions?scope=all&needs_reload=true")["items"]
            }

        def commands() -> set[str]:
            return {row["slash_name"] for row in self.commands()}

        # A group that never feeds composition reports no change.
        ui = self.patch("ui", {"thinking": False})
        self.assertFalse(ui["application"]["composition_changed"])
        self.assertNotIn("needs_reload_count", ui["application"])
        self.assertEqual(pending(), set())

        # A refused default saves nothing.
        extension_file = self.app.home / "extensions.json"
        before_bytes = extension_file.read_bytes()
        with self.assertRaises(urllib.error.HTTPError) as conflict:
            self.patch(
                "extensions", {"defaults": {"coding-lcm": True, "rolling": True}}
            )
        self.assertEqual(conflict.exception.code, 400)
        self.assertEqual(json.load(conflict.exception)["code"], "selection_conflict")
        self.assertEqual(extension_file.read_bytes(), before_bytes)

        # A default every session inherits changes the inventory and the
        # desired composition, and lists the sessions behind it when asked,
        # but prepares or reconfigures none of them.
        self.assertNotIn("extension_inventory", self.read("/server"))
        extensions = self.patch("extensions", {"defaults": {"view": True}})
        self.assertTrue(extensions["application"]["composition_changed"])
        inventory = self.read("/server?include=extensions")["extension_inventory"]
        self.assertTrue(
            next(item for item in inventory if item["id"] == "view")["enabled"]
        )
        after = self.read(f"/sessions/{self.session}")
        self.assertEqual(
            before["configuration_resource"], after["configuration_resource"]
        )
        self.assertEqual(before["kernel"], after["kernel"])
        self.assertEqual(pending(), set(sessions))
        # A reload brings one session up to date; the rest stay listed.
        self.reload(session=sessions[0])
        self.assertEqual(pending(), set(sessions[1:]))

        # A capability default reaches the sessions created after it.
        self.choice("project:AGENTS.md", global_default=True)
        self.choice("preference-demo", kind="skills", global_default=True)
        disabled = self.app.session()
        context = self.turn(session=disabled)
        self.assertNotIn(instruction, context)
        self.assertNotIn(skill, context)

        # A session's own choice leaves its prepared commands alone until it
        # reloads.
        self.choice("preference-demo", kind="skills", enabled=False)
        self.assertIn("/preference-demo", commands())
        self.assertEqual(self.reload()["session"]["state"], "applied")
        self.assertNotIn("/preference-demo", commands())
        self.choice("project:AGENTS.md", enabled=True)
        self.choice("preference-demo", kind="skills", enabled=True)
        self.reload()
        context = self.turn()
        self.assertIn(instruction, context)
        self.assertIn(skill, context)
        self.assertIn("/preference-demo", commands())
        # A null choice inherits the default again, and reaches only this
        # session.
        self.choice("preference-demo", kind="skills", enabled=None)
        self.reload()
        self.assertNotIn("/preference-demo", commands())
        self.assertNotIn(skill, self.turn(session=disabled))
        # As a merge patch, an empty map keeps every choice of its kind and a
        # null one clears them.
        route = f"/sessions/{self.session}/configuration"
        self.choice("preference-demo", kind="skills", enabled=True)
        for patch, left in (({}, 1), (None, 0)):
            self.change(
                {
                    "selection": {"skills": patch},
                    "catalog_revision": self.discovery()["revision"],
                }
            )
            self.assertEqual(len(self.read(route)["selection"]["skills"]), left)

        # A declared setting reaches a loaded session at its next request,
        # without a reload.
        saved = self.patch(
            "extension_settings",
            {"values": {"rolling": {"contextWindowTokens": 120000}}},
        )
        self.assertFalse(saved["application"]["composition_changed"])
        self.turn()
        compaction = self.read(f"/sessions/{self.session}/context")["compaction"]
        self.assertEqual(compaction["input_limit_tokens"], 120000)

    def read(self, path: str) -> dict[str, Any]:
        with self.app.api(path) as response:
            return json.load(response)

    def patch(
        self, group: str, fields: dict[str, Any], *, etag: str | None = None
    ) -> dict[str, Any]:
        route = "/settings/" + group
        if etag is None:
            with self.app.api(route) as response:
                json.load(response)
                etag = response.headers["ETag"]
        with self.app.api(
            route, fields, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response)

    def change(
        self, fields: dict[str, Any], session: str | None = None
    ) -> dict[str, Any]:
        route = f"/sessions/{session or self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        with self.app.api(
            route, fields, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response)

    def discovery(
        self, session: str | None = None, kind: str | None = None
    ) -> dict[str, Any]:
        # One section is one page here; the whole discovery is longer than one.
        query = f"?kind={kind}" if kind else ""
        return self.read(f"/sessions/{session or self.session}/catalog{query}")[
            "discovery"
        ]

    def commands(self) -> list[dict[str, Any]]:
        return self.read(f"/sessions/{self.session}/catalog")["loaded"]["commands"]

    def choice(
        self,
        name: str,
        *,
        kind: str = "instructions",
        enabled: bool | None = False,
        global_default: bool = False,
    ) -> dict[str, Any]:
        catalog = self.discovery(kind=kind)
        row = next(
            row for row in catalog["candidates"] if row["preference_key"] == name
        )
        if global_default:
            return self.patch(
                "capabilities",
                {
                    "catalog_session_id": self.session,
                    "catalog_revision": catalog["revision"],
                    "choices": {row["id"]: enabled},
                },
            )
        return self.change(
            {
                "catalog_revision": catalog["revision"],
                "selection": {kind: {row["id"]: enabled}},
            }
        )

    def reload(self, *, session: str | None = None) -> dict[str, Any]:
        with self.app.api(
            f"/sessions/{session or self.session}/reload", {"target": "session"}
        ) as response:
            return json.load(response)

    def turn(
        self, prompt: str = "inspect settings", *, session: str | None = None
    ) -> str:
        self.app.prompt(session or self.session, prompt).close()
        self.app.idle(session or self.session)
        return json.dumps(self.provider.requests[-1]["request"])

    def write_skill(self, name: str, description: str) -> Path:
        path = self.app.workspace / ".albedo" / "skills" / name / "SKILL.md"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"---\nname: {name}\ndescription: {description}\n---\nbody\n")
        return path


if __name__ == "__main__":
    unittest.main()
