"""The disarm checklist that ends a move to another daemon.

Once the target is live a move waits at `checklist` with every binding the
source would still act on: schedules, heartbeats, webhooks and the discord
bot. Finish disarms them and marks the session moved. The bindings come from
the installed extensions of two assembled daemons, which only this scenario
has; the source reaches the target over the loopback ssh move_test.py
describes. What finish tells the target, and a finish retried after the target
was out of reach, are checked in process by
apps/albedo/test/albedo/transfer/move_finish_test.gleam.
"""

import atexit
import json
import shutil
import tempfile
import threading
import unittest
from pathlib import Path
from typing import Any

from _transfer_support import (
    finish_move,
    loopback_ssh,
    settled_move,
    start_move,
)
from discord_fake_support import FakeDiscord
from harness import (
    OFFLINE,
    Albedo,
    Daemon,
    Provider,
    current_daemon,
    exclusive_class,
    operation_id,
    peer_daemon,
    text,
)

OWNER = "100000000000000010"
GUILD = "200000000000000001"
CHANNEL = "300000000000000001"


_fakes: dict[Daemon, FakeDiscord] = {}
_fakes_lock = threading.Lock()


def daemon_fake() -> FakeDiscord:
    """The fake Discord of the daemon this test runs on. The tests a class
    daemon serves in turn must prepare the same address for it, and the
    runner runs the class's batches at once, each on a daemon of its own."""
    daemon = current_daemon()
    with _fakes_lock:
        if daemon not in _fakes:
            fake = FakeDiscord()
            atexit.register(fake.stop)
            fake.add_user(OWNER, "ana", global_name="Ana")
            fake.add_guild(GUILD, "Lab", channels=[{"id": CHANNEL, "name": "general"}])
            _fakes[daemon] = fake
        return _fakes[daemon]


def extensions(home: Path) -> None:
    """The target's extensions.json: webhooks and discord on, offline otherwise."""
    (home / "extensions.json").write_text(
        json.dumps({**OFFLINE, "enabled": {"webhooks": True, "discord": True}})
    )


