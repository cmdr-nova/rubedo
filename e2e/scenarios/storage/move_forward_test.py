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
import sqlite3
import sys
import tempfile
from contextlib import ExitStack, closing
from pathlib import Path
from types import TracebackType
from typing import Any, Self

from harness import (
    Albedo,
    Daemon,
    Provider,
    Reply,
    fresh_prompt,
    operation_id,
    python,
    text,
)
from scenario_support._transfer_support import (
    drop_relays,
    finish_move,
    idle,
    loopback_ssh,
    settled_move,
    start_move,
    wait_for,
)


def rows(home: Path | str, sql: str, *args: Any) -> list[Any]:
    with closing(sqlite3.connect(Path(home) / "albedo.sqlite", timeout=10)) as db:
        return db.execute(sql, args).fetchall()


class Forwarding:
    """A parent here and its child moved to vassago, with what the tests
    need to drive both daemons."""

    remote_home: Path
    hosts: Path

    def __enter__(self) -> Self:
        self.stack = ExitStack()
        try:

            def prepare(app: Albedo) -> None:
                loopback = loopback_ssh(
                    app, Path(tempfile.mkdtemp(prefix="host-", dir=app.root))
                )
                self.remote_home = loopback.remote_home
                self.hosts = loopback.hosts

            self.provider = self.stack.enter_context(
                Provider(lambda _request: text("done"))
            )
            self.app = self.stack.enter_context(
                Albedo(self.provider, protocol="responses", prepare=prepare)
            )

            def target_prepare(peer: Daemon) -> None:
                # The source's profile, with its key: the moved child runs there.
                for name in ("config.json", "creds.json"):
                    if (self.app.home / name).exists():
                        (self.app.home / name).copy(
                            peer.home / name, preserve_metadata=True
                        )

            self.target = self.app.peer("forward-target", prepare=target_prepare)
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
            assert move["state"] == "checklist", move
            assert finish_move(self.app, transfer)["state"] == "active"
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(
        self,
        exc_type: type[BaseException] | None,
        exc: BaseException | None,
        tb: TracebackType | None,
    ) -> None:
        self.stack.__exit__(exc_type, exc, tb)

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
        [cell] = [item for item in items if item["kind"] == "tool"][-1:]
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


def test_a_moved_child_writes_to_its_parent_here() -> None:
    with Forwarding() as forwarding:
        forwarding.execute(
            forwarding.app,
            forwarding.parent,
            f"await mail.request({forwarding.child!r}, 'report back')",
        )
        wait_for(
            lambda: forwarding.arrived(
                forwarding.target.home, forwarding.child, "report back"
            ),
            30,
        )
        idle(forwarding.target, forwarding.child)
        cell = forwarding.execute(
            forwarding.target,
            forwarding.child,
            "import time\n"
            "sent = time.time()\n"
            "r = await mail.submit('parent', 'reporting from vassago')\n"
            "print('SENT', sent, r.status, r.forwarding)",
        )
        assert "SENT" in cell
        sent = float(cell.split("SENT ", 1)[1].split(" ", 1)[0])
        [(_, sender, _, created)] = wait_for(
            lambda: forwarding.arrived(
                forwarding.app.home, forwarding.parent, "reporting from vassago"
            ),
            30,
            "the parent never got the letter",
        )
        assert sender == forwarding.child
        latency = created / 1000 - sent
        print(f"collect latency {latency:.3f}s", file=sys.stderr)
        assert latency < 5
        # The answer closes the request on the side that opened it.
        idle(forwarding.app, forwarding.parent)
        cell = forwarding.execute(
            forwarding.app,
            forwarding.parent,
            "print('AWAITING', (await mail.open())['awaiting'])",
        )
        assert "AWAITING []" in cell

        # The long-poll survives its connection dying: the source opens it
        # again and the next letter still comes.
        drop_relays(forwarding.remote_home)
        forwarding.execute(
            forwarding.target,
            forwarding.child,
            "await mail.submit('parent', 'after the drop')",
        )
        wait_for(
            lambda: forwarding.arrived(
                forwarding.app.home, forwarding.parent, "after the drop"
            ),
            60,
            "the parent never got the letter sent after the connection dropped",
        )
