"""The Discord bot process against a fake Discord, over its real stdin/stdout protocol.

The daemon end-to-end suite only sees what the bot reports after a whole
session is wired up. This drives albedo_discord.py alone and catches what it
cannot: a reconnect that sends a fresh IDENTIFY instead of RESUME (replaying
or losing messages), a fatal close code that loops forever instead of
exiting, REST messages mislabelled as DMs because they carry no guild_id,
replies lost or mixed up when several requests are in flight, and downloads
that bypass the bot's route or accept untrusted destinations.
"""

import base64
import json
import os
import queue
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from collections.abc import Callable
from pathlib import Path
from typing import Any
from unittest.mock import MagicMock, patch

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "e2e"), str(ROOT / "python")]
import albedo_discord  # noqa: E402
from discord_fake_support import FakeDiscord  # noqa: E402
from network_support import TunnelProxy  # noqa: E402

BOT = ROOT / "python" / "albedo_discord.py"
ALICE = {"id": "100000000000000001", "username": "alice", "global_name": "Alice"}
OTHER_BOT = {"id": "100000000000000002", "username": "otherbot", "bot": True}


class BotProcess:
    def __init__(self, fake: FakeDiscord, proxy: TunnelProxy | None = None) -> None:
        env = dict(os.environ)
        env["ALBEDO_DISCORD_TOKEN"] = fake.token
        env["ALBEDO_DISCORD_API"] = fake.api_url
        env["ALBEDO_OUTBOUND_PROXY"] = json.dumps({"url": proxy.url} if proxy else None)
        self.proc = subprocess.Popen(
            [sys.executable, str(BOT)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=env,
            text=True,
        )
        self.lines: queue.Queue[dict[str, Any]] = queue.Queue()
        self.seen: list[dict[str, Any]] = []
        self.next_id = 0
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self) -> None:
        assert self.proc.stdout is not None
        for line in self.proc.stdout:
            self.lines.put(json.loads(line))

    def take(
        self, match: Callable[[dict[str, Any]], Any], timeout: float = 10
    ) -> dict[str, Any]:
        """The first line (new or already seen) satisfying `match`."""
        for line in self.seen:
            if match(line):
                self.seen.remove(line)
                return line
        deadline = time.monotonic() + timeout
        while True:
            try:
                line = self.lines.get(timeout=max(0.01, deadline - time.monotonic()))
            except queue.Empty:
                raise TimeoutError(f"no matching line; saw {self.seen}") from None
            if match(line):
                return line
            self.seen.append(line)

    def online(self) -> dict[str, Any]:
        return self.take(lambda x: x["type"] == "status" and x["state"] == "online")

    def ask(self, op: str, **fields: Any) -> dict[str, Any]:
        self.next_id += 1
        assert self.proc.stdin is not None
        request = {"id": self.next_id, "op": op, **fields}
        self.proc.stdin.write(json.dumps(request) + "\n")
        self.proc.stdin.flush()
        return self.take(lambda x: x["type"] == "reply" and x["id"] == self.next_id)

    def message(self, backfill: bool = False) -> dict[str, Any]:
        line = self.take(lambda x: x["type"] == "message" and x["backfill"] == backfill)
        return line["message"]

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.kill()
        self.proc.wait(10)


