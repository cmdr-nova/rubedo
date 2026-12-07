"""An installed extension is discovered before any turn, and enabling or
disabling it reaches the session's running kernel only through a reload.

Discovery reads the installed extensions, and the reload adds or removes the
extension's Python binding in a kernel process the daemon spawned, so only
the assembled daemon has this path. Prompt assembly, pinning, selection,
and compaction strategies are tested in process under apps/albedo/test
(session/prompt_pin_test, composition/selection_test,
session/compaction_turn_test).
"""

import json
import unittest
from typing import Any

from harness import Albedo, Provider, Reply, python, text


def scripted(request: dict[str, Any]) -> Reply:
    messages = request["input"]
    prompt = next(
        (
            str(item.get("content", ""))
            for item in reversed(messages)
            if item.get("role") == "user"
        ),
        "",
    )
    if messages[-1].get("type") == "function_call_output":
        return text("done")
    if "discord status probe" in prompt:
        return python(
            "try:\n"
            "    await discord.status()\n"
            "except DiscordError as error:\n"
            "    assert error.code == 'not_found', error\n"
            "    print('DISCORD_NO_BOT_OK')\n"
            "else:\n"
            "    raise AssertionError('discord.status() must refuse with no bot')\n"
        )
    if "discord binding absence probe" in prompt:
        return python(
            "assert 'discord' not in globals(), 'discord binding survived disable'\n"
            "print('DISCORD_BINDING_ABSENT_OK')"
        )
    return text("ok")


class ExtensionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(scripted)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses")
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.sid = self.app.session()

    def get(self, path: str) -> dict[str, Any]:
        with self.app.api(path) as response:
            return json.load(response)

    def reload(self) -> dict[str, Any]:
        with self.app.api(
            f"/sessions/{self.sid}/reload", {"target": "session"}
        ) as response:
            return json.load(response)

    def change(self, fields: dict[str, Any]) -> None:
        route = f"/sessions/{self.sid}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        self.app.api(route, fields, method="PATCH", headers={"If-Match": etag}).close()

    def snapshot(self) -> dict[str, Any]:
        return self.get(f"/sessions/{self.sid}?tail=0")

    def extensions(self) -> dict[str, Any]:
        return self.snapshot()["selection"]["effective"]["extensions"]

    def probe(self, prompt: str) -> str:
        before = len(self.provider.requests)
        self.app.prompt(self.sid, prompt).close()
        self.app.idle(self.sid)
        requests = [entry["request"] for entry in self.provider.requests[before:]]
        self.assertEqual(len(requests), 2)
        return next(
            item["output"]
            for item in reversed(requests[-1]["input"])
            if item.get("type") == "function_call_output"
        )

    def test_discord_binding_is_discoverable_and_follows_reloads(self) -> None:
        # Native discovery is lazy: before any turn or prepared kernel it
        # already reports Discord's Python module. A managed declaration
        # would only expose that module after preparation, so this fails
        # while Discord is declared that way.
        catalog = self.get(f"/sessions/{self.sid}/catalog?kind=extensions&limit=200")
        discord = next(
            row
            for row in catalog["discovery"]["candidates"]
            if row["kind"] == "extension" and row["preference_key"] == "discord"
        )
        self.assertIn("discord", discord["extension"]["python_modules"])
        self.assertFalse(self.provider.requests)
        self.assertIsNone(catalog["loaded"]["revision"])
        self.assertEqual(self.snapshot()["kernel"]["state"], "none")
        self.assertFalse(self.extensions()["discord"])

        # Saving the choice is desired state only; nothing is loaded yet.
        self.change({"selection": {"extensions": {"discord": True}}})
        self.assertTrue(self.extensions()["discord"])
        pending = self.snapshot()["composition"]
        self.assertFalse(pending["availability"]["discord"], pending)
        self.assertIsNone(pending["loaded_revision"], pending)

        self.assertEqual(self.reload()["session"]["state"], "applied")
        applied = self.snapshot()["composition"]
        self.assertTrue(applied["availability"]["discord"], applied)

        # No bot is configured for this session, so the routed call refuses
        # through the binding as DiscordError with the no-bot error code.
        self.assertIn("DISCORD_NO_BOT_OK", self.probe("discord status probe"))

        # Disabling is likewise saved first and applied only by the reload.
        self.change({"selection": {"extensions": {"discord": False}}})
        self.assertFalse(self.extensions()["discord"])
        self.assertTrue(self.snapshot()["composition"]["availability"]["discord"])
        self.assertEqual(self.reload()["session"]["state"], "applied")
        self.assertFalse(self.snapshot()["composition"]["availability"]["discord"])
        self.assertIn(
            "DISCORD_BINDING_ABSENT_OK", self.probe("discord binding absence probe")
        )
