"""Honcho memory through the assembled daemon: a turn's transcript reaches a
real Honcho HTTP server through the configured network route after a restart
on the same home, and the kernel's `honcho` binding reads it back in another
session. Ledger, gating, fork, and Discord rules are tested beside the
extension in extensions/honcho/test."""

import json
import unittest
from urllib.parse import urlsplit

from _honcho_support import Honcho
from harness import (
    Albedo,
    Provider,
    conversation,
    exclusive,
    python,
    text,
    wait_until,
)
from network_support import TunnelProxy


@exclusive
class HonchoTests(unittest.TestCase):
    def setUp(self) -> None:
        self.honcho = Honcho()
        self.addCleanup(self.honcho.close)
        port = urlsplit(self.honcho.url).port
        self.proxy = TunnelProxy(targets={"honcho.invalid": ("127.0.0.1", port)})
        self.addCleanup(self.proxy.close)
        self.replies = []
        self.provider = Provider(
            lambda _: self.replies.pop(0) if self.replies else text("Understood.")
        )
        self.addCleanup(self.provider.close)

    def configure(self, app: Albedo, *, enabled: bool = True) -> None:
        app.write_extensions(
            {
                "enabled": {"honcho": enabled, "discord": False},
                "network": {
                    "proxies": {"test": self.proxy.url},
                    "services": {"honcho": "test"},
                },
                "honcho": {
                    "endpoint": "http://honcho.invalid",
                    "workspace": "fixture",
                    "humanPeer": "person",
                    "assistantPeer": "albedo",
                },
            }
        )
        app.store_secrets("honcho", {"apiKey": "fixture-key"})

    def select(self, app: Albedo, session: str, choice: bool | None) -> None:
        app.patch_session(session, {"selection": {"extensions": {"honcho": choice}}})
        app.api(f"/sessions/{session}/reload", {"target": "session"}).close()

    def test_committed_conversation_survives_restart_and_informs_another_session(
        self,
    ) -> None:
        self.honcho.offline.set()
        self.honcho.lose_next_receipt = True

        def enable_default(app: Albedo) -> None:
            self.configure(app)
            self.honcho.offline.clear()

        with Albedo(
            self.provider,
            prepare=lambda app: self.configure(app, enabled=False),
            protocol="responses",
        ) as app:
            first = app.session()
            app.prompt(first, "Before enrollment.").close()
            app.idle(first)
            self.select(app, first, True)
            app.prompt(first, "I prefer narrow diffs.").close()
            app.idle(first)
            self.assertTrue(self.honcho.attempted.wait(30), "no Honcho write attempted")
            app.patch_session(first, {"name": "Memory example"})
            app.restart(prepare=enable_default)
            wait_until(
                lambda: len(self.honcho.messages) >= 2, 30, "no catch-up after restart"
            )
            self.assertEqual(
                [(m["peer_id"], m["content"]) for m in self.honcho.messages],
                [("person", "I prefer narrow diffs."), ("albedo", "Understood.")],
            )
            second = app.session()
            self.select(app, second, False)
            private_request = len(self.provider.requests)
            app.prompt(second, "A private turn.").close()
            app.idle(second)
            request = self.provider.requests[private_request]["request"]
            self.assertNotIn("Prefers narrow diffs.", json.dumps(conversation(request)))
            self.select(app, second, None)
            before = len(self.provider.requests)
            # Peer chat can spend longer generating its answer than connecting.
            self.honcho.chat_delay = 4
            self.replies.append(python('print(await honcho.ask("What do I prefer?"))'))
            app.prompt(second, "What kind of diffs do I prefer?").close()
            app.idle(second)
            request = self.provider.requests[before]["request"]
            self.assertIn("Prefers narrow diffs.", json.dumps(conversation(request)))
            tool_results = [
                entry
                for entry in app.history(second)["items"]
                if entry["kind"] == "tool_result"
            ]
            self.assertIn("Prefers narrow diffs.", json.dumps(tool_results))
            self.honcho.chat_delay = 0
            wait_until(
                lambda: len(self.honcho.messages) >= 4,
                30,
                "second session did not sync",
            )
            self.assertEqual(
                [m["content"] for m in self.honcho.messages[2:]],
                ["What kind of diffs do I prefer?", "Understood."],
            )
            self.replies.append(python("print(await honcho.status())"))
            app.prompt(second, "Status check.").close()
            app.idle(second)
            tool_results = [
                entry
                for entry in app.history(second)["items"]
                if entry["kind"] == "tool_result"
            ]
            self.assertIn("'workspace': 'fixture'", json.dumps(tool_results))
            self.assertIn("'enrolled': True", json.dumps(tool_results))
            self.assertIn("'paused': None", json.dumps(tool_results))

            question = "What did the user ask me to test in this session?"
            for session in (first, second):
                with app.api(f"/extensions/honcho/sessions/{session}") as response:
                    remote = json.load(response)["status"]["remote_session"]
                self.replies.append(python(f"print(await honcho.ask({question!r}))"))
                app.prompt(session, question).close()
                app.idle(session)
                self.assertEqual(self.honcho.chats[-1], ("person", question, remote))
