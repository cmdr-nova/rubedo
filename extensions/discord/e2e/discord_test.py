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
import unittest
from typing import Any

from discord_fake_support import FakeDiscord
from harness import Albedo, Provider, Reply, exclusive, python, text

OWNER = "100000000000000010"
STRANGER = "100000000000000020"
OWNER_PING = "ping from owner"


def visible(item: Any) -> str:
    return json.dumps(item, ensure_ascii=False)


# exclusive: the daemon's bot processes must reach this test's fake Discord
# (ALBEDO_DISCORD_API), and the discord extension is enabled globally.
@exclusive
class DiscordTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fake = FakeDiscord()
        self.addCleanup(self.fake.stop)
        self.fake.add_user(OWNER, "ana", global_name="Ana")
        self.fake.add_user(STRANGER, "bob", global_name="Bob")
        self.provider = Provider(self.script)
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            app.env["ALBEDO_DISCORD_API"] = self.fake.api_url
            app.write_extensions({"enabled": {"discord": True}})

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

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
            self.assertEqual(response.status, 201)
            bot = json.load(response)
        self.assertNotIn(self.fake.token, json.dumps(bot))
        self.route = "/extensions/discord/bots/" + bot["id"]
        self.wait_state("online")
        self.fake.wait_for_gateway(timeout=10)
        return bot

    def wait_state(self, state: str) -> None:
        deadline = time.monotonic() + 30
        while (bot := self.bot())["state"] != state:
            self.assertLess(time.monotonic(), deadline, f"never {state}: {bot}")
            time.sleep(0.1)

    def bot(self) -> dict[str, Any]:
        with self.app.api(self.route) as response:
            return json.load(response)

    def requests(self) -> list[dict[str, Any]]:
        return [entry["request"] for entry in self.provider.requests]

    def ping(self, sent_before: int) -> None:
        """The owner's DM wakes the session, and its cell's reply, with a file,
        reaches Discord through the bot process."""
        ping = self.fake.post(
            self.fake.dm_channel(OWNER),
            OWNER_PING,
            author={"id": OWNER, "username": "ana", "global_name": "Ana"},
        )
        sent = self.fake.wait_for_sent(sent_before + 1, timeout=40)[-1]
        self.assertEqual(sent["content"], "pong")
        self.assertEqual(sent["message_reference"]["message_id"], ping)
        self.assertEqual(
            [(a["filename"], a["data"]) for a in sent["attachments"]],
            [("attached.txt", "for ana")],
        )
        self.app.idle(self.session, timeout=40)
        outputs = visible(self.requests()[-1])
        self.assertIn("DM_REFUSED", outputs)
        self.assertIn("SENT c1 online albedo-bot", outputs)

    def test_a_bot_carries_dms_both_ways_before_and_after_a_restart(self) -> None:
        # A graceful restart closes the store, which stops the manager it
        # registered with, and boots a new store whose startup registers a
        # new manager. The saved bot comes back online on the new manager
        # and keeps delivering, as the same single bot.
        bot = self.create_bot()
        self.ping(0)
        self.app.restart()
        self.wait_state("online")
        self.fake.wait_for_gateway(timeout=10)
        with self.app.api("/extensions/discord/bots") as response:
            listed = json.load(response)["items"]
        self.assertEqual([item["id"] for item in listed], [bot["id"]])
        self.assertNotIn(self.fake.token, json.dumps(listed))
        self.ping(1)


if __name__ == "__main__":
    unittest.main()
