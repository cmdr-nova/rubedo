"""A Discord bot the daemon runs as its own process carries a whitelisted DM
into its session and the kernel's `discord` binding's reply back out, before
and after a daemon restart on the same home, against a fake Discord.

Ingest rules, cards, refs, and the HTTP service are tested beside the
extension in extensions/discord/test and apps/albedo/test (the in-process
manager and ingest); the bot process's own wire is
test/harness/discord_gateway_test.py. Only the assembled daemon spawns the
bot, routes its lines to the session, and brings it back after a restart."""

import json
import re
import time
from typing import Any

from discord_fake_support import FakeDiscord
from harness import Albedo, Provider, Reply, python, text

OWNER = "100000000000000010"
STRANGER = "100000000000000020"
OWNER_PING = "ping from owner"


def visible(item: Any) -> str:
    return json.dumps(item, ensure_ascii=False)


class Bot:
    """A test's fake Discord, its scripted model, and the bot it creates."""

    def __init__(self, fake: FakeDiscord) -> None:
        self.fake = fake
        self.fake.add_user(OWNER, "ana", global_name="Ana")
        self.fake.add_user(STRANGER, "bob", global_name="Bob")
        self.provider: Provider
        self.app: Albedo
        self.session = ""
        self.route = ""

    def prepare(self, app: Albedo) -> None:
        # The daemon's bot processes reach this test's fake Discord.
        app.env["ALBEDO_DISCORD_API"] = self.fake.api_url
        app.write_extensions({"enabled": {"discord": True}})

    def script(self, request: dict[str, Any]) -> Reply:
        last = request["input"][-1]
        seen = visible(last)
        if last.get("type") == "function_call_output":
            return text("tool done")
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
                "print('SENT', sent.channel, state.state, state.user['username'])"
            )
        return text("noted")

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
            assert response.status == 201
            bot = json.load(response)
        assert self.fake.token not in json.dumps(bot)
        self.route = "/extensions/discord/bots/" + bot["id"]
        self.wait_state("online")
        self.fake.wait_for_gateway(timeout=10)
        return bot

    def wait_state(self, state: str) -> None:
        deadline = time.monotonic() + 30
        while (bot := self.bot())["state"] != state:
            assert time.monotonic() < deadline, f"never {state}: {bot}"
            time.sleep(0.1)

    def bot(self) -> dict[str, Any]:
        with self.app.api(self.route) as response:
            return json.load(response)

    def requests(self) -> list[dict[str, Any]]:
        return [entry["request"] for entry in self.provider.requests]

    def ping(self, sent_before: int) -> None:
        """The owner's DM wakes the session, and its cell's reply, with a file,
        reaches Discord through the bot process."""
        channel = self.fake.dm_channel(OWNER)
        start = len(self.fake.requests)
        ping = self.fake.post(
            channel,
            OWNER_PING,
            author={"id": OWNER, "username": "ana", "global_name": "Ana"},
        )
        sent = self.fake.wait_for_sent(sent_before + 1, timeout=40)[-1]
        assert sent["content"] == "pong"
        assert sent["message_reference"]["message_id"] == ping
        # The bot shows itself typing in the DM its turn answers, before replying.
        rest = self.fake.requests[start:]
        assert rest.index(("POST", f"/channels/{channel}/typing")) < rest.index(
            ("POST", f"/channels/{channel}/messages")
        )
        assert [(a["filename"], a["data"]) for a in sent["attachments"]] == [
            ("attached.txt", "for ana")
        ]
        self.app.idle(self.session, timeout=40)
        outputs = visible(self.requests()[-1])
        assert "DM_REFUSED" in outputs
        assert "SENT c1 online albedo-bot" in outputs


def test_a_bot_carries_dms_both_ways_before_and_after_a_restart() -> None:
    with FakeDiscord() as fake:
        discord = Bot(fake)
        with (
            Provider(discord.script) as provider,
            Albedo(provider, protocol="responses", prepare=discord.prepare) as app,
        ):
            discord.provider, discord.app = provider, app
            discord.session = app.session()
            # A graceful restart closes the store, which stops the manager it
            # registered with, and boots a new store whose startup registers a
            # new manager. The saved bot comes back online on the new manager
            # and keeps delivering, as the same single bot.
            bot = discord.create_bot()
            discord.ping(0)
            app.restart()
            discord.wait_state("online")
            discord.fake.wait_for_gateway(timeout=10)
            with app.api("/extensions/discord/bots") as response:
                listed = json.load(response)["items"]
            assert [item["id"] for item in listed] == [bot["id"]]
            assert discord.fake.token not in json.dumps(listed)
            discord.ping(1)


# Only the assembled daemon crosses the gateway, stored excerpt, inbox and
# kernel in one trip. Reveal must not replace the excerpt a reaction quotes.
SPOILER_CELL = """
rows = await discord.history('c1')
row = rows[0]
assert row.content == 'before [spoiler] after', row
assert row.attachments == [{'filename': '[spoiler]', 'ref': None}], row
assert not row.emotes, row
shown = await discord.reveal('c1', row.number)
assert shown.number == row.number and 'swordfish' in shown.content, shown
assert shown.attachments[0]['filename'] == 'SPOILER_map.png', shown
assert await discord.fetch_media(shown.attachments[0]['ref']) == b'map bytes'
assert (await discord.history('c1'))[0].content == row.content
try:
    await discord.reveal('c1', 999)
except DiscordError as refused:
    assert 'no message 999' in str(refused), refused
    print('reveal checked')
"""


def test_spoilers_stay_masked_until_a_reveal() -> None:
    def script(request: dict[str, Any]) -> Reply:
        last = request["input"][-1]
        if last.get("type") == "function_call_output" or "reacted" in visible(last):
            return text("done")
        return python(SPOILER_CELL)

    with FakeDiscord() as fake:
        discord = Bot(fake)
        with (
            Provider(script) as provider,
            Albedo(provider, protocol="responses", prepare=discord.prepare) as app,
        ):
            discord.provider, discord.app = provider, app
            discord.session = app.session()
            discord.create_bot()
            channel = fake.dm_channel(OWNER)
            # The closing delimiter lies beyond the reaction preview limit.
            message = fake.post(
                channel,
                "before ||"
                + "swordfish " * 12
                + "<:hidden:100000000000000011>|| after",
                author={"id": OWNER, "username": "ana"},
                attachments=[
                    {
                        "id": "100000000000000055",
                        "filename": "SPOILER_map.png",
                        "url": fake.add_asset("/attachments/map.png", b"map bytes"),
                        "content_type": "image/png",
                        "size": 9,
                    }
                ],
            )

            def wait_for_input(marker: str) -> str:
                deadline = time.monotonic() + 45
                while time.monotonic() < deadline:
                    for request in discord.requests():
                        last = visible(request["input"][-1])
                        if (
                            marker == "reveal checked"
                            and "function_call_output" in last
                        ):
                            assert marker in last, last
                        if marker in last:
                            return last
                    time.sleep(0.1)
                raise AssertionError(
                    f"missing {marker}: {visible(discord.requests())[-1500:]}"
                )

            event = wait_for_input("before ")
            assert "before [spoiler] after" in event, event
            assert "attachment: [spoiler]" in event and "discord-media." not in event
            assert "swordfish" not in event and "SPOILER_map" not in event
            wait_for_input("reveal checked")
            app.idle(discord.session, timeout=40)
            fake.react(channel, message, OWNER)
            reaction = wait_for_input("reacted")
            assert "before [spoiler] after" in reaction and "swordfish" not in reaction
