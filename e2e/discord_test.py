"""Discord bots wake their session through the daemon's event inbox: a
whitelisted DM steers it, a refused one becomes a request the human allows,
and channel messages follow each channel's delivery, against a fake Discord
the real bot process connects to."""

import base64
import hashlib
import json
import re
import sqlite3
import struct
import threading
import time
import unittest
import urllib.error
from collections.abc import Generator
from contextlib import closing, contextmanager
from typing import Any

from _imagegen_support import png
from discord_fake_support import FakeDiscord
from harness import Albedo, Provider, Reply, exclusive, python, text, wait_until
from network_support import TunnelProxy, patch_network


def local_zone() -> str:
    """This machine's UTC offset as the daemon writes it: UTC-4, UTC+5:30, UTC."""
    minutes = time.localtime().tm_gmtoff // 60
    if minutes == 0:
        return "UTC"
    hours, rest = divmod(abs(minutes), 60)
    sign = "-" if minutes < 0 else "+"
    return f"UTC{sign}{hours}" + (f":{rest:02d}" if rest else "")


OWNER = "100000000000000010"
STRANGER = "100000000000000020"
OTHER_BOT = "100000000000000030"
GUILD = "200000000000000001"
TURN = "300000000000000001"
TOOL = "300000000000000002"
QUIET = "300000000000000003"
MENTIONS = "300000000000000004"
THREAD = "300000000000000005"
HOLD = "hold the turn open"
OWNER_PING = "ping from owner"
NAMES = "use names and numbers"
END_TURN = "nothing here needs an answer"
NO_REPLY = "alias stays quiet too"
QUIETED = "QUIETED"
ASK_CARD = "ask the owner on discord"
ASK_SIDE = "ask on the side on discord"
CARD_QUESTIONS = """[
    {"id": "target", "label": "Target", "question": "Which environment?",
     "options": [{"label": "Staging", "description": "Safe to break"},
                 {"label": "Production", "description": "Needs a window"}],
     "recommended": 0},
    {"id": "checks", "label": "Checks", "question": "Which checks first?",
     "options": ["Lint", "Tests", "Migrations"], "multi": True},
    {"id": "notes", "label": "Notes", "question": "Anything to watch?"},
]"""
SPEECHLESS = "your previous response ended with no reply and no tool call"


def visible(item: Any) -> str:
    return json.dumps(item, ensure_ascii=False)


def shown(text: str) -> str:
    """`text` as it reads inside a JSON string, which `visible` produces."""
    return json.dumps(text, ensure_ascii=False)[1:-1]


