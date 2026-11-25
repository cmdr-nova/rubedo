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
    operation_id,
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

    def configure(self, app, *, enabled=True):
        app.write_extensions(
            {
                "enabled": {"honcho": enabled},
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

    def select(self, app, session, choice):
        app.patch_session(session, {"selection": {"extensions": {"honcho": choice}}})
        app.api(f"/sessions/{session}/reload", {"target": "session"}).close()

    def test_fork_copies_only_confirmed_prefix_even_when_parent_is_offline(self):
        with Albedo(self.provider, prepare=self.configure, protocol="responses") as app:
            parent = app.session()
            app.prompt(parent, "first prompt").close()
            app.idle(parent)
            wait_until(lambda: len(self.honcho.messages) == 2, 30, "initial sync")

            # Rotate the grant. The remote session and receipts for previously
            # accepted parts still belong to this parent.
            for enabled in (False, True):
                self.select(app, parent, enabled)
            self.honcho.offline.set()
            app.prompt(parent, "checkpoint prompt").close()
            app.idle(parent)

            def fork_at_checkpoint(source):
                checkpoint = next(
                    entry["checkpoint_id"]
                    for entry in app.history(source)["items"]
                    if entry["kind"] == "user"
                    and "checkpoint prompt" in json.dumps(entry)
                )
                branch = operation_id()
                app.api(
                    f"/sessions/{branch}",
                    {
                        "kind": "fork",
                        "source_session_id": source,
                        "checkpoint_id": checkpoint,
                    },
                    method="PUT",
                    headers={"If-None-Match": "*"},
                ).close()
                app.api(f"/sessions/{branch}/reload", {"target": "session"}).close()
                return f"/extensions/honcho/sessions/{branch}", branch

            command, branch = fork_at_checkpoint(parent)
            for _ in range(2):
                app.api(command, {"action": "clone"}).close()
            nested_command, _ = fork_at_checkpoint(branch)
            app.api(nested_command, {"action": "clone"}).close()

            app.restart(prepare=lambda _: self.honcho.offline.clear())
            app.prompt(branch, "new branch text").close()
            app.idle(branch)
            wait_until(
                lambda: len(self.honcho.messages) >= 12,
                40,
                "fork copies did not finish",
            )
            expected = ["first prompt", "Understood.", "checkpoint prompt"]
            for endpoint, fresh in [
                (command, ["new branch text", "Understood."]),
                (nested_command, []),
            ]:
                with app.api(endpoint) as response:
                    remote = json.load(response)["status"]["remote_session"]
                parts = [
                    m
                    for m in self.honcho.messages
                    if m["metadata"]["albedo_source"].startswith(remote + "-")
                ]
                self.assertEqual([m["content"] for m in parts], expected + fresh)
                copied = [
                    m
                    for m in parts
                    if m.get("configuration") == {"reasoning": {"enabled": False}}
                ]
                self.assertEqual(
                    [(m["peer_id"], m["created_at"]) for m in copied],
                    [(m["peer_id"], m["created_at"]) for m in self.honcho.messages[:3]],
                )

    def test_committed_conversation_survives_restart_and_informs_another_session(self):
        self.honcho.offline.set()
        self.honcho.lose_next_receipt = True

        def enable_default(app):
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

    def test_default_off_revokes_queued_work_before_default_on_again(self):
        self.honcho.offline.set()
        with Albedo(self.provider, prepare=self.configure, protocol="responses") as app:
            session = app.session()
            app.prompt(session, "Queued under the old default.").close()
            app.idle(session)
            self.assertTrue(self.honcho.attempted.wait(30), "no inherited delivery")

            # No prompt or selection edit while the default is off. The worker
            # must still retire the old delivery grant across both restarts.
            app.restart(prepare=lambda app: self.configure(app, enabled=False))

            def enable_default(app):
                self.configure(app)
                self.honcho.offline.clear()

            app.restart(prepare=enable_default)
            app.prompt(session, "After re-enrollment.").close()
            app.idle(session)
            wait_until(
                lambda: any(
                    m["content"] == "After re-enrollment." for m in self.honcho.messages
                ),
                30,
                "no delivery after re-enrollment",
            )
            self.assertNotIn(
                "Queued under the old default.",
                [m["content"] for m in self.honcho.messages],
            )

    def test_chat_while_the_live_default_is_off_stays_out_of_honcho(self):
        with Albedo(self.provider, prepare=self.configure, protocol="responses") as app:
            session = app.session()
            app.prompt(session, "Before opt-out.").close()
            app.idle(session)

            def delivered():
                with app.api(f"/extensions/honcho/sessions/{session}") as response:
                    status = json.load(response)["status"]
                return len(self.honcho.messages) == 2 and status["pending"] == 0

            wait_until(delivered, 30, "initial delivery did not drain")

            self.configure(app, enabled=False)
            app.api(f"/sessions/{session}/reload", {"target": "session"}).close()
            app.prompt(session, "Private while disabled.").close()
            app.idle(session)
            self.configure(app)
            app.api(f"/sessions/{session}/reload", {"target": "session"}).close()
            app.prompt(session, "After opt-in.").close()
            app.idle(session)
            wait_until(lambda: len(self.honcho.messages) >= 4, 30, "no new delivery")
            self.assertEqual(
                [row["content"] for row in self.honcho.messages],
                ["Before opt-out.", "Understood.", "After opt-in.", "Understood."],
            )