class DiscordMediaTest(unittest.IsolatedAsyncioTestCase):
    async def test_apng_sticker_and_emote_use_the_expected_cdn_assets(self) -> None:
        apng = base64.b64decode(
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACGFjVEwAAAACAAAAAPON"
            "k3AAAAAaZmNUTAAAAAAAAAABAAAAAQAAAAAAAAAAAAEAAQAAVirfMQAAAA1JREFUeJxj"
            "+M/A8B8ABQAB/4mZPR0AAAAaZmNUTAAAAAEAAAABAAAAAQAAAAAAAAAAAAEAAQAAzVk1"
            "5QAAABFmZEFUAAAAAnicY2Bg+P8fAAMCAf/1e6XXAAAAAElFTkSuQmCC"
        )
        png = (
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAF"
            "AAH/iZk9HQAAAABJRU5ErkJggg=="
        )
        with FakeDiscord() as fake:
            channel_id = fake.dm_channel(ALICE["id"])
            message_id = fake.post(
                channel_id,
                "sticker",
                author=ALICE,
                sticker_items=[{"id": "10", "format_type": 2}],
            )
            bot = albedo_discord.Bot(fake.token, fake.api_url, None)
            with patch.object(
                albedo_discord, "download_media", return_value=apng
            ) as cdn:
                reply = await bot.op_media(
                    {
                        "kind": "sticker",
                        "channel_id": channel_id,
                        "message_id": message_id,
                        "asset_id": "10",
                    }
                )
                cdn.assert_called_once_with(
                    "https://cdn.discordapp.com/stickers/10.png", fake.api_url, None
                )
                cdn.reset_mock()
                await bot.op_media(
                    {"kind": "emote", "asset_id": "11", "animated": True}
                )
                cdn.assert_called_once_with(
                    "https://cdn.discordapp.com/emojis/11.webp?animated=false",
                    fake.api_url,
                    None,
                )
        self.assertEqual(reply["data"], png)

    async def test_the_pages_of_one_file_download_it_once(self) -> None:
        """A page burst asks the helper again for the same ref; the download it
        already has answers, so Discord's CDN serves the file once."""
        with FakeDiscord() as fake:
            channel_id = fake.dm_channel(ALICE["id"])
            url = fake.add_asset("/attachments/movie.mov", b"movie")
            message_id = fake.post(
                channel_id,
                "files",
                author=ALICE,
                attachments=[{"id": "10", "url": url, "size": 5}],
            )
            bot = albedo_discord.Bot(fake.token, fake.api_url, None)
            request = {
                "kind": "attachment",
                "channel_id": channel_id,
                "message_id": message_id,
                "asset_id": "10",
            }
            with patch.object(
                albedo_discord, "download_media", return_value=b"movie"
            ) as cdn:
                first = await bot.op_media(request)
                second = await bot.op_media(request)
                cdn.assert_called_once()
        self.assertEqual(first, second)
        self.assertEqual(base64.b64decode(second["data"]), b"movie")

    async def test_attachment_is_bounded_by_metadata_headers_and_body(self) -> None:
        limit = 4
        with FakeDiscord() as fake:
            channel_id = fake.dm_channel(ALICE["id"])
            declared = fake.add_asset("/attachments/metadata", b"small")
            message_id = fake.post(
                channel_id,
                "files",
                author=ALICE,
                attachments=[{"id": "10", "url": declared, "size": limit + 1}],
            )
            bot = albedo_discord.Bot(fake.token, fake.api_url, None)
            with (
                patch.object(albedo_discord, "MAX_MEDIA_BYTES", limit),
                patch.object(
                    albedo_discord,
                    "download_media",
                    side_effect=AssertionError("oversized metadata reached the body"),
                ) as download,
                self.assertRaises(ValueError),
            ):
                await bot.op_media(
                    {
                        "kind": "attachment",
                        "channel_id": channel_id,
                        "message_id": message_id,
                        "asset_id": "10",
                    }
                )
            download.assert_not_called()

        connection = MagicMock()
        with (
            patch.object(albedo_discord, "MAX_MEDIA_BYTES", limit),
            patch.object(
                albedo_discord.albedo_proxy_http,
                "HTTPConnection",
                return_value=connection,
            ),
        ):
            for content_length in (str(limit + 1), None):
                with self.subTest(content_length=content_length):
                    response = MagicMock()
                    response.__enter__.return_value = response
                    response.status = 200
                    response.getheader.return_value = content_length
                    response.read.return_value = b"x" * (limit + 1)
                    connection.getresponse.return_value = response
                    with self.assertRaises(ValueError):
                        albedo_discord.download_media(declared, fake.api_url, None)
                    if content_length is None:
                        response.read.assert_called_once_with(limit + 1)
                    else:
                        response.read.assert_not_called()


