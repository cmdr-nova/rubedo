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
import os
import shlex
import shutil
import sqlite3
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from contextlib import closing
from pathlib import Path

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
    prompt_text,
    python,
    text,
)

FAKE_SSH = """#!/bin/sh
query=
while [ $# -gt 0 ]; do
  case "$1" in
    -o) shift 2 ;;
    -G) query=1; shift ;;
    -*) shift ;;
    *) break ;;
  esac
done
target=$1
shift
[ -n "$query" ] && exit 0
if [ -e {down} ]; then
  echo "ssh: connect to host $target port 22: Network is unreachable" >&2
  exit 255
fi
exec env -i HOME={home} ALBEDO_HOME="$(cat {hosts}/"$target")" PATH={path} SHELL={login} /bin/sh -c "$*"
"""

# The host's login shell. It sources no profile: /etc/profile may replace PATH
# (NixOS's does), dropping the fake host's python3 for the system's or none.
LOGIN_SHELL = """#!/bin/sh
[ "$1" = -l ] && shift
exec /bin/sh "$@"
"""

OWNER = "100000000000000010"
GUILD = "200000000000000001"
CHANNEL = "300000000000000001"
REFUSED = "arrived after this session moved"


def wait_for(predicate, timeout=60, message="condition not met"):
    """`message` may be a function, read when the wait gives up."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        result = predicate()
        if result:
            return result
        time.sleep(0.1)
    raise AssertionError(message() if callable(message) else message)


_fakes: dict[Daemon, FakeDiscord] = {}
_fakes_lock = threading.Lock()


def daemon_fake():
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


def extensions(home):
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

    def setUp(self):
        self.fake = daemon_fake()

        def target_prepare(daemon):
            daemon.env["ALBEDO_DISCORD_API"] = self.fake.api_url
            extensions(daemon.home)

        self.target = peer_daemon("checklist-target", target_prepare)

        def prepare(app):
            root = Path(tempfile.mkdtemp(prefix="host-", dir=app.root))
            self.remote_home = app.root / "remote-home"
            self.hosts = root / "hosts"
            self.down = root / "down"
            self.hosts.mkdir()
            local, remote = app.root / "local-bin", root / "remote-bin"
            for directory in (self.remote_home, local, remote):
                directory.mkdir(exist_ok=True)
            os.symlink(shutil.which("python3") or sys.executable, remote / "python3")
            path = app.daemon.env["PATH"]
            login = local / "loginsh"
            login.write_text(LOGIN_SHELL)
            login.chmod(0o755)
            ssh = local / "ssh"
            ssh.write_text(
                FAKE_SSH.format(
                    down=self.down,
                    hosts=self.hosts,
                    home=self.remote_home,
                    path=shlex.quote(f"{remote}{os.pathsep}{path}"),
                    login=login,
                )
            )
            ssh.chmod(0o755)
            app.daemon.env["PATH"] = f"{local}{os.pathsep}{path}"
            app.env["ALBEDO_DISCORD_API"] = self.fake.api_url
            app.write_extensions({"enabled": {"webhooks": True, "discord": True}})

        self.provider = Provider(lambda _request: text("done"))
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        (self.hosts / "vassago").write_text(str(self.target.home))
        self.destination = Path(tempfile.mkdtemp(prefix="dest-", dir=self.remote_home))
        self.where = f"vassago:{self.destination}"
        self.session = self.app.session()
        self.app.prompt(self.session, "hello").close()
        self.app.idle(self.session)

    # -- fixtures -------------------------------------------------------

    def schedule(self, kind, prompt, delay, every=None):
        job = {
            "session_id": self.session,
            "kind": kind,
            "prompt": prompt,
            "delay_seconds": delay,
        }
        if every is not None:
            job["every_seconds"] = every
        with self.app.api("/extensions/schedule/jobs", job) as response:
            self.assertEqual(response.status, 201)

    def jobs(self):
        with self.app.api(
            f"/extensions/schedule/jobs?session_id={self.session}"
        ) as response:
            return json.load(response)["items"]

    def hook(self):
        with self.app.api(
            "/extensions/webhooks/hooks",
            {"name": "deploys", "session_id": self.session},
        ) as response:
            created = json.load(response)
        return created["resource"]["value"]["id"], created["secret"]

    def deliver(self, base, hook, secret, event_id):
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

    def bot(self):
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

    def read(self, transfer):
        with self.app.api(f"/transfers/{transfer}") as response:
            return json.load(response)

    def to_checklist(self):
        transfer = operation_id()
        with self.app.api(
            f"/sessions/{self.session}/move",
            {"transfer_id": transfer, "target": self.where},
        ) as response:
            self.assertEqual(response.status, 202)
        move = wait_for(
            lambda: (
                (move := self.read(transfer))["state"]
                in ("checklist", "active", "failed")
                and move
            ),
            90,
            lambda: f"the move never reached its checklist: {self.read(transfer)}",
        )
        self.assertEqual(move["state"], "checklist", move)
        return transfer, move

    def finish(self, transfer):
        with self.app.api(f"/transfers/{transfer}/finish", {}) as response:
            self.assertEqual(response.status, 200)
            return json.load(response)

    def representation(self):
        with self.app.api(f"/sessions/{self.session}?tail=0") as response:
            return json.load(response)

    def execute(self, session, source):
        """Runs one python cell in `session` and waits for its turn to end."""
        marker = "checklist cell " + operation_id()
        answer = self.provider.script

        def dispatch(request):
            messages = request.get("messages", request.get("input", []))
            if messages[-1].get("role") == "user" and prompt_text(request) == marker:
                return python(source)
            return answer(request)

        self.provider.script = dispatch
        try:
            self.app.prompt(session, marker).close()
            self.app.idle(session)
        finally:
            self.provider.script = answer

    def notes(self):
        """The refusal notes in the session's latest history."""
        items = self.app.history(self.session)["items"]
        return [item for item in items if REFUSED in json.dumps(item)]

    # -- scenarios ------------------------------------------------------

    def test_the_checklist_lists_every_binding_and_finish_disarms_them(self):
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

    def test_a_moved_session_refuses_what_still_arrives_once_and_runs_nothing(self):
        hook, secret = self.hook()
        transfer, move = self.to_checklist()
        [webhook] = [b for b in move["bindings"] if b["kind"] == "webhook"]
        self.assertEqual(self.finish(transfer)["state"], "active")
        turns = len(self.provider.requests)
        log = self.app.home / "daemon.log"

        # A schedule that reaches a moved session (made after the move, as a
        # binding the checklist never saw would be) does not run here.
        self.schedule("once", "run the report", 0, None)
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

    def test_mail_to_a_moved_session_goes_back_to_its_sender(self):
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

        def bounced():
            with closing(
                sqlite3.connect(self.app.home / "albedo.sqlite", timeout=10)
            ) as db:
                return db.execute(
                    "SELECT sender,sender_name,body FROM mail WHERE recipient=? AND sender=? ORDER BY created_at",
                    (sender, self.session),
                ).fetchall()

        letters = wait_for(
            lambda: len(found := bounced()) == 2 and found,
            30,
            lambda: f"the sender was not written back to: {bounced()}",
        )
        name = letters[0][1]
        self.assertTrue(name)
        for _sender, _name, body in letters:
            self.assertEqual(
                body,
                f"not delivered: {name} moved to vassago ({self.session}); resend there",
            )
        self.app.idle(sender)
        # The bounce answers the request: the sender awaits nothing.
        self.execute(
            sender,
            "opened = await mail.open()\n"
            "assert opened['awaiting'] == [], opened\n"
            "print('nothing awaited')",
        )
        [cell] = [
            entry
            for entry in self.app.history(sender)["items"]
            if entry["kind"] == "tool_result"
        ][-1:]
        self.assertIn("nothing awaited", json.dumps(cell))
        # Its sender was told; the moved session's own transcript has no note.
        self.assertEqual(self.notes(), [])

    def test_what_the_source_took_after_its_export_is_skipped_by_the_target(self):
        hook, secret = self.hook()
        transfer, _move = self.to_checklist()
        # Still live here: the sender has not been pointed elsewhere yet.
        status, accepted = self.deliver(self.app.base, hook, secret, "late-event")
        self.assertEqual(status, 202)
        self.app.idle(self.session)
        self.assertEqual(self.finish(transfer)["state"], "active")

        target_intake = f"http://127.0.0.1:{self.target.connection['webhook_port']}"
        status, again = self.deliver(target_intake, hook, secret, "late-event")
        self.assertEqual(status, 202)
        self.assertEqual(again["delivery_id"], accepted["delivery_id"])
        with closing(
            sqlite3.connect(self.target.home / "albedo.sqlite", timeout=10)
        ) as db:
            self.assertEqual(
                db.execute(
                    "SELECT count(*) FROM webhook_deliveries WHERE event_key='late-event'"
                ).fetchone()[0],
                0,
            )
        # A new event still arrives there.
        status, fresh = self.deliver(target_intake, hook, secret, "new-event")
        self.assertEqual(status, 202)
        self.assertNotEqual(fresh["delivery_id"], accepted["delivery_id"])

    def test_a_checklist_left_for_later_survives_a_restart_and_finishes(self):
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

    def test_a_finish_that_cannot_reach_the_target_resumes_where_it_stopped(self):
        hook, secret = self.hook()
        transfer, _move = self.to_checklist()
        status, _accepted = self.deliver(self.app.base, hook, secret, "to-report")
        self.assertEqual(status, 202)
        self.app.idle(self.session)
        self.down.touch()

        stopped = self.finish(transfer)
        self.assertEqual(stopped["state"], "checklist", stopped)
        self.assertEqual(stopped["error"]["code"], "target_unreachable")
        self.assertEqual({b["status"] for b in stopped["bindings"]}, {"disarmed"})
        shown = self.representation()
        self.assertIsNone(shown["moved"])
        self.assertEqual(shown["move_pending"]["transfer_id"], transfer)

        self.down.unlink()
        finished = self.finish(transfer)
        self.assertEqual(finished["state"], "active", finished)
        self.assertIsNone(finished["error"])
        with closing(
            sqlite3.connect(self.target.home / "albedo.sqlite", timeout=10)
        ) as db:
            self.assertEqual(
                db.execute(
                    "SELECT count(*) FROM transfer_occurrences WHERE kind='webhook' AND key='to-report'"
                ).fetchone()[0],
                1,
            )


if __name__ == "__main__":
    unittest.main()
