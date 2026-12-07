"""The disarm checklist that ends a move to another daemon.

Once the target is live a move waits at `checklist` with every binding the
source would still act on: schedules, heartbeats, webhooks and the discord
bot. Finish disarms them, tells the target what the source ran since its
export and marks the sessions moved; whatever still reaches a moved session
is refused once with a note in its transcript, and then quietly. The source
reaches the target over the loopback ssh move_test.py describes; a `down`
switch makes the target unreachable.
"""

import atexit
import hashlib
import hmac
import json
import shutil
import sqlite3
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from contextlib import closing
from pathlib import Path
from typing import Any

from _transfer_support import (
    finish_move,
    loopback_ssh,
    read_move,
    settled_move,
    start_move,
    wait_for,
)
from discord_fake_support import FakeDiscord
from harness import (
    OFFLINE,
    Albedo,
    Daemon,
    Provider,
    Reply,
    current_daemon,
    exclusive_class,
    fresh_prompt,
    operation_id,
    peer_daemon,
    python,
    text,
)

OWNER = "100000000000000010"
GUILD = "200000000000000001"
CHANNEL = "300000000000000001"
REFUSED = "arrived after this session moved"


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
# their daemon's fake Discord; one test restarts the source daemon
@exclusive_class
class MoveChecklistTests(unittest.TestCase):
    remote_home: Path
    hosts: Path
    down: Path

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
            self.down = loopback.down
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

    def deliver(
        self, base: str, hook: str, secret: str, event_id: str
    ) -> tuple[int, dict[str, Any]]:
        body = b'{"status":"deployed"}'
        signature = (
            "sha256=" + hmac.new(secret.encode(), body, hashlib.sha256).hexdigest()
        )
        request = urllib.request.Request(
            f"{base}/extensions/webhooks/hooks/{hook}/deliveries",
            data=body,
            headers={"X-Albedo-Signature": signature, "X-Albedo-Event-Id": event_id},
        )
        try:
            with urllib.request.urlopen(request, timeout=25) as response:
                return response.status, json.load(response)
        except urllib.error.HTTPError as refused:
            return refused.code, json.load(refused)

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

    def read(self, transfer: str) -> dict[str, Any]:
        return read_move(self.app, transfer)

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

    def execute(self, session: str, source: str) -> None:
        """Runs one python cell in `session` and waits for its turn to end."""
        marker = "checklist cell " + operation_id()
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            if fresh_prompt(request) == marker:
                return python(source)
            return answer(request)

        self.provider.script = dispatch
        try:
            self.app.prompt(session, marker).close()
            self.app.idle(session)
        finally:
            self.provider.script = answer

    def notes(self) -> list[dict[str, Any]]:
        """The refusal notes in the session's latest history."""
        items = self.app.history(self.session)["items"]
        return [item for item in items if REFUSED in json.dumps(item)]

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

    def test_a_moved_session_refuses_what_still_arrives_once_and_runs_nothing(
        self,
    ) -> None:
        hook, secret = self.hook()
        transfer, move = self.to_checklist()
        [webhook] = [b for b in move["bindings"] if b["kind"] == "webhook"]
        self.assertEqual(self.finish(transfer)["state"], "active")
        turns = len(self.provider.requests)
        log = self.app.home / "daemon.log"

        # A moved session takes no new schedule here.
        with self.assertRaises(urllib.error.HTTPError) as refused:
            self.schedule("once", "run the report", 0, None)
        self.assertEqual(refused.exception.code, 404)
        # One that still reaches it, as a binding the checklist never saw
        # would, does not run here.
        with (
            closing(sqlite3.connect(self.app.home / "albedo.sqlite", timeout=10)) as db,
            db,
        ):
            db.execute(
                "INSERT INTO schedules(session, kind, prompt, next_at,"
                " created_at, updated_at) VALUES(?, 'once', 'run the report',"
                " 0, '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')",
                (self.session,),
            )
        wait_for(lambda: self.jobs() == [], 30, "the moved session's schedule stayed")
        wait_for(lambda: len(self.notes()) == 1, 30, "no note for the refused schedule")

        status, problem = self.deliver(self.app.base, hook, secret, "after-1")
        self.assertEqual(status, 410)
        self.assertEqual(problem["code"], "session_moved")
        self.assertIn(webhook["new_url"], problem["detail"])
        wait_for(lambda: len(self.notes()) == 2, 30, "no note for the refused delivery")
        notes = json.dumps(self.notes())
        self.assertIn("Scheduled once", notes)
        self.assertIn("A delivery to webhook deploys", notes)
        self.assertIn(f"moved to vassago ({self.where})", notes)

        quiet_from = log.stat().st_size
        for event in ("after-2", "after-3"):
            status, problem = self.deliver(self.app.base, hook, secret, event)
            self.assertEqual(status, 410)
            self.assertIn(webhook["new_url"], problem["detail"])
        time.sleep(2)
        self.assertEqual(len(self.notes()), 2)
        self.assertEqual(len(self.provider.requests), turns)
        with closing(
            sqlite3.connect(self.app.home / "albedo.sqlite", timeout=10)
        ) as db:
            self.assertEqual(
                db.execute(
                    "SELECT count(*) FROM webhook_deliveries WHERE hook=?", (hook,)
                ).fetchone()[0],
                0,
            )
        later = log.read_bytes()[quiet_from:].decode(errors="replace")
        self.assertNotIn("moves:", later)
        self.assertNotIn(self.session, later)

    def test_mail_to_a_moved_session_goes_on_to_where_it_moved(self) -> None:
        transfer, _move = self.to_checklist()
        finished = self.finish(transfer)
        self.assertEqual(finished["state"], "active", finished)
        sender = self.app.session()
        self.app.prompt(sender, "hello").close()
        self.app.idle(sender)

        self.execute(
            sender,
            f"await mail.request({self.session!r}, 'please review')\n"
            f"await mail.submit({self.session!r}, 'and a note')",
        )

        def arrived() -> list[tuple[str]]:
            with closing(
                sqlite3.connect(self.target.home / "albedo.sqlite", timeout=10)
            ) as db:
                return db.execute(
                    "SELECT body FROM mail WHERE recipient=? ORDER BY created_at",
                    (self.session,),
                ).fetchall()

        wait_for(
            lambda: {("please review",), ("and a note",)} <= set(arrived()),
            30,
            lambda: f"the letters never reached the target: {arrived()}",
        )
        # Nothing was written back, and the moved session here has no note.
        with closing(
            sqlite3.connect(self.app.home / "albedo.sqlite", timeout=10)
        ) as db:
            self.assertEqual(
                db.execute(
                    "SELECT count(*) FROM mail WHERE recipient=? AND sender=?",
                    (sender, self.session),
                ).fetchone()[0],
                0,
            )
        self.assertEqual(self.notes(), [])

    def test_a_finish_just_after_the_target_came_back_reaches_it(self) -> None:
        """A probe that failed seconds before finish, as one the source's
        letter collection makes under load, must not refuse finish once the
        target is back: finish probes again instead of answering the cached
        failure."""
        hook, secret = self.hook()
        transfer, _move = self.to_checklist()
        # Something to report, so finish connects to the target.
        status, accepted = self.deliver(self.app.base, hook, secret, "late-event")
        self.assertEqual(status, 202)
        self.app.idle(self.session)
        self.down.touch()
        with self.app.api("/hosts/vassago/probe", {}) as response:
            observation = json.load(response)
        observation = wait_for(
            lambda: (host := self.host_state("vassago")) != "probing" and host,
            15,
            "the probe never answered",
        )
        self.assertEqual(observation, "unreachable")
        self.down.unlink()
        finished = self.finish(transfer)
        self.assertEqual(finished["state"], "active", finished)

        # Moved hooks arrive on the target turned off and without a signing
        # secret. Turned on, they reject every key until re-armed via rotate.
        target_intake = f"http://127.0.0.1:{self.target.connection['webhook_port']}"
        status, _ = self.deliver(target_intake, hook, secret, "late-event")
        self.assertEqual(status, 404)
        configuration = f"/extensions/webhooks/hooks/{hook}?view=configuration"
        with self.target.api(configuration) as response:
            self.assertFalse(json.load(response)["enabled"])
            etag = response.headers["ETag"]
        with self.target.api(
            configuration,
            {"enabled": True},
            method="PATCH",
            headers={"If-Match": etag},
        ) as response:
            self.assertEqual(response.status, 200)
            response.read()
        for candidate in (secret, ""):
            status, problem = self.deliver(target_intake, hook, candidate, "late-event")
            self.assertEqual(status, 403)
            self.assertEqual(problem["code"], "invalid_signature")

        with self.target.api(f"/extensions/webhooks/hooks/{hook}") as response:
            self.assertEqual(response.status, 200)
            etag = response.headers["ETag"]
            response.read()
        with self.target.api(
            f"/extensions/webhooks/hooks/{hook}/secret",
            {"secret": secret},
            headers={"If-Match": etag},
        ) as response:
            self.assertEqual(response.status, 200)

        # The target's webhook intake knows the event the source took: the
        # sender's retry is answered with the same delivery, not stored again,
        # and a new event still arrives there.
        status, again = self.deliver(target_intake, hook, secret, "late-event")
        self.assertEqual(status, 202)
        self.assertEqual(again["delivery_id"], accepted["delivery_id"])
        with closing(
            sqlite3.connect(self.target.home / "albedo.sqlite", timeout=10)
        ) as db:
            self.assertEqual(
                db.execute(
                    "SELECT count(*) FROM webhook_deliveries WHERE "
                    "event_key='late-event'"
                ).fetchone()[0],
                0,
            )
        status, fresh = self.deliver(target_intake, hook, secret, "new-event")
        self.assertEqual(status, 202)
        self.assertNotEqual(fresh["delivery_id"], accepted["delivery_id"])

    def host_state(self, target: str) -> str:
        with self.app.api(f"/hosts?target={target}") as response:
            [host] = json.load(response)["items"]
        return host["state"]

    def test_a_checklist_left_for_later_survives_a_restart_and_finishes(self) -> None:
        self.schedule("recurring", "nightly digest", 86400, 86400)
        transfer, move = self.to_checklist()
        self.app.restart()
        resumed = self.read(transfer)
        self.assertEqual(resumed["state"], "checklist")
        self.assertEqual(resumed["bindings"], move["bindings"])
        self.assertEqual(self.representation()["move_pending"]["transfer_id"], transfer)
        # Still live until finished: it takes input.
        self.app.prompt(self.session, "still here").close()
        self.app.idle(self.session)

        finished = self.finish(transfer)
        self.assertEqual(finished["state"], "active", finished)
        self.assertEqual(self.jobs(), [])
        self.assertIsNotNone(self.representation()["moved"])


if __name__ == "__main__":
    unittest.main()