# exclusive: the daemons' PATH holds the loopback ssh and their bots reach
# their daemon's fake Discord
@exclusive_class
class MoveChecklistTests(unittest.TestCase):
    remote_home: Path
    hosts: Path

    def setUp(self) -> None:
        self.fake = daemon_fake()

        def target_prepare(daemon: Daemon) -> None:
            daemon.env["ALBEDO_DISCORD_API"] = self.fake.api_url
            extensions(daemon.home)

        self.target = peer_daemon("checklist-target", target_prepare)

        def prepare(app: Albedo) -> None:
            loopback = loopback_ssh(
                app, Path(tempfile.mkdtemp(prefix="host-", dir=app.root))
            )
            self.remote_home = loopback.remote_home
            self.hosts = loopback.hosts
            app.env["ALBEDO_DISCORD_API"] = self.fake.api_url
            app.write_extensions({"enabled": {"webhooks": True, "discord": True}})

        self.provider = Provider(lambda _request: text("done"))
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        # The target runs the source's profile, so the sessions can move there.
        shutil.copy(self.app.home / "config.json", self.target.home / "config.json")
        (self.hosts / "vassago").write_text(str(self.target.home))
        self.destination = Path(tempfile.mkdtemp(prefix="dest-", dir=self.remote_home))
        self.where = f"vassago:{self.destination}"
        self.session = self.app.session()
        self.app.prompt(self.session, "hello").close()
        self.app.idle(self.session)

    # -- fixtures -------------------------------------------------------

    def schedule(
        self, kind: str, prompt: str, delay: int, every: int | None = None
    ) -> None:
        job: dict[str, Any] = {
            "session_id": self.session,
            "kind": kind,
            "prompt": prompt,
            "delay_seconds": delay,
        }
        if every is not None:
            job["every_seconds"] = every
        with self.app.api("/extensions/schedule/jobs", job) as response:
            self.assertEqual(response.status, 201)

    def jobs(self) -> list[dict[str, Any]]:
        with self.app.api(
            f"/extensions/schedule/jobs?session_id={self.session}"
        ) as response:
            return json.load(response)["items"]

    def hook(self) -> tuple[str, str]:
        with self.app.api(
            "/extensions/webhooks/hooks",
            {"name": "deploys", "session_id": self.session},
        ) as response:
            created = json.load(response)
        return created["resource"]["value"]["id"], created["secret"]

    def bot(self) -> str:
        with self.app.api(
            "/extensions/discord/bots",
            {
                "session_id": self.session,
                "name": "helper",
                "token": self.fake.token,
                "owner_id": OWNER,
            },
        ) as response:
            bot = json.load(response)
        route = "/extensions/discord/bots/" + bot["id"]
        self.app.api(
            f"{route}/channels/{CHANNEL}",
            {
                "delivery": "turn",
                "mentions_only": False,
                "guild_id": GUILD,
                "guild_name": "Lab",
                "channel_name": "general",
            },
            method="PUT",
        ).close()
        return route

    def to_checklist(self) -> tuple[str, dict[str, Any]]:
        transfer = operation_id()
        start_move(self.app, self.session, transfer, self.where)
        move = settled_move(self.app, transfer, 90)
        self.assertEqual(move["state"], "checklist", move)
        return transfer, move

    def finish(self, transfer: str) -> dict[str, Any]:
        return finish_move(self.app, transfer)

    def representation(self) -> dict[str, Any]:
        with self.app.api(f"/sessions/{self.session}?tail=0") as response:
            return json.load(response)

    # -- scenarios ------------------------------------------------------

    def test_the_checklist_lists_every_binding_and_finish_disarms_them(self) -> None:
        self.schedule("recurring", "summarise the deploys", 3600, 3600)
        self.schedule("heartbeat", "check the queue", 600, 600)
        hook, _secret = self.hook()
        bot = self.bot()
        transfer, move = self.to_checklist()

        bindings = {binding["kind"]: binding for binding in move["bindings"]}
        self.assertEqual(set(bindings), {"schedule", "heartbeat", "webhook", "discord"})
        self.assertIn("summarise the deploys", bindings["schedule"]["detail"])
        self.assertIn("every 1h", bindings["schedule"]["detail"])
        self.assertIn("check the queue", bindings["heartbeat"]["detail"])
        self.assertIn("every 10m", bindings["heartbeat"]["detail"])
        path = f"/extensions/webhooks/hooks/{hook}/deliveries"
        webhook = bindings["webhook"]
        self.assertEqual(webhook["label"], "deploys")
        self.assertEqual(
            webhook["old_url"],
            f"http://127.0.0.1:{self.app.connection['webhook_port']}{path}",
        )
        self.assertEqual(
            webhook["new_url"],
            f"http://127.0.0.1:{self.target.connection['webhook_port']}{path}",
        )
        self.assertEqual(bindings["discord"]["label"], "helper")
        self.assertIn("general", bindings["discord"]["detail"])
        self.assertEqual({b["status"] for b in move["bindings"]}, {"pending"})

        # The source is still live, and labelled as moving.
        shown = self.representation()
        self.assertIsNone(shown["moved"])
        self.assertEqual(
            shown["move_pending"], {"transfer_id": transfer, "host": "vassago"}
        )
        with self.app.api("/sessions") as response:
            [listed] = [
                s for s in json.load(response)["items"] if s["id"] == self.session
            ]
        self.assertEqual(listed["move_pending"], shown["move_pending"])

        finished = self.finish(transfer)
        self.assertEqual(finished["state"], "active", finished)
        self.assertIsNone(finished["error"])
        self.assertEqual({b["status"] for b in finished["bindings"]}, {"disarmed"})
        self.assertEqual(self.jobs(), [])
        with self.app.api(bot) as response:
            self.assertFalse(json.load(response)["enabled"])
        shown = self.representation()
        self.assertIsNone(shown["move_pending"])
        self.assertEqual(shown["moved"]["transfer_id"], transfer)
        # A repeat answers the finished move.
        self.assertEqual(self.finish(transfer)["state"], "active")


if __name__ == "__main__":
    unittest.main()
