"""Exercise the selected Honcho extension through a restart and a second session."""

import json
import unittest
from typing import Any
from urllib.parse import urlsplit

from _honcho_support import Honcho
from discord_fake_support import FakeDiscord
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

    def configure(
        self, app: Albedo, *, enabled: bool = True, discord: FakeDiscord | None = None
    ) -> None:
        if discord is not None:
            app.env["ALBEDO_DISCORD_API"] = discord.api_url
        app.write_extensions(
            {
                "enabled": {"honcho": enabled, "discord": discord is not None},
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

    def test_ask_only_creates_a_missing_session_before_first_delivery(self) -> None:
        with Albedo(self.provider, prepare=self.configure, protocol="responses") as app:
            session = app.session()

            def ask() -> str:
                self.replies.append(
                    python('print("answered", await honcho.ask("Recall this session"))')
                )
                app.prompt(session, "Ask Honcho.").close()
                app.idle(session)
                results = [
                    entry
                    for entry in app.history(session)["items"]
                    if entry["kind"] == "tool_result"
                ]
                return json.dumps(results[-1])

            self.assertIn("answered", ask())

            def delivered() -> bool:
                with app.api(f"/extensions/honcho/sessions/{session}") as response:
                    status = json.load(response)["status"]
                return bool(status["last_delivery_ms"]) and status["pending"] == 0

            wait_until(delivered, 30, "initial delivery did not drain")
            self.honcho.delete_session(self.honcho.chats[-1][2])
            attempts = len(self.honcho.chats)
            self.assertIn("HTTP 404", ask())
            self.assertEqual(len(self.honcho.chats), attempts + 1)

    def select(self, app: Albedo, session: str, choice: bool | None) -> None:
        app.patch_session(session, {"selection": {"extensions": {"honcho": choice}}})
        app.api(f"/sessions/{session}/reload", {"target": "session"}).close()

    def test_fork_copies_only_confirmed_prefix_even_when_parent_is_offline(
        self,
    ) -> None:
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

            def fork_at_checkpoint(source: str) -> tuple[str, str]:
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

    def test_default_off_revokes_queued_work_before_default_on_again(self) -> None:
        self.honcho.offline.set()
        with Albedo(self.provider, prepare=self.configure, protocol="responses") as app:
            session = app.session()
            app.prompt(session, "Queued under the old default.").close()
            app.idle(session)
            self.assertTrue(self.honcho.attempted.wait(30), "no inherited delivery")

            # No prompt or selection edit while the default is off. The worker
            # must still retire the old delivery grant across both restarts.
            app.restart(prepare=lambda app: self.configure(app, enabled=False))

            def enable_default(app: Albedo) -> None:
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

    def test_chat_while_the_live_default_is_off_stays_out_of_honcho(self) -> None:
        with Albedo(self.provider, prepare=self.configure, protocol="responses") as app:
            session = app.session()
            app.prompt(session, "Before opt-out.").close()
            app.idle(session)

            def delivered() -> bool:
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

    def test_discord_owner_memory_requires_opt_in_and_current_attachment_binding(
        self,
    ) -> None:
        discord = FakeDiscord()
        self.addCleanup(discord.stop)
        owner = discord.add_user("100000000000000010", "owner")
        with Albedo(
            self.provider,
            prepare=lambda app: self.configure(app, discord=discord),
            protocol="responses",
        ) as app:
            session = app.session()
            route = f"/extensions/honcho/sessions/{session}"
            app.prompt(session, "I prefer narrow diffs.").close()
            app.idle(session)
            wait_until(
                lambda: len(self.honcho.messages) == 2, 30, "operator memory sync"
            )
            with app.api(
                "/extensions/discord/bots",
                {
                    "session_id": session,
                    "name": "persistent",
                    "token": discord.token,
                    "owner_id": owner["id"],
                },
            ) as response:
                json.load(response)

            def status() -> dict[str, Any]:
                with app.api(route) as response:
                    return json.load(response)["status"]

            def setting(value: bool | None) -> None:
                path = "/settings/extension_settings"
                with app.api(path) as response:
                    json.load(response)
                    etag = response.headers["ETag"]
                with app.api(
                    path,
                    {"values": {"honcho": {"allowDiscordOwnerMemory": value}}},
                    method="PATCH",
                    headers={"If-Match": etag},
                ) as response:
                    json.load(response)

            def ask(query: str) -> str:
                self.replies.append(
                    python(f'print("OwnerAnswer", await honcho.ask({query!r}))')
                )
                app.prompt(session, "Run the explicit owner-memory probe.").close()
                app.idle(session)
                results = [
                    entry
                    for entry in app.history(session)["items"]
                    if entry["kind"] == "tool_result"
                ]
                return json.dumps(results[-1])

            self.assertIn("disabled", status()["paused"])
            self.assertIn("disabled", ask("default-denied"))
            self.assertFalse(
                any(query == "default-denied" for _, query, _ in self.honcho.chats)
            )
            setting(True)
            self.assertIn("bind", status()["paused"])
            app.api(route, {"action": "bind"}).close()
            self.assertIsNone(status()["paused"])
            self.assertIn("Prefers narrow diffs.", ask("explicit-opt-in"))
            self.assertTrue(
                any(
                    peer == "person" and query == "explicit-opt-in" and remote
                    for peer, query, remote in self.honcho.chats
                )
            )
            app.prompt(session, "Opted-in operator transcript.").close()
            app.idle(session)
            wait_until(
                lambda: any(
                    row["peer_id"] == "person"
                    and row["content"] == "Opted-in operator transcript."
                    for row in self.honcho.messages
                ),
                30,
                "opted-in transcript export",
            )
            app.restart()
            self.assertIn("Prefers narrow diffs.", ask("persisted-opt-in"))
            setting(False)
            self.assertIn("disabled", status()["paused"])
            self.assertIn("disabled", ask("live-opt-out"))
            self.assertFalse(
                any(query == "live-opt-out" for _, query, _ in self.honcho.chats)
            )
            setting(None)
            self.assertIn("disabled", status()["paused"])
            setting(True)
            self.select(app, session, False)
            self.assertIn("revoked", status()["paused"])
            self.select(app, session, True)
            self.assertIsNone(status()["paused"])

    def test_discord_recall_is_scoped_to_its_sender_and_reply_channel(self) -> None:
        discord = FakeDiscord()
        self.addCleanup(discord.stop)
        ana = discord.add_user("100000000000000010", "ana")
        bob = discord.add_user("100000000000000020", "bob")
        guild, channel = "200000000000000001", "300000000000000001"
        discord.add_guild(guild, "Lab", channels=[{"id": channel, "name": "general"}])
        dm = discord.dm_channel(ana["id"])
        with Albedo(
            self.provider,
            prepare=lambda app: self.configure(app, discord=discord),
            protocol="responses",
        ) as app:
            session = app.session()
            with app.api(
                "/extensions/discord/bots",
                {
                    "session_id": session,
                    "name": "helper",
                    "token": discord.token,
                    "owner_id": ana["id"],
                },
            ) as response:
                route = "/extensions/discord/bots/" + json.load(response)["id"]
            app.api(
                route + "/channels/" + channel,
                {
                    "delivery": "turn",
                    "mentions_only": False,
                    "guild_id": guild,
                    "guild_name": "Lab",
                    "channel_name": None,
                },
                method="PUT",
            ).close()
            discord.wait_for_gateway()

            cases = [
                (dm, ana, "private orchard"),
                (channel, ana, "public apple"),
                (channel, bob, "public pear"),
            ]
            discord.post(discord.dm_channel(bob["id"]), "unapproved DM", author=bob)
            for audience, author, memory in cases:
                discord.post(audience, memory, author=author)
            wait_until(
                lambda: len(self.honcho.messages) >= 3, 30, "Discord memory sync"
            )
            messages = {m["content"]: m["peer_id"] for m in self.honcho.messages}
            self.assertEqual(set(messages), {memory for _, _, memory in cases})
            self.assertEqual(len(set(messages.values())), 3)
            self.assertNotIn("person", messages.values())
            wait_until(
                lambda: "public pear" in json.dumps(self.provider.requests),
                30,
                "last Discord turn did not reach the model",
            )
            app.idle(session)

            self.select(app, session, False)
            disabled = discord.post(channel, "!recall disabled question", author=ana)
            discord.post(channel, "disabled barrier", author=ana)
            wait_until(
                lambda: "disabled barrier" in json.dumps(self.provider.requests),
                30,
                "disabled Discord turn",
            )
            app.idle(session)
            self.select(app, session, None)
            discord.redeliver_message(disabled)

            other_bot = discord.add_user("100000000000000033", "neighbor", bot=True)
            foreign = discord.post(
                channel, "<@100000000000000033> !recall foreign question", author=ana
            )
            discord.post(
                channel,
                "**Honcho recall**\nforeign answer",
                author=other_bot,
                reply_to=foreign,
            )

            # An ambiguous write with no remote receipt must not hold up recall.
            self.honcho.fail_next_write.set()
            discord.post(dm, "Unconfirmed write", author=ana)
            wait_until(
                lambda: not self.honcho.fail_next_write.is_set(),
                30,
                "no ambiguous Discord write",
            )
            for n, (audience, author, memory) in enumerate(cases, 1):
                prompt = f"recall marker {n}"
                source = discord.post(audience, "!recall " + prompt, author=author)
                reply = discord.wait_for_sent(n, timeout=30)[-1]
                self.assertEqual(reply["channel_id"], audience)
                self.assertEqual(reply["message_reference"]["message_id"], source)
                self.assertEqual(
                    reply["content"], "**Honcho recall**\nRemembered: " + memory
                )
                peer, query, remote = self.honcho.chats[-1]
                self.assertEqual((peer, query), (messages[memory], prompt))
                self.assertIsNotNone(remote)

            app.idle(session)
            self.replies.append(
                python(
                    'print("HistoryProbe", [r.content for r in await '
                    'discord.history("general")])'
                )
            )
            app.prompt(session, "Check what the bot can read from general.").close()
            app.idle(session)
            transcript = app.history(session)
            results = json.dumps(
                [row for row in transcript["items"] if row["kind"] == "tool_result"]
            )
            self.assertIn("public apple", results)
            self.assertIn("public pear", results)
            shared = json.dumps([self.provider.requests, transcript])
            self.assertNotIn("Remembered:", shared)
            self.assertNotIn("recall marker", shared)
            self.assertNotIn("foreign question", shared)
            self.assertNotIn("foreign answer", shared)
            self.assertFalse(
                any(q == "disabled question" for _, q, _ in self.honcho.chats)
            )
            # A tool call from the shared session has no Discord audience.
            self.replies.append(python('print(await honcho.ask("Owner probe"))'))
            app.prompt(session, "Run the memory probe").close()
            app.idle(session)
            self.assertFalse(any(q == "Owner probe" for _, q, _ in self.honcho.chats))
