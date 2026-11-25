"""Exercise the selected Honcho extension through a restart and a second session."""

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
    def setUp(self):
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

    def configure(self, app):
        app.write_extensions(
            {
                "enabled": {"honcho": True},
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

    def configure_session(self, app, session, change):
        path = f"/sessions/{session}/configuration"
        with app.api(path) as response:
            revision = response.headers["ETag"]
        app.api(
            path,
            change,
            method="PATCH",
            headers={"If-Match": revision},
        ).close()

    def enroll(self, app, session=None):
        session = session or app.session()
        self.configure_session(
            app, session, {"selection": {"extensions": {"honcho": True}}}
        )
        app.api(f"/sessions/{session}/reload", {"target": "session"}).close()
        return session

    def test_committed_conversation_survives_restart_and_informs_another_session(self):
        self.honcho.offline.set()
        self.honcho.lose_next_receipt = True
        with Albedo(self.provider, prepare=self.configure, protocol="responses") as app:
            first = app.session()
            app.prompt(first, "Before enrollment.").close()
            app.idle(first)
            self.enroll(app, first)
            app.prompt(first, "I prefer narrow diffs.").close()
            app.idle(first)
            self.assertTrue(self.honcho.attempted.wait(30), "no Honcho write attempted")
            self.configure_session(app, first, {"name": "Memory example"})
            app.restart(prepare=lambda _: self.honcho.offline.clear())
            wait_until(
                lambda: len(self.honcho.messages) >= 2, 30, "no catch-up after restart"
            )
            self.assertEqual(
                [(m["peer_id"], m["content"]) for m in self.honcho.messages],
                [("person", "I prefer narrow diffs."), ("albedo", "Understood.")],
            )
            second = self.enroll(app)
            before = len(self.provider.requests)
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
            wait_until(
                lambda: len(self.honcho.messages) >= 4,
                30,
                "second session did not sync",
            )
            self.assertEqual(
                [m["content"] for m in self.honcho.messages[2:]],
                ["What kind of diffs do I prefer?", "Understood."],
            )
