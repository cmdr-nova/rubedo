"""Mail between two daemons after a move.

The source daemon's PATH holds a loopback ssh, as in move_test, whose host
`vassago` runs commands with ALBEDO_HOME set to the peer daemon's home and
a login shell that reads no profile. There is no ssh the other way: the
target never reaches the source, as with a laptop.

A child of a session moves to vassago; its parent stays here. A letter goes to
it through the source's pusher, and its letters to "parent" come back through
the long-poll the source keeps open, also after that connection drops. Only
two assembled daemons and their relay show this. A letter the target never
takes bounces by forwarding_bounce_test.gleam.
"""

import json
import shutil
import sqlite3
import sys
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from typing import Any

from _transfer_support import (
    drop_relays,
    finish_move,
    idle,
    loopback_ssh,
    settled_move,
    start_move,
    wait_for,
)
from harness import (
    Albedo,
    Daemon,
    Provider,
    Reply,
    exclusive_class,
    fresh_prompt,
    operation_id,
    peer_daemon,
    python,
    text,
)


def rows(home: Path | str, sql: str, *args: Any) -> list[Any]:
    with closing(sqlite3.connect(Path(home) / "albedo.sqlite", timeout=10)) as db:
        return db.execute(sql, args).fetchall()


class Forwarding(unittest.TestCase):
    """A parent here and its child moved to vassago, with what the tests
    need to drive both daemons. It has no tests of its own."""

    remote_home: Path
    hosts: Path

    def setUp(self) -> None:

        def prepare(app: Albedo) -> None:
            loopback = loopback_ssh(
                app, Path(tempfile.mkdtemp(prefix="host-", dir=app.root))
            )
            self.remote_home = loopback.remote_home
            self.hosts = loopback.hosts

        self.provider = Provider(lambda _request: text("done"))
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

        def target_prepare(peer: Daemon) -> None:
            # The source's profile, with its key: the moved child runs there.
            for name in ("config.json", "creds.json"):
                if (self.app.home / name).exists():
                    shutil.copy(self.app.home / name, peer.home / name)

        self.target = peer_daemon("forward-target", prepare=target_prepare)
        (self.hosts / "vassago").write_text(str(self.target.home))
        destination = Path(tempfile.mkdtemp(prefix="dest-", dir=self.remote_home))

        self.parent = self.app.session()
        self.app.prompt(self.parent, "hello").close()
        self.app.idle(self.parent)
        self.child = operation_id()
        self.app.api(
            f"/sessions/{self.child}",
            {
                "kind": "child",
                "parent_id": self.parent,
                "address": "kid",
                "name": "kid",
                "initial_input_id": operation_id(),
                "task": "wait for letters",
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        ).close()
        self.app.idle(self.child, timeout=60)
        self.app.idle(self.parent, timeout=60)

        transfer = operation_id()
        start_move(self.app, self.child, transfer, f"vassago:{destination}")
        move = settled_move(self.app, transfer, 90)
        self.assertEqual(move["state"], "checklist", move)
        self.assertEqual(finish_move(self.app, transfer)["state"], "active")

    def execute(self, daemon: Albedo | Daemon, session: str, source: str) -> str:
        """Runs one python cell in `session` on `daemon` (the app or the
        target) and answers the cell's tool result as text."""
        marker = "forward cell " + operation_id()
        answer = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            if fresh_prompt(request) == marker:
                return python(source)
            return answer(request)

        self.provider.script = dispatch
        try:
            daemon.api(
                f"/sessions/{session}/inputs/{operation_id()}",
                {"kind": "message", "text": marker},
                method="PUT",
            ).close()
            idle(daemon, session)
        finally:
            self.provider.script = answer
        with daemon.api(f"/sessions/{session}/history") as response:
            items = json.load(response)["items"]
        [cell] = [item for item in items if item["kind"] == "tool_result"][-1:]
        return json.dumps(cell)

    def arrived(self, home: Path | str, recipient: str, body: str) -> list[Any]:
        return rows(
            home,
            (
                "SELECT id,sender,sender_name,created_at FROM mail WHERE recipient=? "
                "AND body=?"
            ),
            recipient,
            body,
        )


# exclusive: the daemon's PATH holds the loopback ssh, and a test kills its
# relays
@exclusive_class
class MoveForwardTests(Forwarding):
    def test_a_moved_child_writes_to_its_parent_here(self) -> None:
        self.execute(
            self.app, self.parent, f"await mail.request({self.child!r}, 'report back')"
        )
        wait_for(lambda: self.arrived(self.target.home, self.child, "report back"), 30)
        idle(self.target, self.child)
        cell = self.execute(
            self.target,
            self.child,
            "import time\n"
            "sent = time.time()\n"
            "r = await mail.submit('parent', 'reporting from vassago')\n"
            "print('SENT', sent, r.status, r.forwarding)",
        )
        self.assertIn("SENT", cell)
        sent = float(cell.split("SENT ", 1)[1].split(" ", 1)[0])
        [(_, sender, _, created)] = wait_for(
            lambda: self.arrived(self.app.home, self.parent, "reporting from vassago"),
            30,
            "the parent never got the letter",
        )
        self.assertEqual(sender, self.child)
        latency = created / 1000 - sent
        print(f"collect latency {latency:.3f}s", file=sys.stderr)
        self.assertLess(latency, 5)
        # The answer closes the request on the side that opened it.
        idle(self.app, self.parent)
        cell = self.execute(
            self.app, self.parent, "print('AWAITING', (await mail.open())['awaiting'])"
        )
        self.assertIn("AWAITING []", cell)

        # The long-poll survives its connection dying: the source opens it
        # again and the next letter still comes.
        drop_relays(self.remote_home)
        self.execute(
            self.target, self.child, "await mail.submit('parent', 'after the drop')"
        )
        wait_for(
            lambda: self.arrived(self.app.home, self.parent, "after the drop"),
            60,
            "the parent never got the letter sent after the connection dropped",
        )


if __name__ == "__main__":
    unittest.main()