# exclusive: the daemon's bot processes must reach this test's fake Discord
# (ALBEDO_DISCORD_API), and the discord extension is enabled globally.
@exclusive
class DiscordTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fake = FakeDiscord()
        self.addCleanup(self.fake.stop)
        self.fake.add_user(OWNER, "ana", global_name="Ana")
        self.fake.add_user(STRANGER, "bob", global_name="Bob")
        self.fake.add_user(OTHER_BOT, "otherbot", global_name="Other", bot=True)
        self.fake.add_guild(
            GUILD,
            "Lab",
            channels=[
                {"id": TURN, "name": "turn"},
                {"id": TOOL, "name": "tool"},
                {"id": QUIET, "name": "quiet"},
                {"id": MENTIONS, "name": "mentions"},
            ],
            threads=[{"id": THREAD, "name": "side", "parent_id": TOOL}],
        )
        self.provider = Provider(self.script)
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            app.env["ALBEDO_DISCORD_API"] = self.fake.api_url
            app.daemon.env["ALBEDO_INSPECT"] = "1"
            app.write_extensions({"enabled": {"discord": True}})

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.started = self.app.root / "hold-started"
        self.gate = self.app.root / "hold-gate"
        self.session = self.app.session()

    def script(self, request: dict[str, Any]) -> Reply:
        last = request["input"][-1]
        seen = visible(last)
        if last.get("type") == "function_call_output":
            if QUIETED in seen:
                return text("", reasoning="nothing to add")
            return text("tool done")
        if END_TURN in seen:
            return python(f"await end_turn('just banter')\nprint({QUIETED!r})")
        if NO_REPLY in seen:
            return python(f"await no_reply('alias')\nprint({QUIETED!r})")
        if HOLD in seen:
            return python(
                "import asyncio, pathlib\n"
                f"pathlib.Path({str(self.started)!r}).write_text('1')\n"
                f"while not pathlib.Path({str(self.gate)!r}).exists():\n"
                "    await asyncio.sleep(0.05)\n"
                "print('released')"
            )
        if OWNER_PING in seen:
            found = re.search(r"· (c\d+)\] @\w+ \(\w+\) · message (\d+)", seen)
            assert found, seen
            channel, message = found.groups()
            return python(
                "import pathlib\n"
                "att = pathlib.Path('attached.txt')\n"
                "att.write_text('for ana')\n"
                f"sent = await discord.send({channel!r}, 'pong', reply_to={message!r},"
                " files=att)\n"
                "state = await discord.status()\n"
                "try:\n"
                f"    await discord.dm({STRANGER!r}, 'unsolicited')\n"
                "except DiscordError as refused:\n"
                "    print('DM_REFUSED', refused)\n"
                "for bad in (\n"
                f"    lambda: discord.send({channel!r}),\n"
                f"    lambda: discord.send({channel!r}, 'x', files='missing.txt'),\n"
                f"    lambda: discord.send({channel!r}, 'x', files=['attached.txt'] * "
                "11),\n"
                "):\n"
                "    try:\n"
                "        await bad()\n"
                "    except (ValueError, FileNotFoundError) as err:\n"
                "        print('FILE_ERR', type(err).__name__)\n"
                "print('SENT', sent.channel, state.state, state.user['username'])"
            )
        if ASK_CARD in seen or ASK_SIDE in seen:
            blocking = ASK_CARD in seen
            return python(
                "try:\n"
                f"    card = await discord.ask({CARD_QUESTIONS}, title='Deploy plan', "
                f"blocking={blocking})\n"
                "    print('CARD', card.id, card.status, card.blocking)\n"
                "except DiscordError as refused:\n"
                "    open_sets = await questions.list(status='open')\n"
                "    print('CARD_REFUSED', len(open_sets), refused)"
            )
        if NAMES in seen:
            return python(
                "listed = await discord.channels()\n"
                "print('CHANNELS', ' ; '.join(\n"
                "    f'{c.handle}|{c.name}|{c.guild}|{c.delivery}' for c in listed))\n"
                "reply = await discord.send('tool', 'by name', reply_to=1)\n"
                "await discord.react('c1', reply.messages[0], '✅')\n"
                "rows = await discord.history('#tool', limit=10)\n"
                "print('HISTORY', ' ; '.join(\n"
                "    f'{r.number}|{r.author}|{r.content}|{r.reply_to}' for r in "
                "rows))\n"
                "sticker = rows[0].sticker_items[0]\n"
                "print('STICKER', sticker['id'], sticker['name'], "
                "sticker['format_type'])\n"
                "print('SENT', reply.messages, reply.channel)\n"
                "for call in (\n"
                "    lambda: discord.react('tool', 99, '👍'),\n"
                "    lambda: discord.send('nowhere', 'x'),\n"
                "):\n"
                "    try:\n"
                "        await call()\n"
                "    except DiscordError as refused:\n"
                "        print('REFUSED', refused)"
            )
        return text("noted")

    # -- fixtures -------------------------------------------------------

    def create_bot(self) -> dict[str, Any]:
        with self.app.api(
            "/extensions/discord/bots",
            {
                "session_id": self.session,
                "name": "helper",
                "token": self.fake.token,
                "owner_id": OWNER,
            },
        ) as response:
            self.assertEqual(response.status, 201)
            bot = json.load(response)
        self.assertNotIn(self.fake.token, json.dumps(bot))
        self.route = "/extensions/discord/bots/" + bot["id"]
        self.wait_state("online")
        self.fake.wait_for_gateway(timeout=10)
        return self.bot()

    def wait_state(self, state: str) -> None:
        deadline = time.monotonic() + 30
        while (bot := self.bot())["state"] != state:
            self.assertLess(time.monotonic(), deadline, f"never {state}: {bot}")
            time.sleep(0.1)

    def bot(self) -> dict[str, Any]:
        with self.app.api(self.route) as response:
            return json.load(response)

    def put_channel(
        self, channel: str, delivery: str, mentions_only: bool = False
    ) -> dict[str, Any]:
        with self.app.api(
            f"{self.route}/channels/{channel}",
            {
                "delivery": delivery,
                "mentions_only": mentions_only,
                "guild_id": GUILD,
                "guild_name": "Lab",
                "channel_name": None,
            },
            method="PUT",
        ) as response:
            return json.load(response)

    @contextmanager
    def database(self) -> Generator[sqlite3.Connection]:
        with (
            closing(sqlite3.connect(self.app.home / "albedo.sqlite", timeout=10)) as db,
            db,
        ):
            yield db

    def letters(self, bot: str, *messages: str) -> int:
        ids = [f"discord-{bot}-{message}" for message in messages]
        with self.database() as database:
            return database.execute(
                f"SELECT count(*) FROM mail WHERE id IN ({','.join('?' * len(ids))})",
                ids,
            ).fetchone()[0]

    def requests(self) -> list[dict[str, Any]]:
        return [entry["request"] for entry in self.provider.requests]

    def first_seen(self, needle: str) -> Any:
        """The index of the provider request that first carried `needle`."""
        for index, request in enumerate(self.requests()):
            if needle in visible(request):
                return index
        return None

    def wait_seen(self, needle: str, seconds: float = 40) -> None:
        wait_until(
            lambda: self.first_seen(needle) is not None,
            seconds,
            f"the model never saw {needle!r}",
        )

    def post(
        self,
        channel: str,
        content: str,
        author: dict[str, Any] | None = None,
        **extra: Any,
    ) -> str:
        author = author or {"id": OWNER, "username": "ana", "global_name": "Ana"}
        return self.fake.post(channel, content, author=author, **extra)

    # -- scenarios ------------------------------------------------------

    def test_a_typing_hint_holds_the_burst_but_never_starts_a_turn(self) -> None:
        bot = self.create_bot()["id"]
        channel = self.fake.dm_channel(OWNER)
        self.fake.typing(channel, OWNER)
        first = self.post(channel, "burst line one")
        self.post(channel, "burst line two")
        self.fake.typing(channel, OWNER)

        def typing_landed() -> bool:
            with self.database() as database:
                row = database.execute(
                    "SELECT held_until - created_at FROM mail WHERE id = ?",
                    (f"discord-{bot}-{first}",),
                ).fetchone()
            return row is not None and row[0] == 7000

        wait_until(
            typing_landed, 10, "typing did not extend the original hold to its cap"
        )
        self.assertIsNone(self.first_seen("burst line one"))
        self.wait_seen("burst line two", seconds=10)
        self.app.idle(self.session)
        self.assertEqual(self.first_seen("burst line one"), 0)
        self.assertEqual(self.first_seen("burst line two"), 0)
        self.assertEqual(len(self.requests()), 1)

    def test_a_message_cancels_a_silent_provider_request_before_output(self) -> None:
        channel = self.fake.dm_channel(OWNER)
        release = threading.Event()
        self.addCleanup(release.set)
        first = "request waiting without output"
        second = "replacement message"

        def script(request: dict[str, Any]) -> Reply:
            latest = visible(request["input"][-1])
            if second in latest:
                return text("kept replacement reply")
            if not release.wait(20):
                return text("provider barrier timed out")
            return text("discarded original reply")

        self.provider.script = script
        self.create_bot()
        self.post(channel, first)
        self.wait_seen(first, seconds=10)
        self.post(channel, second)
        self.wait_seen(second, seconds=10)
        self.app.idle(self.session)
        release.set()

        self.assertEqual(len(self.requests()), 2)
        self.assertIn(first, visible(self.requests()[1]))
        history = visible(self.app.history(self.session))
        self.assertNotIn("discarded original reply", history)
        self.assertIn("kept replacement reply", history)

    def test_media_and_discord_traffic_follow_the_route_and_fail_closed(self) -> None:
        targets = {"127.0.0.1": ("127.0.0.1", self.fake.port)}
        socks = TunnelProxy(targets=targets)
        self.addCleanup(socks.close)
        patch_network(
            self.app,
            {"proxies": {"tunnel": socks.url}, "services": {"discord": "tunnel"}},
        )
        self.create_bot()
        socks.wait_for_requests(2)
        self.put_channel(TOOL, "tool")
        image = png(7, 5)
        url = self.fake.add_asset("/attachments/diagram.png", image)
        called = "inspect the attachment"

        def script(request: dict[str, Any]) -> Reply:
            latest = visible(request["input"][-1])
            if called in latest:
                assert self.fake.asset_requests == []
                ref = re.search(
                    r"attachment: diagram\.png \((discord-media\.[^)]+)\)", latest
                )
                assert ref, latest
                return python(
                    "row = (await discord.history('tool', limit=1))[0]\n"
                    "attachment = row.attachments[0]\n"
                    f"assert attachment['ref'] == {ref[1]!r}\n"
                    "assert 'url' not in attachment\n"
                    "print(await discord.show_media(attachment['ref']))\n"
                    "data = await discord.fetch_media(attachment['ref'])\n"
                    "print('FETCHED', len(data), hashlib.sha256(data).hexdigest())"
                )
            return text("routed message received")

        self.provider.script = script
        self.post(
            TOOL,
            called,
            attachments=[
                {
                    "id": "420000000000000001",
                    "filename": "diagram.png",
                    "content_type": "image/png",
                    "url": url,
                    "size": len(image),
                }
            ],
        )
        self.wait_seen(called)
        self.app.idle(self.session, timeout=30)
        found = "data:image/png;base64," + base64.b64encode(image).decode()
        self.assertIn(found, visible(self.requests()[-1]["input"]))
        fetched = f"FETCHED {len(image)} {hashlib.sha256(image).hexdigest()}"
        self.assertIn(fetched, visible(self.requests()[-1]["input"]))
        # the preview and the fetch shared one download from the fake CDN
        self.assertEqual(len(self.fake.asset_requests), 1)
        self.assertNotIn(
            url, visible(self.requests()[self.first_seen(called)]["input"])
        )
        with self.database() as database:
            self.assertEqual(
                database.execute("SELECT count(*) FROM cell_host_media").fetchone()[0],
                0,
            )

        refusing = TunnelProxy()
        self.addCleanup(refusing.close)
        patch_network(self.app, {"proxies": {"tunnel": refusing.url}})
        refusing.wait_for_requests(1)
        self.wait_state("reconnecting")
        with self.assertRaises(urllib.error.HTTPError):
            self.app.api(self.route + "/guilds")

        patch_network(self.app, {"services": {"discord": "direct"}})
        self.wait_state("online")
        with self.app.api(self.route + "/guilds") as response:
            self.assertEqual(json.load(response)["guilds"][0]["id"], GUILD)

    def test_an_oversized_image_attachment_is_scaled_to_fit_the_image_limit(
        self,
    ) -> None:
        self.create_bot()
        self.put_channel(TOOL, "tool")
        image = png(1800, 1200, noise=True)
        limit = 5 * 1024 * 1024
        self.assertGreater(len(image), limit)
        url = self.fake.add_asset("/attachments/big.png", image)
        called = "inspect the oversized attachment"

        def script(request: dict[str, Any]) -> Reply:
            latest = visible(request["input"][-1])
            if called in latest:
                ref = re.search(
                    r"attachment: big\.png \((discord-media\.[^)]+)\)", latest
                )
                assert ref, latest
                return python(f"print(await discord.show_media({ref[1]!r}))")
            return text("seen")

        self.provider.script = script
        self.post(
            TOOL,
            called,
            attachments=[
                {
                    "id": "420000000000000002",
                    "filename": "big.png",
                    "content_type": "image/png",
                    "url": url,
                    "size": len(image),
                }
            ],
        )
        self.wait_seen(called)
        self.app.idle(self.session, timeout=60)
        sent = re.search(
            r"data:image/png;base64,([A-Za-z0-9+/=]+)",
            visible(self.requests()[-1]["input"]),
        )
        if sent is None:
            self.fail("the scaled image never reached the model")
        shown = base64.b64decode(sent[1])
        self.assertLessEqual(len(shown), limit)
        width, height = struct.unpack(">II", shown[16:24])
        self.assertLess(width, 1800)
        self.assertLessEqual(abs(width * 2 - height * 3), 3)

    def test_a_message_that_needs_no_answer_ends_the_turn_quietly(self) -> None:
        self.create_bot()
        sent = len(self.fake.sent)
        for message in (END_TURN, NO_REPLY):
            with self.subTest(message=message):
                self.post(self.fake.dm_channel(OWNER), message)
                self.wait_seen(message)
                snapshot = self.app.idle(self.session)
                asked = self.requests()[self.first_seen(message) :]
                # The message alone: end_turn/no_reply ends the turn after the tool
                # step.
                self.assertEqual(len(asked), 1)
                self.assertIn(QUIETED, json.dumps(self.app.history(self.session)))
                self.assertFalse(
                    any(SPEECHLESS in visible(request) for request in asked)
                )
                errors = [
                    line["text"]
                    for line in snapshot["activity"]["lines"]
                    if line["kind"] == "error"
                ]
                self.assertEqual(errors, [])
                self.assertEqual(len(self.fake.sent), sent)

    def test_dms_are_whitelisted_and_the_owner_wakes_the_session(self) -> None:
        bot = self.create_bot()
        self.assertEqual(
            bot["user"], {"id": self.fake.bot["id"], "username": "albedo-bot"}
        )
        self.assertEqual(bot["application_id"], self.fake.application_id)
        self.assertIn(f"client_id={self.fake.application_id}", bot["invite_url"])
        with self.app.api("/extensions/discord/bots") as response:
            listed = json.load(response)["items"]
        self.assertEqual([item["id"] for item in listed], [bot["id"]])
        self.assertNotIn(self.fake.token, json.dumps(listed))
        with self.assertRaises(urllib.error.HTTPError) as duplicate:
            self.app.api(
                "/extensions/discord/bots",
                {
                    "session_id": self.session,
                    "name": "again",
                    "token": self.fake.token,
                    "owner_id": OWNER,
                },
            )
        self.assertEqual(duplicate.exception.code, 409)

        owner_dm = self.fake.dm_channel(OWNER)
        ping = self.post(owner_dm, OWNER_PING)
        self.wait_seen(OWNER_PING)
        # Stamped when Discord says it was sent, in this machine's local time.
        self.assertRegex(
            visible(self.requests()[self.first_seen(OWNER_PING)]),
            re.escape("[discord dm · c1] @ana (Ana) · message 1 · ")
            + r"\d{1,2}:\d\d[ap]m "
            + re.escape(local_zone()),
        )
        sent = self.fake.wait_for_sent(1, timeout=40)
        self.assertEqual(sent[0]["content"], "pong")
        self.assertEqual(sent[0]["message_reference"]["message_id"], ping)
        self.assertEqual(
            [(a["filename"], a["data"]) for a in sent[0]["attachments"]],
            [("attached.txt", "for ana")],
        )
        self.app.idle(self.session, timeout=40)
        outputs = visible(self.requests()[-1])
        self.assertIn("DM_REFUSED", outputs)
        self.assertIn("FILE_ERR ValueError", outputs)
        self.assertIn("FILE_ERR FileNotFoundError", outputs)
        self.assertIn("SENT c1 online albedo-bot", outputs)

        stranger_dm = self.fake.dm_channel(STRANGER)
        stranger = {"id": STRANGER, "username": "bob", "global_name": "Bob"}
        refused = self.post(stranger_dm, "let me in", author=stranger)

        def requests() -> dict[str, Any]:
            with self.app.api(self.route + "/dms") as response:
                return json.load(response)

        wait_until(lambda: requests()["requests"], 20, "the refused DM made no request")
        dms = requests()
        self.assertEqual(dms["owner"], {"user_id": OWNER, "name": None})
        self.assertEqual(dms["allowed"], [])
        self.assertEqual(
            [
                (item["user_id"], item["username"], item["preview"], item["count"])
                for item in dms["requests"]
            ],
            [(STRANGER, "bob", "let me in", 1)],
        )
        self.assertEqual(self.letters(bot["id"], refused), 0)
        with self.app.api(
            f"{self.route}/dms/{STRANGER}", {"name": None}, method="PUT"
        ) as response:
            allowed = json.load(response)
        self.assertEqual((allowed["user_id"], allowed["name"]), (STRANGER, "Bob"))
        self.assertEqual(requests()["requests"], [])
        self.assertEqual(self.bot()["allowed"], 1)
        self.post(stranger_dm, "thanks for allowing me", author=stranger)
        self.wait_seen("thanks for allowing me")
        self.assertIsNone(self.first_seen("let me in"))
        with self.assertRaises(urllib.error.HTTPError) as owner:
            self.app.api(f"{self.route}/dms/{OWNER}", method="DELETE")
        self.assertEqual(owner.exception.code, 400)

        self.app.idle(self.session, timeout=40)
        with self.app.api(
            self.route, method="DELETE", headers={"If-Match": self.bot()["etag"]}
        ) as response:
            self.assertEqual(json.load(response), {"deleted": bot["id"]})
        self.fake.wait_for(
            lambda: not self.fake._live(), 20, "the bot stayed connected"
        )
        with self.database() as database:
            for table in ("discord_allowed", "discord_cursors", "discord_requests"):
                self.assertEqual(
                    database.execute(
                        f"SELECT count(*) FROM {table} WHERE bot=?", (bot["id"],)
                    ).fetchone()[0],
                    0,
                    table,
                )
        with self.assertRaises(urllib.error.HTTPError) as gone:
            self.app.api(self.route)
        self.assertEqual(gone.exception.code, 404)

    def question_sets(self, status: str = "open") -> list[dict[str, Any]]:
        with self.app.api(
            f"/extensions/questions/sessions/{self.session}?status={status}"
        ) as response:
            return json.load(response)["sets"]

    def click(
        self, card: tuple[str, str], suffix: str, user: str = OWNER, **how: Any
    ) -> dict[str, Any]:
        """Use the component of `card` whose custom id ends with `suffix`, and
        return the callback the bot answered with."""
        channel, message = card
        [custom_id] = [
            found
            for found in self.fake.custom_ids(channel, message)
            if found.endswith(suffix)
        ]
        return self.interact(card, custom_id, user, **how)

    def interact(
        self, card: tuple[str, str], custom_id: str, user: str = OWNER, **how: Any
    ) -> dict[str, Any]:
        before = len(self.fake.callbacks)
        clicked = self.fake.interact(
            *card, custom_id, {"id": user, "username": "someone"}, **how
        )
        self.fake.wait_for(
            lambda: len(self.fake.callbacks) > before, 15, "a callback for the click"
        )
        [callback] = self.fake.callbacks[before:]
        self.assertEqual(callback["id"], clicked)
        return callback

    def test_a_question_card_is_answered_in_the_owner_dm_as_the_person(self) -> None:
        self.create_bot()
        self.app.prompt(self.session, ASK_CARD).close()
        self.app.idle(self.session)
        [sent] = self.fake.sent
        card = (sent["channel_id"], sent["id"])
        self.assertEqual(card[0], self.fake.dm_channel(OWNER))
        [asked] = self.question_sets()
        self.assertTrue(asked["blocking"])
        shown_first = self.fake.card_text(*card)
        self.assertIn("### Deploy plan", shown_first)
        self.assertIn("**Which environment?**", shown_first)
        self.assertIn("**Staging** · recommended\nSafe to break", shown_first)
        self.assertIn("waiting", shown_first)
        # A blocking ask ended the turn on the cell alone: the model was not
        # asked what to do with the cell's output.
        ran = f"CARD {asked['id']} open True"
        self.assertIn(ran, visible(self.app.history(self.session)))
        self.assertNotIn(ran, visible(self.requests()))

        # Only the owner's clicks count, whoever else can see the message.
        refused = self.click(card, ":pick:0:1", user=STRANGER)
        self.assertEqual(refused["type"], 4)
        self.assertEqual(refused["data"]["flags"], 64)
        self.assertNotIn("Picked", json.dumps(self.fake._find(*card)))

        self.assertEqual(self.click(card, ":pick:0:1")["type"], 7)
        self.assertIn('"label": "Picked"', json.dumps(self.fake._find(*card)))
        self.click(card, ":go:1")
        self.assertIn("**Which checks first?**", self.fake.card_text(*card))
        self.click(card, ":menu:1", values=["0", "2"])
        self.click(card, ":go:2")
        modal = self.click(card, ":write:2")
        self.assertEqual(modal["type"], 9)
        self.assertEqual(modal["data"]["title"], "Deploy plan")
        typed = self.interact(card, modal["data"]["custom_id"], text="freeze at five")
        self.assertEqual(typed["type"], 7)
        self.assertIn("freeze at five", self.fake.card_text(*card))
        # The draft is the daemon's, so it outlives the bot process's memory.
        self.assertEqual(self.question_sets()[0]["status"], "open")

        self.assertEqual(self.click(card, ":send")["type"], 7)
        settled = self.fake.card_text(*card)
        self.assertIn("answered here", settled)
        self.assertIn("**Target** Production", settled)
        self.assertIn("**Checks** Lint, Migrations", settled)
        self.assertEqual(self.fake.custom_ids(*card), [])
        self.assertEqual(self.question_sets(), [])
        [answered] = self.question_sets("all")
        self.assertEqual(answered["settled_via"], "discord")
        self.assertEqual(
            answered["resolved"],
            {
                "target": "Production",
                "checks": ["Lint", "Migrations"],
                "notes": "freeze at five",
            },
        )
        # It wakes the session as the person's own input, saying where.
        answer = shown(
            f'<answers id="{asked["id"]}" title="Deploy plan" from="user" via='
            '"discord">'
        )
        self.wait_seen(answer)
        woke = self.requests()[self.first_seen(answer)]["input"][-1]
        # The person's own input, not a Discord event the model may ignore.
        self.assertEqual(woke["role"], "user", woke)
        self.assertNotIn(shown('<event from="discord"'), visible(woke))
        self.app.idle(self.session)
        history = visible(self.app.history(self.session))
        self.assertIn("answered Deploy plan in Discord", history)

    def test_a_card_follows_a_set_settled_somewhere_else(self) -> None:
        self.create_bot()
        self.app.prompt(self.session, ASK_SIDE).close()
        self.app.idle(self.session)
        [sent] = self.fake.sent
        card = (sent["channel_id"], sent["id"])
        [asked] = self.question_sets()
        self.assertFalse(asked["blocking"])
        self.assertNotIn("waiting", self.fake.card_text(*card))
        self.click(card, ":pick:0:0")
        with self.app.api(
            f"/extensions/questions/sets/{asked['id']}/answer",
            {"answers": {"target": "Production"}, "via": "terminal"},
        ) as response:
            self.assertEqual(json.load(response)["settled_via"], "terminal")
        # The card redraws without a click, and drops the pick made on it.
        self.fake.wait_for(lambda: bool(self.fake.edits), 15, "the card to be redrawn")
        settled = self.fake.card_text(*card)
        self.assertIn("answered in the terminal", settled)
        self.assertIn("**Target** Production", settled)
        self.assertEqual(self.fake.custom_ids(*card), [])
        self.wait_seen(shown('from="user" via="terminal">'))
        # It is redrawn once, not on every sweep.
        time.sleep(5)
        self.assertEqual(len(self.fake.edits), 1)

    def test_a_card_discord_refuses_leaves_no_set_open(self) -> None:
        self.create_bot()
        # Past the bot process's retries: the card never posts.
        self.fake.throttle(count=8, retry_after=0.05)
        self.app.prompt(self.session, ASK_CARD).close()
        self.app.idle(self.session)
        self.assertEqual(self.fake.sent, [])
        self.assertIn("CARD_REFUSED 0 ", visible(self.requests()[-1]))
        self.assertEqual(self.question_sets(), [])
        [withdrawn] = self.question_sets("all")
        self.assertEqual(withdrawn["status"], "withdrawn")
        # The turn was not told to wait for a set nobody can see.
        self.assertIn("tool done", visible(self.app.history(self.session)))

    def test_channel_messages_follow_each_channel_delivery(self) -> None:
        bot = self.create_bot()
        with self.app.api(self.route + "/guilds") as response:
            guilds = json.load(response)["guilds"]
        channels = {item["id"]: item for item in guilds[0]["channels"]}
        self.assertEqual(guilds[0]["name"], "Lab")
        self.assertEqual(channels[TURN]["delivery"], "off")
        self.assertEqual(
            self.put_channel(TURN, "turn"),
            {"channel_id": TURN, "delivery": "turn", "mentions_only": False},
        )
        self.put_channel(TOOL, "tool")
        self.put_channel(MENTIONS, "tool", mentions_only=True)
        with self.app.api(self.route + "/guilds") as response:
            channels = {
                item["id"]: item
                for item in json.load(response)["guilds"][0]["channels"]
            }
        self.assertEqual(
            [
                (channels[c]["delivery"], channels[c]["mentions_only"])
                for c in (TURN, TOOL, QUIET, MENTIONS)
            ],
            [("turn", False), ("tool", False), ("off", False), ("tool", True)],
        )

        own = {"id": self.fake.bot["id"], "username": "albedo-bot", "bot": True}
        other = {
            "id": OTHER_BOT,
            "username": "otherbot",
            "global_name": "Other",
            "bot": True,
        }
        ignored = [
            self.post(QUIET, "nobody configured this"),
            self.post(TOOL, "my own words", author=own),
            self.post(MENTIONS, "no mention here"),
        ]
        delivered = [
            self.post(MENTIONS, "mentioning the bot", mentions=[self.fake.bot["id"]]),
            self.post(TOOL, "hello from another albedo", author=other),
            self.post(THREAD, "a thread under tool"),
        ]
        wait_until(
            lambda: self.letters(bot["id"], *delivered) == 3,
            20,
            "the delivered messages made no letters",
        )
        self.assertEqual(self.letters(bot["id"], *ignored), 0)
        self.wait_seen("hello from another albedo")
        self.wait_seen("a thread under tool")
        self.assertRegex(
            visible(self.requests()),
            r"\[discord #tool in Lab · c\d+\] @otherbot \(Other, bot\) · message 1\b",
        )
        self.app.idle(self.session, timeout=40)
        for words in ("nobody configured this", "my own words", "no mention here"):
            self.assertIsNone(self.first_seen(words), words)

        self.app.prompt(self.session, HOLD).close()
        wait_until(self.started.exists, 30, "the held cell never started")
        steering = self.post(TOOL, "steer after the tool call")
        queued = [self.post(TURN, "first queued"), self.post(TURN, "second queued")]
        wait_until(
            lambda: self.letters(bot["id"], steering, *queued) == 3,
            20,
            "the held turn's messages made no letters",
        )
        self.gate.write_text("go")
        self.wait_seen("steer after the tool call")
        self.wait_seen("first queued")
        self.app.idle(self.session, timeout=40)
        steered = self.first_seen("steer after the tool call")
        self.assertIn("released", visible(self.requests()[steered]))
        self.assertGreater(self.first_seen("first queued"), steered)
        self.assertEqual(
            self.first_seen("first queued"), self.first_seen("second queued")
        )
        self.assertNotIn("first queued", visible(self.requests()[steered]))

    def test_channels_and_messages_are_named_by_handle_and_number(self) -> None:
        self.create_bot()
        self.put_channel(TOOL, "tool")
        hello = self.post(
            TOOL,
            "hello there",
            nick="Annie",
            sticker_items=[{"id": "900", "name": "party parrot", "format_type": 4}],
        )
        self.wait_seen("hello there")
        self.assertRegex(
            visible(self.requests()[self.first_seen("hello there")]),
            r"\[discord #tool in Lab · c1\] @ana \(Annie\) · message 1\b",
        )
        self.app.idle(self.session, timeout=40)

        self.app.prompt(self.session, NAMES).close()
        sent = self.fake.wait_for_sent(1, timeout=40)[0]
        self.app.idle(self.session, timeout=40)
        self.assertEqual(sent["content"], "by name")
        self.assertEqual(sent["message_reference"]["message_id"], hello)
        self.assertEqual(
            self.fake.wait_for_reaction(),
            [{"channel_id": TOOL, "message_id": sent["id"], "emoji": "✅"}],
        )
        output = visible(self.requests()[-1])
        for line in (
            "CHANNELS c1|tool|Lab|tool",
            "HISTORY 1|Annie|hello there|None ; 2|albedo-bot|by name|1",
            "STICKER 900 party parrot 4",
            "SENT [2] c1",
            "REFUSED no message 99 in that channel",
            "REFUSED no channel is called nowhere",
        ):
            self.assertIn(line, output)

        # A person who reacts to the bot's message is named by their server
        # nickname, and the message by its number and the start of its text.
        self.fake.react(TOOL, sent["id"], OWNER, "👍", nick="Annie")
        self.wait_seen("reacted 👍")
        self.assertIn(
            shown(
                "[discord reaction #tool in Lab · c1] @ana (Annie) reacted 👍 to "
                'your message 2: "by name"'
            ),
            visible(self.requests()[self.first_seen("reacted 👍")]),
        )

    def test_the_manager_restarts_with_the_store_after_a_daemon_restart(self) -> None:
        # A graceful restart closes the store, which stops the manager it
        # registered with, and boots a new store whose startup registers a
        # new manager. The saved bot comes back online on the new manager
        # and keeps delivering, as the same single bot.
        bot = self.create_bot()
        self.app.restart()
        self.wait_state("online")
        self.fake.wait_for_gateway(timeout=10)
        with self.app.api("/extensions/discord/bots") as response:
            listed = json.load(response)["items"]
        self.assertEqual([item["id"] for item in listed], [bot["id"]])
        self.assertNotIn(self.fake.token, json.dumps(listed))
        self.post(self.fake.dm_channel(OWNER), OWNER_PING)
        self.wait_seen(OWNER_PING)
        sent = self.fake.wait_for_sent(1, timeout=40)[0]
        self.assertEqual(sent["content"], "pong")
        self.app.idle(self.session, timeout=40)
        self.assertIn("SENT c1 online albedo-bot", visible(self.requests()[-1]))


if __name__ == "__main__":
    unittest.main()
