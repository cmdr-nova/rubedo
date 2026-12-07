"""Moving sessions between this checkout's daemon and an older one.

The older daemon is the reference build that test/reference-daemon.sh pins,
built once outside the checkout and cached. Both daemons are peers of the
running test, each with its own home, and the reference boots with its own
CLI. A move here is the real one: the source's driver reaches the target over
a loopback ssh, as in move_test, stages its bundle there and pumps segments
through its own relay into the target daemon. Host `current` runs commands
against this checkout's daemon and host `reference` against the older one.

A move from an older daemon to a newer one is supported, and must carry the
session whole. A move to an older daemon across a schema change is not. The
pinned build predates the read-only `POST /transfers/check`, so the preflight
can't tell and offers the move; the target then refuses the manifest at
staging as `transfer_target_older`, writing nothing, and the source keeps its
session (see robot-docs/workspaces.md, "Moves between versions"). move_test
covers the check against a target of this build.
"""

import hashlib
import hmac
import json
import os
import shlex
import shutil
import sqlite3
import tempfile
import unittest
import urllib.error
import urllib.parse
import urllib.request
from contextlib import closing
from pathlib import Path
from typing import Any

from _transfer_support import (
    executable,
    idle,
    login_shell,
    preflight,
    read_move,
    remote_bin,
    settled_move,
    start_move,
    wait_for,
)
from harness import (
    OFFLINE,
    ROOT,
    Daemon,
    Provider,
    Reply,
    fresh_prompt,
    operation_id,
    peer_daemon,
    python,
    text,
)
from reference_support import run_reference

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
mkdir -p {root}/remote-"$target"
exec env -i HOME={root}/remote-"$target" ALBEDO_HOME="$(cat {hosts}/"$target")" \
PATH={path} SHELL={login} /bin/sh -c "$*"
"""

PROFILE = "versions"
NOTE = "the cache key is the prefix hash"
WORK = "ship the picker"
VENT = "the relay stalled"
SCHEDULED = "summarise the deploys"
HOOK = "deploys"
DELIVERY = b'{"status":"deployed"}'


def body(
    daemon: Daemon,
    path: str,
    payload: Any = None,
    *,
    method: str | None = None,
    headers: dict[str, str] | None = None,
) -> dict[str, Any]:
    with daemon.api(path, payload, method=method, headers=headers) as response:
        return json.load(response)


class MixedVersionMoves(unittest.TestCase):
    def setUp(self) -> None:
        self.cells: dict[str, str] = {}

        def reply(request: dict[str, Any]) -> Reply:
            prompt = fresh_prompt(request)
            for marker, source in self.cells.items():
                if marker in prompt:
                    return python(source)
            return text("done")

        self.provider = Provider(reply)
        self.addCleanup(self.provider.close)
        self.root = Path(tempfile.mkdtemp(prefix="versions-"))
        self.addCleanup(shutil.rmtree, self.root, True)
        self.hosts = self.root / "hosts"
        self.hosts.mkdir()

        def prepare(daemon: Daemon) -> None:
            config = {
                "providers": {
                    PROFILE: {
                        "extension": "openai",
                        "baseUrl": self.provider.url,
                        "apiKey": "fixture-key",
                        "model": "fixture-model",
                        "protocol": "responses",
                    }
                },
                "active": PROFILE,
            }
            (daemon.home / "config.json").write_text(json.dumps(config))
            (daemon.home / "extensions.json").write_text(
                json.dumps({**OFFLINE, "enabled": {"webhooks": True}})
            )
            daemon.env["PYTHONPATH"] = str(ROOT / "test/fixtures/uv_release")
            daemon.env["PATH"] = self.ssh_path(daemon.env["PATH"])

        def prepare_reference(daemon: Daemon) -> None:
            prepare(daemon)
            run_reference(daemon)

        self.current = peer_daemon("versions-current", prepare)
        self.reference = peer_daemon("versions-reference", prepare_reference)
        (self.hosts / "current").write_text(str(self.current.home))
        (self.hosts / "reference").write_text(str(self.reference.home))
        # Two builds, not one daemon twice.
        self.assertNotEqual(
            body(self.current, "/server")["digest"],
            body(self.reference, "/server")["digest"],
        )

    def ssh_path(self, path: str) -> str:
        """The PATH with the loopback ssh ahead of `path`, written once."""
        local, remote = self.root / "local-bin", self.root / "remote-bin"
        if not local.exists():
            local.mkdir()
            remote_bin(remote)
            executable(
                local / "ssh",
                FAKE_SSH.format(
                    root=self.root,
                    hosts=self.hosts,
                    path=shlex.quote(f"{remote}{os.pathsep}{path}"),
                    login=login_shell(local),
                ),
            )
        return f"{local}{os.pathsep}{path}"

    # -- driving a daemon ----------------------------------------------

    def session(self, daemon: Daemon, workspace: Path) -> str:
        session = operation_id()
        created = body(
            daemon,
            f"/sessions/{session}",
            {"kind": "new", "workspace": str(workspace), "provider_profile": PROFILE},
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        self.assertEqual(created["id"], session)
        return session

    def say(self, daemon: Daemon, session: str, words: str) -> None:
        daemon.api(
            f"/sessions/{session}/inputs/{operation_id()}",
            {"kind": "message", "text": words},
            method="PUT",
        ).close()
        idle(daemon, session)

    def cell(self, daemon: Daemon, session: str, source: str) -> str:
        """Runs `source` as the model's next cell and answers its result."""
        marker = "versions cell " + operation_id()
        self.cells[marker] = source
        self.say(daemon, session, marker)
        results = [
            json.loads(part["value"])
            for entry in self.history(daemon, session)
            if entry["kind"] == "tool_result" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        self.assertTrue(results, f"no cell ran on {daemon.root.name}")
        self.assertEqual(results[-1]["status"], "ok", results[-1])
        return results[-1]["output"]

    def history(self, daemon: Daemon, session: str) -> list[dict[str, Any]]:
        return body(daemon, f"/sessions/{session}/history")["items"]

    def deliver(self, daemon: Daemon, hook: str, secret: str, event: str) -> None:
        signature = (
            "sha256=" + hmac.new(secret.encode(), DELIVERY, hashlib.sha256).hexdigest()
        )
        request = urllib.request.Request(
            f"{daemon.base}/extensions/webhooks/hooks/{hook}/deliveries",
            data=DELIVERY,
            headers={"X-Albedo-Signature": signature, "X-Albedo-Event-Id": event},
        )
        with urllib.request.urlopen(request, timeout=25) as response:
            self.assertLess(response.status, 300)

    def receipts(self, daemon: Daemon, hook: str) -> list[dict[str, Any]]:
        return body(
            daemon, f"/extensions/webhooks/hooks/{hook}/deliveries?state=delivered"
        )["items"]

    def populated(self, daemon: Daemon) -> tuple[str, Path, str]:
        """A session on `daemon` with a transcript, cells, a memory note, a
        work item, a vent, a delivered webhook letter, a schedule and a
        linked workspace: (session, workspace, hook)."""
        workspace = Path(tempfile.mkdtemp(prefix="workspace-", dir=self.root))
        other = Path(tempfile.mkdtemp(prefix="linked-", dir=self.root))
        session = self.session(daemon, workspace)
        self.say(daemon, session, "hello from the source")
        vent = "vent" if daemon is self.reference else "paperclips.vent"
        self.cell(
            daemon,
            session,
            f"memory.append({NOTE!r})\n"
            f"await work.create({WORK!r})\n"
            f"await {vent}('harness', 'moved mid-copy', title={VENT!r})\n"
            "print('cell ran on the source')",
        )
        job = {
            "session_id": session,
            "kind": "recurring",
            "prompt": SCHEDULED,
            "delay_seconds": 3600,
            "every_seconds": 3600,
        }
        with daemon.api("/extensions/schedule/jobs", job) as response:
            self.assertEqual(response.status, 201)
        created = body(
            daemon, "/extensions/webhooks/hooks", {"name": HOOK, "session_id": session}
        )
        hook, secret = created["resource"]["value"]["id"], created["secret"]
        self.deliver(daemon, hook, secret, "deploy-1")
        wait_for(
            lambda: self.receipts(daemon, hook),
            30,
            "the webhook letter was never delivered",
        )
        idle(daemon, session)
        self.link(daemon, workspace, other)
        return session, workspace, hook

    def link(self, daemon: Daemon, workspace: Path, other: Path) -> None:
        def group(path: Path) -> dict[str, Any]:
            query = urllib.parse.urlencode({"workspace": str(path)})
            return body(daemon, f"/extensions/links/groups?{query}")[
                "configuration_resource"
            ]

        mine, theirs = group(workspace), group(other)
        body(
            daemon,
            mine["url"],
            {"other_workspace": str(other), "other_etag": theirs["etag"]},
            headers={"If-Match": mine["etag"]},
        )

    def move(
        self, source: Daemon, session: str, target: str
    ) -> tuple[str, dict[str, Any]]:
        transfer = operation_id()
        start_move(source, session, transfer, target)
        return transfer, settled_move(source, transfer, 120)

    def read(self, daemon: Daemon, transfer: str) -> dict[str, Any]:
        return read_move(daemon, transfer)

    def preflight(self, source: Daemon, session: str, target: str) -> dict[str, Any]:
        return preflight(source, session, target)

    # -- scenarios ------------------------------------------------------

    def moves_and_works(self, source: Daemon, target: Daemon, host: str) -> None:
        session, _workspace, hook = self.populated(source)
        destination = Path(tempfile.mkdtemp(prefix="moved-", dir=self.root))
        where = f"{host}:{destination}"
        found = self.preflight(source, session, where)
        self.assertTrue(found["available"], found)

        transfer, move = self.move(source, session, where)
        self.assertEqual(move["state"], "checklist", move)
        kinds = {binding["kind"] for binding in move["bindings"]}
        self.assertEqual(kinds, {"schedule", "webhook"}, move["bindings"])
        finished = body(source, f"/transfers/{transfer}/finish", {})
        self.assertEqual(finished["state"], "active", finished)
        self.assertIsNone(finished["error"])

        # The source copy refuses input and says where it went.
        with self.assertRaises(urllib.error.HTTPError) as refused:
            source.api(
                f"/sessions/{session}/inputs/{operation_id()}",
                {"kind": "message", "text": "still here?"},
                method="PUT",
            )
        self.assertEqual(refused.exception.code, 409)
        self.assertEqual(json.load(refused.exception)["code"], "session_moved")

        # The target runs the session with everything it carried.
        arrived = body(target, f"/sessions/{session}?tail=0")
        self.assertEqual(arrived["workspace"], str(destination))
        self.assertIsNone(arrived["moved"])
        said = json.dumps(self.history(target, session))
        self.assertIn("hello from the source", said)
        self.assertIn("cell ran on the source", said)
        self.assertIn(f"webhook {HOOK} #", said)
        [receipt] = self.receipts(target, hook)
        self.assertIsNotNone(receipt["delivered_at"])
        self.assertEqual(receipt["session_id"], session)
        jobs = body(target, f"/extensions/schedule/jobs?session_id={session}")
        self.assertEqual([job["value"]["prompt"] for job in jobs["items"]], [SCHEDULED])
        output = self.cell(
            target,
            session,
            "print('cell ran on the target')\n"
            f"print(memory.grep({NOTE!r}))\n"
            "print(sorted(i.title for i in await work.list()))\n"
            "print([v['title'] for v in await paperclips.list()])",
        )
        self.assertIn("cell ran on the target", output)
        self.assertIn(NOTE, output)
        self.assertIn(repr([WORK]), output)
        self.assertIn(VENT, output)
        self.say(target, session, "and a turn on the target")

    def test_a_session_moves_from_the_reference_to_this_daemon(self) -> None:
        self.moves_and_works(self.reference, self.current, "current")

    def test_a_move_to_the_reference_is_refused_and_the_source_keeps_it(self) -> None:
        session, _workspace, _hook = self.populated(self.current)
        # A schema change in a carried table, so the refusal does not wait
        # for this checkout's schema to drift from the pinned reference.
        with closing(sqlite3.connect(self.current.home / "albedo.sqlite")) as db:
            db.execute("ALTER TABLE sessions ADD COLUMN versions_probe TEXT")
            db.commit()
        destination = Path(tempfile.mkdtemp(prefix="moved-", dir=self.root))
        where = f"reference:{destination}"
        # The reference predates the read-only check, so the preflight can't
        # tell and offers the move; nothing is staged there to ask it.
        found = self.preflight(self.current, session, where)
        self.assertTrue(found["available"], found)
        self.assertIsNone(found.get("code"), found)
        self.assertEqual(found["target_daemon"]["home"], str(self.reference.home))

        # Its staging refuses the move as from an older target, naming what
        # it lacks, before it writes a receipt or a staging directory.
        transfer, move = self.move(self.current, session, where)
        self.assertEqual(move["state"], "failed", move)
        self.assertEqual(move["error"]["code"], "transfer_target_older", move)
        self.assertIn("core/sessions here lacks", move["error"]["detail"])
        self.assertIn("versions_probe", move["error"]["detail"])
        with closing(sqlite3.connect(self.reference.home / "albedo.sqlite")) as db:
            staged = db.execute("SELECT COUNT(*) FROM transfers").fetchone()[0]
        self.assertEqual(staged, 0)
        self.assertFalse((self.reference.home / "transfers" / transfer).exists())
        self.assertIsNone(move["target_session_id"])
        self.assertEqual(move["bindings"], [])
        # Nothing went live on the reference, and the source still runs it.
        with self.assertRaises(urllib.error.HTTPError) as absent:
            self.reference.api(f"/sessions/{session}?tail=0")
        self.assertEqual(absent.exception.code, 404)
        self.assertIsNone(body(self.current, f"/sessions/{session}?tail=0")["moved"])
        jobs = body(self.current, f"/extensions/schedule/jobs?session_id={session}")
        self.assertEqual([job["value"]["prompt"] for job in jobs["items"]], [SCHEDULED])
        self.say(self.current, session, "still here")
        self.assertIn("still here", json.dumps(self.history(self.current, session)))


if __name__ == "__main__":
    unittest.main()
