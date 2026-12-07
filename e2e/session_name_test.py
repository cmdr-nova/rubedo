"""A session's name: the model may choose one, the person's own always wins.

Two seams only the daemon has: a kernel's `commands` object names the session
and reads who named it, beside the HTTP configuration and its etag; and the
initial title request gets the person's typed skill mention, not the skill's
expanded instructions. The naming rules themselves (sources, supersession,
generated titles, stops, reloads, agents) are checked in process by
apps/albedo/test/albedo/session/session_naming_model_test.gleam.
"""

import json
import unittest
from typing import Any

from fake_provider import title_input
from harness import (
    Albedo,
    Provider,
    Reply,
    cell_output,
    latest_user,
    python,
    text,
    wait_until,
)


def tool_output(request: dict[str, Any]) -> str | None:
    """What the cell the model just ran printed."""
    last = request["messages"][-1]
    return cell_output(last["content"]) if last.get("role") == "tool" else None


class _NamingCase(unittest.TestCase):
    def snapshot(self, app: Albedo, session: str) -> dict[str, Any]:
        with app.api(f"/sessions/{session}?tail=0") as response:
            return json.load(response)

    def shown(self, app: Albedo, session: str) -> tuple[Any, Any]:
        snap = self.snapshot(app, session)
        return snap["name"], snap["automatic_name"]

    def turn(self, app: Albedo, session: str, prompt: str) -> None:
        app.prompt(session, prompt).close()
        app.idle(session)

    def configuration(self, app: Albedo, session: str) -> str:
        with app.api(f"/sessions/{session}/configuration") as response:
            json.load(response)
            return response.headers["ETag"]

    def patch_config(
        self,
        app: Albedo,
        session: str,
        body: dict[str, Any],
        etag: str | None = None,
    ) -> None:
        app.patch_session(session, body, etag=etag)


class SessionNameTests(_NamingCase):
    def setUp(self) -> None:
        self.outputs: list[str] = []

        def script(request: dict[str, Any]) -> Reply:
            output = tool_output(request)
            if output is not None:
                self.outputs.append(output)
                return text("done")
            prompt = latest_user(request)
            if "name it" in prompt:
                return python(
                    "print(await commands.rename('apple pie recipe'))\n"
                    "print(await commands.rename('apple pie recipe'))"
                )
            if "who named" in prompt:
                return python("print(await commands.rename())")
            if "rename again" in prompt:
                return python(
                    "try:\n"
                    "    await commands.rename('model again')\n"
                    "except CommandsError as error:\n"
                    "    print('REFUSED', error)"
                )
            return text("ok")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

    def test_the_model_names_a_session_and_the_person_outranks_it(self) -> None:
        with Albedo(self.provider) as app:
            session = app.session()
            etag = self.configuration(app, session)

            self.turn(app, session, "tell me about apples")
            self.assertEqual(self.shown(app, session)[0], "tell me about apples")
            self.assertIn("commands.rename", json.dumps(self.provider.requests[0]))
            self.turn(app, session, "who named this")
            self.assertIn("'source': 'automatic'", self.outputs[-1])

            self.turn(app, session, "name it please")
            named, again = self.outputs[-1].split("\n")[:2]
            self.assertIn("'source': 'model'", named)
            self.assertIn("apple pie recipe", again)
            self.assertEqual(self.shown(app, session), ("apple pie recipe",) * 2)

            self.turn(app, session, "now bananas")
            self.assertEqual(self.shown(app, session)[0], "apple pie recipe")

            self.assertEqual(self.configuration(app, session), etag)
            self.turn(app, session, "who named this")
            self.assertIn("'source': 'model'", self.outputs[-1])

            self.patch_config(app, session, {"name": "My name"}, etag)
            self.assertEqual(self.shown(app, session)[0], "My name")
            self.turn(app, session, "rename again")
            self.assertIn("REFUSED", self.outputs[-1])
            self.assertIn("My name", self.outputs[-1])
            self.assertEqual(self.shown(app, session)[0], "My name")
            self.turn(app, session, "who named this")
            self.assertIn("'source': 'user'", self.outputs[-1])

            self.patch_config(app, session, {"name": None})
            self.assertEqual(self.shown(app, session)[0], "apple pie recipe")


class GeneratedTitleTests(_NamingCase):
    def test_title_sees_the_typed_skill_mention_without_its_instructions(self) -> None:
        provider = Provider(lambda _: text("ok"))
        self.addCleanup(provider.close)
        provider.title_script = lambda request: text("Review the uploader")
        with Albedo(provider) as app:
            skill = app.workspace / ".agents/skills/review"
            skill.mkdir(parents=True)
            (skill / "SKILL.md").write_text(
                "---\nname: review\ndescription: Review code.\n---\n"
                "PRIVATE_SKILL_INSTRUCTIONS"
            )
            session = app.session()
            self.turn(app, session, "Check the uploader with $review")
            wait_until(
                lambda: self.snapshot(app, session)["name"] == "Review the uploader",
                10,
                "title missing",
            )
            prompt = title_input(provider.title_requests[0]["request"])
            assert prompt is not None
            self.assertEqual(
                prompt["message"],
                "Check the uploader with $review",
            )
            self.assertNotIn(
                "PRIVATE_SKILL_INSTRUCTIONS", json.dumps(provider.title_requests)
            )
            self.assertIn("PRIVATE_SKILL_INSTRUCTIONS", json.dumps(provider.requests))