class DiscordGatewayTest(unittest.TestCase):
    def setUp(self) -> None:
        self.fake = FakeDiscord(heartbeat_interval_ms=200)
        self.addCleanup(self.fake.stop)
        self.fake.add_guild(
            "200",
            "Guild",
            channels=[
                {"id": "300", "name": "general", "position": 1},
                {"id": "301", "name": "Text", "type": 4, "position": 0},
            ],
            threads=[{"id": "310", "name": "a-thread", "parent_id": "300"}],
            roles=[{"id": "500", "name": "Mod"}],
        )
        self.bot: BotProcess | None = None

    def start(self, proxy: TunnelProxy | None = None) -> BotProcess:
        self.bot = BotProcess(self.fake, proxy)
        self.addCleanup(self.bot.close)
        return self.bot

    def test_connects_and_reports_online_with_user_and_application(self) -> None:
        bot = self.start()
        status = bot.online()
        self.assertEqual(status["user"]["id"], self.fake.bot["id"])
        self.assertEqual(status["user"]["username"], "albedo-bot")
        self.assertEqual(status["application_id"], self.fake.application_id)
        enabled = self.fake.identifies[0]["intents"]
        # bit 11 is guild typing, bit 14 is dm typing.
        for bit in (11, 14):
            self.assertTrue(enabled & (1 << bit))
        self.assertEqual(enabled & ~((1 << 11) | (1 << 14)), 46593)
        self.fake.wait_for(lambda: self.fake.heartbeats > 0, 5, "a heartbeat")

    def test_guild_message_is_normalized_from_the_cache(self) -> None:
        bot = self.start()
        bot.online()
        self.fake.wait_for_gateway()
        bot.ask("guilds")  # GUILD_CREATE is cached before this reply
        first = self.fake.post("300", "earlier", author=ALICE, guild_id="200")
        bot.message()
        self.fake.post(
            "300",
            "hello <@bot>",
            author=OTHER_BOT,
            mentions=[self.fake.bot["id"], ALICE],
            reply_to=first,
            attachments=[
                {
                    "filename": "a.png",
                    "url": "http://x/a.png",
                    "content_type": "image/png",
                    "size": 3,
                }
            ],
            sticker_items=[{"id": "900", "name": "party parrot", "format_type": 4}],
            nick="Other",
        )
        message = bot.message()
        self.assertEqual(message["guild_id"], "200")
        self.assertEqual(message["guild_name"], "Guild")
        self.assertEqual(message["channel_name"], "general")
        self.assertIsNone(message["parent_id"])
        self.assertFalse(message["is_dm"])
        self.assertTrue(message["mentions_me"])
        self.assertEqual(message["reply_to"], first)
        self.assertEqual(message["nick"], "Other")
        self.assertTrue(message["author"]["bot"])
        self.assertEqual(
            [m["username"] for m in message["mentions"]], ["albedo-bot", "alice"]
        )
        self.assertEqual(message["attachments"][0]["filename"], "a.png")
        sticker = {"id": "900", "name": "party parrot", "format_type": 4}
        self.assertEqual(message["sticker_items"], [sticker])
        history = bot.ask("history", channel_id="300", limit=1)["result"]
        self.assertEqual(history[0]["sticker_items"], [sticker])

    def test_mention_ids_render_readable_names(self) -> None:
        bot = self.start()
        bot.online()
        bot.ask("guilds")
        self.fake.post(
            "300",
            "hi <@100000000000000001> <@!100000000000000002>"
            " <@100000000000000001> <@999999999999999999>"
            " <@&500> <@&600> <#300> <#400>",
            author=OTHER_BOT,
            guild_id="200",
            mentions=[ALICE, OTHER_BOT],
        )
        message = bot.message()
        self.assertEqual(
            message["content"],
            "hi <@alice:100000000000000001> <@otherbot:100000000000000002>"
            " <@alice:100000000000000001> <@999999999999999999>"
            " <@&Mod:500> <@&600> <#general:300> <#400>",
        )

    def test_the_bots_own_id_renders_even_without_a_mention(self) -> None:
        bot = self.start()
        bot.online()
        self.fake.post("300", "<@900000000000000001> typed, not pinged", author=ALICE)
        message = bot.message()
        self.assertEqual(
            message["content"],
            "<@albedo-bot:900000000000000001> typed, not pinged",
        )

    def test_history_renders_mentions_the_same_way(self) -> None:
        bot = self.start()
        bot.online()
        bot.ask("guilds")
        self.fake.post(
            "300", "earlier <@100000000000000001>", author=ALICE, mentions=[ALICE]
        )
        self.fake.post(
            "300", "again <@!100000000000000001>", author=ALICE, mentions=[ALICE]
        )
        rows = bot.ask("history", channel_id="300", limit=10)["result"]
        self.assertEqual(
            [row["content"] for row in rows],
            [
                "earlier <@alice:100000000000000001>",
                "again <@alice:100000000000000001>",
            ],
        )

    def test_role_events_keep_role_mentions_current(self) -> None:
        bot = self.start()
        bot.online()
        bot.ask("guilds")
        self.fake.post("300", "who is <@&700>", author=ALICE)
        self.assertEqual(bot.message()["content"], "who is <@&700>")
        self.fake.add_role("200", {"id": "700", "name": "Fresh"})
        self.fake.post("300", "who is <@&700>", author=ALICE)
        self.assertEqual(bot.message()["content"], "who is <@&Fresh:700>")
        self.fake.drop_role("200", "700")
        self.fake.post("300", "who is <@&700>", author=ALICE)
        self.assertEqual(bot.message()["content"], "who is <@&700>")

    def test_thread_message_has_the_parent_channel(self) -> None:
        bot = self.start()
        bot.online()
        bot.ask("guilds")
        self.fake.post("310", "in thread", author=ALICE)
        message = bot.message()
        self.assertEqual(message["parent_id"], "300")
        self.assertEqual(message["channel_name"], "a-thread")
        self.assertFalse(message["mentions_me"])

    def test_thread_system_messages_are_dropped_but_replies_arrive(self) -> None:
        bot = self.start()
        bot.online()
        bot.ask("guilds")
        started = self.fake.post("310", "", author=ALICE, message_type=21, reply_to="1")
        self.fake.post("300", "a-thread", author=ALICE, message_type=18)
        reply = self.fake.post(
            "310", "real", author=ALICE, message_type=19, reply_to=started
        )
        message = bot.message()
        self.assertEqual((message["id"], message["content"]), (reply, "real"))
        history = bot.ask("history", channel_id="310")["result"]
        self.assertEqual([m["id"] for m in history], [reply])
        caught_up = bot.ask("catch_up", channels=[{"channel_id": "300", "after": "0"}])
        self.assertEqual(caught_up["result"], {"messages": 0})

    def test_catch_up_pages_past_a_burst_of_system_messages(self) -> None:
        old = self.fake.post("300", "old", author=ALICE, guild_id="200")
        for _ in range(60):
            self.fake.post("300", "", author=ALICE, message_type=7)
        wanted = [self.fake.post("300", f"real{i}", author=ALICE) for i in range(2)]
        bot = self.start()
        bot.online()
        reply = bot.ask("catch_up", channels=[{"channel_id": "300", "after": old}])
        self.assertEqual(reply["result"], {"messages": 2})
        got = [bot.message(backfill=True) for _ in range(2)]
        self.assertEqual([m["id"] for m in got], wanted)

    def test_dm_arrives_as_a_dm(self) -> None:
        bot = self.start()
        bot.online()
        self.fake.wait_for_gateway()
        channel = self.fake.dm_channel(ALICE["id"])
        self.fake.post(channel, "psst", author=ALICE)
        message = bot.message()
        self.assertTrue(message["is_dm"])
        self.assertIsNone(message["guild_id"])

    def test_send_splits_long_content_and_only_the_first_part_replies(self) -> None:
        bot = self.start()
        bot.online()
        text = "\n".join(["x" * 900] * 5) + "\n" + "y" * 2500
        reply = bot.ask("send", channel_id="300", content=text, reply_to="42")
        self.assertTrue(reply["ok"], reply)
        sent = self.fake.wait_for_sent(len(reply["result"]["ids"]))
        self.assertEqual(reply["result"]["channel_id"], "300")
        self.assertGreaterEqual(len(sent), 4)
        self.assertTrue(all(len(s["content"]) <= 2000 for s in sent))
        self.assertEqual("\n".join(s["content"] for s in sent[:3]).count("x"), 4500)
        self.assertEqual("".join(s["content"] for s in sent[-2:]).count("y"), 2500)
        self.assertEqual(sent[0]["message_reference"]["message_id"], "42")
        self.assertTrue(all(s["message_reference"] is None for s in sent[1:]))
        self.assertEqual(sent[-1]["attachments"], [])

    def test_send_attaches_files_on_the_last_part(self) -> None:
        bot = self.start()
        bot.online()
        with tempfile.TemporaryDirectory() as tmp:
            first = Path(tmp) / "note.txt"
            second = Path(tmp) / "pic.png"
            first.write_text("hello attachment")
            second.write_bytes(b"\x89PNG")
            text = "a" * 1800 + "\n" + "b" * 400
            reply = bot.ask(
                "send",
                channel_id="300",
                content=text,
                reply_to="42",
                files=[str(first), str(second)],
            )
        self.assertTrue(reply["ok"], reply)
        sent = self.fake.wait_for_sent(2)
        self.assertEqual(sent[0]["attachments"], [])
        self.assertEqual(
            [
                (a["filename"], a["content_type"], a["size"])
                for a in sent[1]["attachments"]
            ],
            [("note.txt", "text/plain", 16), ("pic.png", "image/png", 4)],
        )
        self.assertEqual(sent[1]["attachments"][0]["data"], "hello attachment")
        self.assertEqual(
            sent[0]["allowed_mentions"], {"parse": ["users"], "replied_user": True}
        )
        echoed = bot.message()  # the bot's own message comes back from the gateway
        self.assertTrue(echoed["author"]["bot"])

    def test_dm_opens_a_channel_then_sends(self) -> None:
        bot = self.start()
        bot.online()
        reply = bot.ask("dm", user_id=ALICE["id"], content="hi alice")
        self.assertTrue(reply["ok"], reply)
        channel = self.fake.dm_channel(ALICE["id"])
        self.assertEqual(reply["result"]["channel_id"], channel)
        self.assertEqual(self.fake.sent[0]["channel_id"], channel)
        self.assertEqual(self.fake.sent[0]["content"], "hi alice")

    def card(self, bot: BotProcess) -> tuple[str, str]:
        """A posted question card: its DM channel and message."""
        components = [
            {
                "type": 17,
                "components": [
                    {"type": 10, "content": "### Deploy"},
                    {
                        "type": 1,
                        "components": [
                            {
                                "type": 2,
                                "style": 1,
                                "label": "Send",
                                "custom_id": "q:q_1:send",
                            }
                        ],
                    },
                ],
            }
        ]
        reply = bot.ask("card", user_id=ALICE["id"], components=components)
        self.assertTrue(reply["ok"], reply)
        channel = self.fake.dm_channel(ALICE["id"])
        self.assertEqual(
            reply["result"], {"id": reply["result"]["id"], "channel_id": channel}
        )
        return channel, reply["result"]["id"]

    def test_a_card_is_a_components_only_message_that_pings_nobody(self) -> None:
        bot = self.start()
        bot.online()
        channel, message = self.card(bot)
        sent = self.fake.sent[0]
        self.assertEqual((sent["channel_id"], sent["id"]), (channel, message))
        self.assertEqual(sent["flags"], 1 << 15)
        self.assertEqual(sent["content"], "")
        self.assertEqual(sent["allowed_mentions"], {"parse": []})
        self.assertEqual(self.fake.custom_ids(channel, message), ["q:q_1:send"])

    def test_a_click_reaches_the_daemon_and_its_reply_is_the_callback(self) -> None:
        bot = self.start()
        bot.online()
        self.fake.wait_for_gateway()
        channel, message = self.card(bot)
        clicked = self.fake.interact(
            channel, message, "q:q_1:menu:1", ALICE, values=["0", "2"]
        )
        seen = bot.take(lambda x: x["type"] == "interaction")["interaction"]
        self.assertEqual(
            seen,
            {
                "id": clicked,
                "token": f"token-{clicked}",
                "custom_id": "q:q_1:menu:1",
                "values": ["0", "2"],
                "text": "",
                "user_id": ALICE["id"],
            },
        )
        redrawn = [{"type": 10, "content": "picked"}]
        reply = bot.ask(
            "interaction_reply",
            interaction_id=seen["id"],
            token=seen["token"],
            response={"type": 7, "data": {"flags": 1 << 15, "components": redrawn}},
        )
        self.assertEqual(reply, {**reply, "ok": True, "result": {"late": False}})
        self.assertEqual(self.fake.callbacks[0]["type"], 7)
        self.assertEqual(self.fake.card_text(channel, message), "picked")

    def test_a_modal_submit_carries_the_text_typed(self) -> None:
        bot = self.start()
        bot.online()
        self.fake.wait_for_gateway()
        channel, message = self.card(bot)
        self.fake.interact(
            channel, message, "q:q_1:text:0", ALICE, text="in the label wrapper"
        )
        seen = bot.take(lambda x: x["type"] == "interaction")["interaction"]
        self.assertEqual(seen["custom_id"], "q:q_1:text:0")
        self.assertEqual(seen["text"], "in the label wrapper")
        self.assertEqual(seen["values"], [])

    def test_a_click_the_daemon_is_slow_on_is_acknowledged_then_edited(self) -> None:
        # Discord fails an interaction left unanswered for three seconds, and
        # the person sees "This interaction failed" on a click that worked.
        bot = self.start()
        bot.online()
        self.fake.wait_for_gateway()
        channel, message = self.card(bot)
        clicked = self.fake.interact(channel, message, "q:q_1:send", ALICE)
        seen = bot.take(lambda x: x["type"] == "interaction")["interaction"]
        self.fake.wait_for(
            lambda: len(self.fake.callbacks) == 1, 6, "the helper's own acknowledgement"
        )
        self.assertEqual(self.fake.callbacks[0], {"id": clicked, "type": 6})
        settled = [{"type": 10, "content": "answered here"}]
        reply = bot.ask(
            "interaction_reply",
            interaction_id=seen["id"],
            token=seen["token"],
            response={"type": 7, "data": {"flags": 1 << 15, "components": settled}},
        )
        self.assertEqual(reply["result"], {"late": True}, reply)
        # One callback only: a second would be refused as already acknowledged.
        self.assertEqual(len(self.fake.callbacks), 1)
        self.assertEqual(self.fake.edits[0]["via"], "webhook")
        self.assertEqual(self.fake.card_text(channel, message), "answered here")

    def test_a_card_redraws_in_place_and_a_deleted_one_is_reported_gone(self) -> None:
        bot = self.start()
        bot.online()
        channel, message = self.card(bot)
        settled = [{"type": 10, "content": "answered in the terminal"}]
        reply = bot.ask(
            "edit_card", channel_id=channel, message_id=message, components=settled
        )
        self.assertEqual(reply["result"], {"gone": False}, reply)
        self.assertEqual(
            self.fake.card_text(channel, message), "answered in the terminal"
        )
        self.assertEqual(self.fake.edits[0]["flags"], 1 << 15)
        reply = bot.ask(
            "edit_card", channel_id=channel, message_id="1", components=settled
        )
        self.assertEqual(reply["result"], {"gone": True}, reply)

    def test_history_guilds_user_and_react(self) -> None:
        bot = self.start()
        bot.online()
        self.fake.wait_for_gateway()
        ids = [self.fake.post("300", f"m{i}", author=ALICE) for i in range(5)]
        bot.ask("guilds")
        history = bot.ask("history", channel_id="300", limit=3)["result"]
        self.assertEqual([m["content"] for m in history], ["m2", "m3", "m4"])
        self.assertFalse(history[0]["is_dm"])
        self.assertEqual(history[0]["channel_name"], "general")
        before = bot.ask("history", channel_id="300", limit=10, before=ids[2])["result"]
        self.assertEqual([m["content"] for m in before], ["m0", "m1"])

        guilds = bot.ask("guilds")["result"]
        self.assertEqual(guilds[0]["name"], "Guild")
        self.assertEqual(
            [c["name"] for c in guilds[0]["channels"]], ["Text", "general"]
        )
        self.assertEqual(guilds[0]["channels"][1]["type"], 0)

        user = bot.ask("user", user_id=ALICE["id"])["result"]
        self.assertEqual(user["username"], "alice")
        missing = bot.ask("user", user_id="1")
        self.assertFalse(missing["ok"])
        self.assertIn("HTTP 404", missing["error"])

        self.assertTrue(
            bot.ask("react", channel_id="300", message_id=ids[0], emoji="👍")["ok"]
        )
        self.assertEqual(self.fake.wait_for_reaction()[0]["emoji"], "👍")

    def test_attachment_lookup_redirects_proxy_and_refuses_untrusted_hosts(
        self,
    ) -> None:
        proxy = TunnelProxy(
            "http", targets={"127.0.0.1": ("127.0.0.1", self.fake.port)}
        )
        self.addCleanup(proxy.close)
        body = b"discord bytes\x00\xff"
        self.fake.add_asset("/attachments/final", body)
        selected = self.fake.add_asset(
            "/attachments/selected",
            b"",
            status=307,
            headers={"Location": "/attachments/final?signature=fresh"},
        )
        untrusted = "http://other.invalid/attachments/file"
        redirected = self.fake.add_asset(
            "/attachments/redirect",
            b"",
            status=302,
            headers={"Location": untrusted},
        )
        message_id = self.fake.post(
            "300",
            "files",
            author=ALICE,
            attachments=[
                {"id": "10", "url": "https://example.invalid"},
                {"id": "11", "url": selected},
                {"id": "12", "url": untrusted},
                {"id": "13", "url": redirected},
            ],
        )
        bot = self.start(proxy)
        bot.online()
        start = len(proxy.requests)
        request = {"kind": "attachment", "channel_id": "300", "message_id": message_id}
        reply = bot.ask(
            "media", **request, asset_id="11", url="https://ignored.invalid"
        )
        self.assertTrue(reply["ok"], reply)
        self.assertEqual(base64.b64decode(reply["result"]["data"]), body)
        self.assertIn(
            ("GET", f"/channels/300/messages/{message_id}"), self.fake.requests
        )
        self.assertEqual(proxy.requests[start:], [("127.0.0.1", self.fake.port)] * 3)
        self.assertEqual(
            [target for target, _ in self.fake.asset_requests],
            ["/attachments/selected", "/attachments/final?signature=fresh"],
        )
        self.assertTrue(
            all(
                "authorization" not in headers
                for _, headers in self.fake.asset_requests
            )
        )

        for asset_id in ("10", "12", "13"):
            with self.subTest(asset_id=asset_id):
                self.assertFalse(bot.ask("media", **request, asset_id=asset_id)["ok"])
        self.assertFalse(bot.ask("media", **request, asset_id="14", url=selected)["ok"])
        self.assertNotIn(("other.invalid", 80), proxy.requests)
        self.assertNotIn(("example.invalid", 443), proxy.requests)
        self.assertEqual(
            [target for target, _ in self.fake.asset_requests],
            [
                "/attachments/selected",
                "/attachments/final?signature=fresh",
                "/attachments/redirect",
            ],
        )

        proxy.reject = True
        start = len(self.fake.requests)
        self.assertFalse(bot.ask("media", **request, asset_id="11")["ok"])
        self.assertEqual(len(self.fake.requests), start)
        self.assertEqual(len(self.fake.asset_requests), 3)

    def test_stickers_require_message_membership_and_cdn_assets_use_the_proxy(
        self,
    ) -> None:
        proxy = TunnelProxy(
            "http", targets={"127.0.0.1": ("127.0.0.1", self.fake.port)}
        )
        self.addCleanup(proxy.close)
        message_id = self.fake.post(
            "300",
            "stickers",
            author=ALICE,
            sticker_items=[
                {"id": "10", "format_type": 3},
                {"id": "11", "format_type": 2},
            ],
        )
        bot = self.start(proxy)
        bot.online()
        cdn = ("cdn.discordapp.com", 443)
        fields = {"kind": "sticker", "channel_id": "300", "message_id": message_id}
        self.assertFalse(bot.ask("media", **fields, asset_id="12")["ok"])
        self.assertFalse(bot.ask("media", **fields, asset_id="10")["ok"])
        self.assertNotIn(cdn, proxy.requests)
        self.assertFalse(bot.ask("media", **fields, asset_id="11")["ok"])
        self.assertFalse(
            bot.ask(
                "media", kind="emote", asset_id=13, animated=True, channel_id="ignored"
            )["ok"]
        )
        self.assertEqual(proxy.requests.count(cdn), 2)

    def test_catch_up_emits_backfill_messages_oldest_first(self) -> None:
        bot = self.start()
        bot.online()
        bot.ask("guilds")
        ids = [self.fake.post("300", f"m{i}", author=ALICE) for i in range(3)]
        for _ in ids:
            bot.message()
        reply = bot.ask("catch_up", channels=[{"channel_id": "300", "after": ids[0]}])
        self.assertEqual(reply["result"], {"messages": 2})
        got = [bot.message(backfill=True) for _ in range(2)]
        self.assertEqual([m["content"] for m in got], ["m1", "m2"])
        self.assertEqual(got[0]["channel_name"], "general")
        self.assertFalse(got[0]["is_dm"])

    def test_rate_limited_requests_are_retried(self) -> None:
        bot = self.start()
        bot.online()
        self.fake.throttle(2, retry_after=0.1)
        reply = bot.ask("user", user_id=self.fake.bot["id"])
        self.assertTrue(reply["ok"], reply)

    def test_forced_close_resumes_the_session_without_a_new_identify(self) -> None:
        bot = self.start()
        bot.online()
        self.fake.wait_for_gateway()
        self.fake.close_socket(4000)
        self.fake.post("300", "while away", author=ALICE)
        self.fake.wait_for_resumes(1, timeout=15)
        bot.online()
        self.assertEqual(len(self.fake.identifies), 1)
        self.assertEqual(bot.message()["content"], "while away")
        self.fake.drop_connection()
        self.fake.wait_for_resumes(2, timeout=15)
        bot.online()
        self.assertEqual(len(self.fake.identifies), 1)

    def test_reconnect_op_resumes(self) -> None:
        bot = self.start()
        bot.online()
        self.fake.wait_for_gateway()
        self.fake.send_op(7)
        self.fake.wait_for_resumes(1, timeout=15)
        bot.online()
        self.assertEqual(len(self.fake.identifies), 1)

    def test_rejected_token_is_fatal_and_exits_2(self) -> None:
        self.fake.reject_token()
        bot = self.start()
        fatal = bot.take(lambda x: x["type"] == "fatal")
        self.assertIn("token", fatal["detail"])
        self.assertEqual(bot.proc.wait(10), 2)

    def test_disallowed_intents_names_the_message_content_intent(self) -> None:
        self.fake.reject_intents()
        bot = self.start()
        fatal = bot.take(lambda x: x["type"] == "fatal")
        self.assertIn("Message Content", fatal["detail"])
        self.assertEqual(bot.proc.wait(10), 2)

    def test_stdin_eof_exits_cleanly(self) -> None:
        bot = self.start()
        bot.online()
        assert bot.proc.stdin is not None
        bot.proc.stdin.close()
        self.assertEqual(bot.proc.wait(10), 0)

    def test_token_is_never_printed(self) -> None:
        bot = self.start()
        bot.online()
        bot.ask("guilds")
        self.assertNotIn(self.fake.token, json.dumps(bot.seen))


class MediaCacheTest(unittest.TestCase):
    """The kept downloads behind a page burst, with time passed in."""

    def test_a_download_lives_for_a_burst_and_then_leaves_memory(self) -> None:
        with patch.object(albedo_discord, "MEDIA_CACHE_SECONDS", 60.0):
            cache = albedo_discord.MediaCache()
            cache.put("a", b"bytes", 0.0)
            self.assertEqual(cache.get("a", 59.0), b"bytes")
            self.assertIsNone(cache.get("a", 61.0))
            self.assertEqual(cache.files, {})
            cache.put("a", b"bytes", 0.0)
            cache.prune(61.0)
            self.assertEqual(cache.files, {})

    def test_the_download_not_asked_for_since_leaves_at_the_bound(self) -> None:
        with patch.object(albedo_discord, "MEDIA_CACHE_FILES", 2):
            cache = albedo_discord.MediaCache()
            cache.put("a", b"a", 0.0)
            cache.put("b", b"b", 1.0)
            self.assertEqual(cache.get("a", 2.0), b"a")
            cache.put("c", b"c", 3.0)
            self.assertEqual(list(cache.files), ["a", "c"])


if __name__ == "__main__":
    unittest.main()
