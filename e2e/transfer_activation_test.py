"""Activating a staged move on the target: the imported session goes live
whole, numbered after the target's own rows, or not at all.

The shared daemon is the source and a peer daemon the target; the test pumps
segments between them as the move's transport does. The target already has
sessions of its own, so every imported number moves by a non-zero offset, and
the owners' own readers must still resolve them: history pages, a rewind to a
remapped position, a shell capture found by its history position, a fold's
expansion, the moved memory note, and a new turn.
"""

import base64
import hashlib
import hmac
import json
import re
import shlex
import sqlite3
import struct
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Collection, Iterator
from contextlib import closing
from hashlib import sha256
from pathlib import Path
from typing import Any

from _transfer_support import (
    activate,
    answer,
    deliver,
    exported,
    find_segment,
    idle,
    import_status,
    ready,
    refusal,
    request,
    send,
    stage,
)
from harness import (
    Albedo,
    Daemon,
    Provider,
    Reply,
    conversation,
    operation_id,
    peer_daemon,
    python,
    text,
    wait_until,
)

PNG = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"

NOTE = "a note the target must receive"


def cells(data: bytes) -> list[Any]:
    """Decodes one exported row's typed cells (the codec's framing)."""
    values: list[Any] = []
    at = 0
    while at < len(data):
        tag = data[at]
        at += 1
        if tag == 0:
            values.append(None)
        elif tag == 1:
            values.append(struct.unpack(">q", data[at : at + 8])[0])
            at += 8
        elif tag == 2:
            values.append(struct.unpack(">d", data[at : at + 8])[0])
            at += 8
        else:
            size = struct.unpack(">I", data[at : at + 4])[0]
            raw = data[at + 4 : at + 4 + size]
            values.append(raw.decode() if tag == 3 else raw)
            at += 4 + size
    return values


def encode(values: list[Any]) -> bytes:
    parts = []
    for value in values:
        if value is None:
            parts.append(b"\0")
        elif isinstance(value, int):
            parts.append(b"\1" + struct.pack(">q", value))
        elif isinstance(value, float):
            parts.append(b"\2" + struct.pack(">d", value))
        else:
            raw = value.encode() if isinstance(value, str) else value
            tag = b"\3" if isinstance(value, str) else b"\4"
            parts.append(tag + struct.pack(">I", len(raw)) + raw)
    row = b"".join(parts)
    return struct.pack(">I", len(row)) + row


def rows(segment: bytes) -> Iterator[list[Any]]:
    at = 0
    while at < len(segment):
        size = struct.unpack(">I", segment[at : at + 4])[0]
        yield cells(segment[at + 4 : at + 4 + size])
        at += 4 + size


class ActivationTests(unittest.TestCase):
    def setUp(self) -> None:
        self.script = {}

        def reply(request: dict[str, Any]) -> Reply:
            last = request["input"][-1]
            if last.get("type") == "function_call_output":
                return text("done")
            said = json.dumps(last.get("content", ""))
            for marker, cell in self.script.items():
                if marker in said:
                    return python(cell)
            return text("summary of the older conversation")

        self.provider = Provider(reply)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses")
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        profile = self.app.profile

        def configure(daemon: Daemon) -> None:
            config = {
                "providers": {
                    profile: {
                        "extension": "openai",
                        "baseUrl": self.provider.url,
                        "apiKey": "fixture-key",
                        "model": "fixture-model",
                        "protocol": "responses",
                    }
                },
                "active": profile,
            }
            (daemon.home / "config.json").write_text(json.dumps(config))

        self.target = peer_daemon("activation-target", prepare=configure)
        self.destination = Path(tempfile.mkdtemp(prefix="moved-", dir=self.target.root))
        self.neighbour = self.target_session()

    # ---- helpers -----------------------------------------------------------

    def target_session(self) -> str:
        session = operation_id()
        answer(
            self.target,
            "PUT",
            f"/sessions/{session}",
            {
                "kind": "new",
                "workspace": str(self.destination),
                "name": "activation neighbour",
                "provider_profile": self.app.profile,
            },
            {"If-None-Match": "*"},
        )
        self.say(self.target, session, "hello from the target's own session")
        return session

    def say(self, daemon: Daemon, session: str, words: str) -> float:
        started = time.monotonic()
        answer(
            daemon,
            "PUT",
            f"/sessions/{session}/inputs/{operation_id()}",
            {"kind": "message", "text": words},
        )
        admitted = time.monotonic() - started
        self.settle(daemon, session)
        return admitted

    def settle(self, daemon: Daemon, session: str) -> None:
        idle(daemon, session, 30)

    def history(self, daemon: Daemon, session: str) -> list[dict[str, Any]]:
        return answer(daemon, "GET", f"/sessions/{session}/history")["items"]

    def shell(self, session: str, command: str) -> str:
        command_id = operation_id()
        path = f"/sessions/{session}/shell-commands/{command_id}"
        self.app.api(path, {"command": command}, method="PUT").close()

        def done() -> bool:
            with self.app.api(path) as response:
                shell = json.load(response)["shell_command"]
            return shell["status"] != "running" and shell["history_seq"] is not None

        wait_until(done, 15, f"shell command {command_id} did not finish")
        return command_id

    def folded_session(self) -> str:
        """Images, a cell, a memory note, a shell capture longer than its
        excerpt, and a coding-lcm fold."""
        self.script = {
            "run a cell": "print('kernel ran')",
            "remember this": f"memory.append({NOTE!r})",
        }
        session = self.app.session()
        self.app.api(
            f"/sessions/{session}/inputs/{operation_id()}",
            {
                "kind": "message",
                "text": "look at this " + "x" * 6000,
                "images": [{"mime_type": "image/png", "data": PNG}],
            },
            method="PUT",
        ).close()
        self.app.idle(session)
        self.shell_id = self.shell(
            session,
            shlex.join(
                [
                    sys.executable,
                    "-c",
                    'import sys; sys.stdout.write("h"*70000+"captured-tail")',
                ]
            ),
        )
        for prompt in ("run a cell", "remember this", "second", "third", "fourth"):
            self.app.prompt(session, prompt + " " + "x" * 6000).close()
            self.app.idle(session)
        response = self.app.compact(session, {"strategy": "coding-lcm"})
        self.assertEqual(response["state"], "compacted")
        self.app.idle(session)
        return session

    def stage(self, transfer: str, manifest_text: bytes, segments: list[bytes]) -> None:
        """Stages the manifest into the destination, sends every segment's
        bytes and readies it."""
        status = deliver(
            self.target, transfer, manifest_text, segments, self.destination
        )
        self.assertEqual(status["state"], "ready")

    def moved(self, session: str) -> tuple[str, dict[str, Any], list[bytes]]:
        """Exports `session`, stages and readies it on the target."""
        transfer, manifest, segments = self.exported(session)
        self.stage(transfer, json.dumps(manifest).encode(), segments)
        return transfer, manifest, segments

    def activate(self, transfer: str) -> dict[str, Any]:
        return activate(self.target, transfer)

    def status(self, transfer: str) -> dict[str, Any]:
        return import_status(self.target, transfer)

    def until(
        self, transfer: str, states: Collection[str], seconds: float = 120
    ) -> dict[str, Any]:
        seen: dict[str, Any] = {}

        def reached() -> bool:
            seen.update(self.status(transfer))
            return seen["state"] in states

        wait_until(reached, seconds, f"transfer {transfer} stayed {seen}")
        return seen

    def receipt(self, transfer: str) -> dict[str, Any]:
        path = self.target.home / "albedo.sqlite"
        with closing(sqlite3.connect(f"file:{path}?mode=ro", uri=True)) as db:
            return json.loads(
                db.execute(
                    "SELECT activation FROM transfers WHERE id=? AND role='import'",
                    (transfer,),
                ).fetchone()[0]
            )

    def target_rows(self, table: str, session: str) -> int:
        path = self.target.home / "albedo.sqlite"
        with closing(sqlite3.connect(f"file:{path}?mode=ro", uri=True)) as db:
            return db.execute(
                f"SELECT count(*) FROM {table} WHERE session=?", (session,)
            ).fetchone()[0]

    def enlarged(
        self, session: str, extra: int
    ) -> tuple[str, dict[str, Any], list[bytes]]:
        """A real export of `session` whose transcript segment is padded with
        `extra` copies of its first row, numbered after its last: an import
        large enough to take many batches."""
        transfer, manifest, segments = self.exported(session)
        index, segment = find_segment(manifest, "core", "transcript")
        columns = segment["columns"]
        found = list(rows(segments[index]))
        seq = columns.index("seq")
        top = max(row[seq] for row in found)
        template = found[0]
        padding = b"".join(
            encode([top + 1 + n if i == seq else v for i, v in enumerate(template)])
            for n in range(extra)
        )
        data = segments[index] + padding
        segments[index] = data
        segment.update(
            rows=segment["rows"] + extra,
            bytes=len(data),
            digest=hashlib.sha256(data).hexdigest(),
        )
        return transfer, manifest, segments

    def exported(self, session: str) -> tuple[str, dict[str, Any], list[bytes]]:
        return exported(self.app.daemon, session)

    def gone(self, path: Path) -> None:
        """The staged directory goes in the step after the state commits, so a
        crash between them leaves it to startup; until then a reader can see
        the new state with the directory still there (3-7 ms under load)."""
        wait_until(lambda: not path.exists(), 10, f"{path} was not removed")

    # ---- tests -------------------------------------------------------------

    def test_imported_request_history_does_not_count_as_target_usage(self) -> None:
        # Filter before aggregation: other tests can fill the top-model list.
        query = urllib.parse.urlencode({"provider": f"responses:{self.provider.url}"})

        def calls_on(daemon: Daemon) -> int:
            summary = answer(daemon, "GET", f"/usage?{query}")
            return sum(day["calls"] for day in summary["days"])

        session = self.app.session(name="usage transfer")
        self.app.prompt(session, "a call made on the source").close()
        self.app.idle(session)
        source_calls, target_calls = calls_on(self.app.daemon), calls_on(self.target)
        self.assertEqual(source_calls, 1)
        self.assertEqual(target_calls, 1)
        transfer, _, _ = self.moved(session)
        self.activate(transfer)
        self.assertIsNone(self.until(transfer, {"active"})["error"])
        # The imported request really exists, but the destination did not
        # execute it. Retrying activation also cannot count it again.
        self.assertEqual(self.target_rows("provider_requests", session), 1)
        self.assertEqual(calls_on(self.target), target_calls)
        self.activate(transfer)
        self.assertEqual(calls_on(self.target), target_calls)
        self.assertEqual(calls_on(self.app.daemon), source_calls)
        self.say(self.target, session, "a new call made on the target")
        self.assertEqual(calls_on(self.target), target_calls + 1)
        self.assertEqual(calls_on(self.app.daemon), source_calls)

    def test_activation_preserves_the_targets_existing_inbox_order(self) -> None:
        # An attached-only row stays queued without waking the session.
        # A prepended row can have position zero and a later timestamp.
        path = self.target.home / "albedo.sqlite"
        with closing(sqlite3.connect(path)) as db, db:
            db.executemany(
                "INSERT INTO mail(id,recipient,sender_name,kind,body,created_at,"
                "position,deliver) VALUES(?,?,'test','note',?,?,?,'attach')",
                [
                    ("earlier", self.neighbour, "earlier", 10, 1),
                    ("prepended", self.neighbour, "prepended", 20, 0),
                ],
            )

        def queue_ids() -> list[str]:
            queue = answer(
                self.target, "GET", f"/extensions/mail/sessions/{self.neighbour}/queue"
            )
            return [item["id"] for item in queue["items"]]

        self.assertEqual(queue_ids(), ["prepended", "earlier"])
        session = self.app.session(name="unrelated transfer")
        self.app.prompt(session, "history to transfer").close()
        self.app.idle(session)
        transfer, _, _ = self.moved(session)
        self.activate(transfer)
        self.assertIsNone(self.until(transfer, {"active"})["error"])
        self.assertEqual(queue_ids(), ["prepended", "earlier"])

    def test_rewind_after_move_does_not_reuse_an_archive_of_replaced_replies(
        self,
    ) -> None:
        session = self.app.session()
        prompts = [f"snapcompact rewind turn {i} " + "x" * 6000 for i in range(4)]
        for prompt in prompts:
            self.say(self.app.daemon, session, prompt)
        compact = self.app.compact(session, {"strategy": "snapcompact"})
        self.assertEqual(compact["state"], "compacted")

        transfer, _, _ = self.moved(session)
        self.activate(transfer)
        self.until(transfer, {"active"})

        def request_after(prompt: str) -> list[dict[str, Any]]:
            start = len(self.provider.requests)
            self.say(self.target, session, prompt)
            return self.provider.requests[start]["request"]["input"]

        def has_frame(inputs: list[dict[str, Any]]) -> bool:
            return any(
                part.get("type") == "input_image"
                for item in inputs
                if isinstance(item.get("content"), list)
                for part in item["content"]
            )

        self.assertTrue(has_frame(request_after("read the transferred archive")))
        checkpoints = answer(
            self.target, "GET", f"/sessions/{session}/history?view=checkpoints"
        )["items"]
        cut = next(
            row["checkpoint_id"]
            for row in checkpoints
            if row["preview"]["text"].startswith("snapcompact rewind turn 0")
        )
        answer(
            self.target, "POST", f"/sessions/{session}/rewind", {"checkpoint_id": cut}
        )

        self.script["snapcompact rewind turn 0"] = "print('replacement reply')"
        for prompt in prompts:
            request_after(prompt)
        replayed = request_after("read the replacement history")
        self.assertFalse(has_frame(replayed), "the old archive came back after replay")
        self.assertIn("replacement reply", json.dumps(replayed))

    def test_moved_rows_still_link_to_the_calls_that_produced_and_sent_them(
        self,
    ) -> None:
        session = self.app.session(name="links transfer")
        self.app.prompt(session, "a call made on the source").close()
        self.app.idle(session)
        transfer, _, _ = self.moved(session)
        self.activate(transfer)
        self.assertIsNone(self.until(transfer, {"active"})["error"])
        path = self.target.home / "albedo.sqlite"
        with closing(sqlite3.connect(f"file:{path}?mode=ro", uri=True)) as db:
            calls = {
                row[0]
                for row in db.execute(
                    "SELECT id FROM provider_requests WHERE session=?", (session,)
                )
            }
            links = db.execute(
                "SELECT produced_by, first_sent_by FROM transcript WHERE session=? "
                "ORDER BY seq",
                (session,),
            ).fetchall()
        linked = [call for row in links for call in row if call is not None]
        self.assertTrue(linked, links)
        self.assertLessEqual(set(linked), calls, links)

    def test_a_folded_session_goes_live_numbered_after_the_targets_rows(self) -> None:
        session = self.folded_session()
        before = self.history(self.app.daemon, session)
        original_bytes = b"snapshot from the previous Python interpreter"
        original = (
            Path("kernels")
            / f"{session}.state.originals"
            / f"{sha256(original_bytes).hexdigest()}.state"
        )
        source = self.app.daemon.home / original
        source.parent.mkdir(parents=True, exist_ok=True)
        source.write_bytes(original_bytes)
        transfer, manifest, _ = self.moved(session)
        # Ready is still inert.
        code, _ = refusal(lambda: request(self.target, "GET", f"/sessions/{session}"))
        self.assertEqual(code, 404)

        accepted = self.activate(transfer)
        self.assertIn(accepted["state"], ("importing", "installing", "active"))
        done = self.until(transfer, {"active"})
        self.assertIsNone(done["error"])
        self.assertEqual(done["session_id"], session)
        self.assertEqual(done["rows"]["done"], done["rows"]["total"])
        self.assertEqual(self.activate(transfer)["state"], "active")

        self.assertEqual((self.target.home / original).read_bytes(), original_bytes)

        # One offset per sequence, recorded; the staged segments are gone.
        offsets = {
            o["sequence"]: o["offset"] for o in self.receipt(transfer)["offsets"]
        }
        self.assertGreater(offsets["transcript"], 0)
        self.gone(self.target.home / "transfers" / transfer / "import")

        # History reads the same, at shifted positions.
        after = self.history(self.target, session)

        def shape(items: list[dict[str, Any]]) -> list[tuple[str, list[str]]]:
            # What each item says: its kind and every text in it. Ids, sizes
            # and addresses name positions, which moved.
            def texts(value: Any) -> list[str]:
                if isinstance(value, dict):
                    return [
                        t
                        for key, part in value.items()
                        for t in ([part] if key == "text" else texts(part))
                    ]
                if isinstance(value, list):
                    return [t for part in value for t in texts(part)]
                return []

            return [(i["kind"], texts(i)) for i in items]

        self.assertEqual(shape(after), shape(before))
        self.assertTrue(any(said for _, said in shape(after)))
        image = re.search(r'"(/sessions/[^"]+/history/\d+/image-0)"', json.dumps(after))
        assert image is not None
        self.assertEqual(
            request(self.target, "GET", image.group(1)), base64.b64decode(PNG)
        )
        moved = [i["position"] - offsets["transcript"] for i in after]
        self.assertEqual(moved, [i["position"] for i in before])
        configuration = answer(self.target, "GET", f"/sessions/{session}/configuration")
        self.assertEqual(configuration["workspace"], str(self.destination))

        # The shell capture is found by its shifted history position, and its
        # file, beyond the excerpt, moved with it.
        shell = answer(
            self.target, "GET", f"/sessions/{session}/shell-commands/{self.shell_id}"
        )["shell_command"]
        item = next(i for i in after if i["kind"] == "shell_command")
        self.assertEqual(shell["history_seq"], item["position"])
        page = answer(
            self.target,
            "GET",
            f"/sessions/{session}/shell-commands/{self.shell_id}/output?offset=69990",
        )
        self.assertIn("captured-tail", json.dumps(page))

        # A new turn runs there: the fold expands and the note is in memory.
        self.script = {
            "after the move": "page = await lcm.list()\n"
            "node = page['folds'][-1]['id']\n"
            "print(await lcm.expand(node))\n"
            "print(memory.read())",
        }
        sent = len(self.provider.requests)
        self.say(self.target, session, "after the move")
        output = json.dumps(conversation(self.provider.requests[-1]["request"]))
        self.assertGreater(len(self.provider.requests), sent)
        self.assertIn("look at this", output)
        self.assertIn(NOTE, output)

        # A rewind cuts at a remapped position.
        checkpoints = answer(
            self.target, "GET", f"/sessions/{session}/history?view=checkpoints"
        )["items"]
        cut = next(
            c["checkpoint_id"]
            for c in checkpoints
            if c["preview"]["text"].startswith("third")
        )
        answer(
            self.target, "POST", f"/sessions/{session}/rewind", {"checkpoint_id": cut}
        )
        users = [
            json.dumps(i.get("content"))
            for i in self.history(self.target, session)
            if i["kind"] == "user"
        ]
        self.assertTrue(any("second" in u for u in users))
        self.assertFalse(any("third" in u for u in users))

    def test_activation_waits_for_ready_and_refuses_a_held_key(self) -> None:
        session = self.app.session()
        taken = operation_id()
        self.app.api(
            f"/sessions/{session}/inputs/{taken}",
            {"kind": "message", "text": "an input whose id the target holds"},
            method="PUT",
        ).close()
        self.app.idle(session)
        transfer, manifest, segments = self.exported(session)
        stage(self.target, transfer, json.dumps(manifest).encode(), self.destination)
        code, body = refusal(lambda: self.activate(transfer))
        self.assertEqual((code, body["code"]), (409, "transfer_state"))
        for index, data in enumerate(segments):
            send(self.target, transfer, index, data)
        ready(self.target, transfer)

        # An unrelated target session already used that operation id.
        answer(
            self.target,
            "PUT",
            f"/sessions/{self.neighbour}/inputs/{taken}",
            {"kind": "message", "text": "the same id, here first"},
        )
        self.settle(self.target, self.neighbour)
        self.activate(transfer)
        refused = self.until(transfer, {"ready"})
        self.assertEqual(refused["error"]["code"], "transfer_collision")
        self.assertIn("core/operations", refused["error"]["detail"])
        self.assertEqual(self.target_rows("transcript", session), 0)
        code, _ = refusal(lambda: request(self.target, "GET", f"/sessions/{session}"))
        self.assertEqual(code, 404)

    def stage_large_import(self) -> tuple[str, str, int]:
        session = self.app.session()
        self.app.prompt(session, "a small session to pad").close()
        self.app.idle(session)
        transfer, manifest, segments = self.enlarged(session, 30000)
        total = find_segment(manifest, "core", "transcript")[1]["rows"]
        self.stage(transfer, json.dumps(manifest).encode(), segments)
        return session, transfer, total

    def assert_import_live(self, session: str, transfer: str, total: int) -> None:
        done = self.until(transfer, {"active"})
        self.assertIsNone(done["error"])
        self.assertEqual(self.target_rows("transcript", session), total)
        preview = answer(self.target, "GET", f"/sessions/{session}?tail=0")["preview"]
        self.assertEqual(preview["transcript_count"], total)

    def test_a_large_import_resumes_after_a_crash(self) -> None:
        session, transfer, total = self.stage_large_import()
        path = self.target.home / "albedo.sqlite"
        checkpoint = "interrupt transcript import"
        # Abort a later batch so the real worker leaves a durable, partial cursor.
        with closing(sqlite3.connect(path)) as db:
            session_literal = db.execute("SELECT quote(?)", (session,)).fetchone()[0]
            db.execute(
                "CREATE TRIGGER interrupt_import BEFORE INSERT ON transcript "
                f"WHEN NEW.session = {session_literal} "
                "AND (SELECT count(*) FROM transcript WHERE session = NEW.session) >= "
                "1024 "
                f"BEGIN SELECT RAISE(ABORT, '{checkpoint}'); END"
            )

        def interrupted() -> bool:
            status = self.status(transfer)
            error = status["error"]
            if error is None:
                self.assertEqual(status["state"], "importing", status)
                return False
            self.assertEqual(status["state"], "importing", status)
            self.assertIn(checkpoint, error["detail"])
            return True

        self.activate(transfer)
        wait_until(interrupted, 60, "import did not reach the interruption checkpoint")
        partial = self.target_rows("transcript", session)
        self.assertGreater(partial, 0)
        self.assertLess(partial, total)
        code, _ = refusal(lambda: request(self.target, "GET", f"/sessions/{session}"))
        self.assertEqual(code, 404)
        self.say(self.target, self.neighbour, "writes while the import is incomplete")
        pid = self.target.connection["pid"]

        def release_checkpoint() -> None:
            with closing(sqlite3.connect(path)) as db:
                db.execute("DROP TRIGGER interrupt_import")

        self.target.restart(crash=True, prepare=release_checkpoint)
        self.assertNotEqual(
            self.target.connection["pid"], pid, "target did not restart"
        )
        self.assert_import_live(session, transfer, total)

    def test_an_install_interrupted_before_the_flip_resumes_without_reapplying(
        self,
    ) -> None:
        session = self.folded_session()
        transfer, manifest, segments = self.moved(session)
        staged = self.target.home / "transfers" / transfer / "import"
        kept = {path.name: path.read_bytes() for path in staged.iterdir()}
        self.activate(transfer)
        self.until(transfer, {"active"})
        counts = {
            table: self.target_rows(table, session)
            for table in ("transcript", "provider_requests", "shell_commands")
        }
        capture = self.target.home / "shell-output" / session / self.shell_id

        def interrupted(_daemon: Daemon) -> None:
            # As a crash after the last batch and before the flip leaves it.
            staged.mkdir(parents=True)
            for name, data in kept.items():
                (staged / name).write_bytes(data)
            capture.unlink()
            path = self.target.home / "albedo.sqlite"
            with closing(sqlite3.connect(path)) as db:
                db.execute(
                    (
                        "UPDATE transfers SET state='installing' WHERE id=? AND "
                        "role='import'"
                    ),
                    (transfer,),
                )
                db.execute(
                    "UPDATE sessions SET stage='importing' WHERE id=?", (session,)
                )
                db.commit()

        self.target.restart(prepare=lambda: interrupted(self.target))
        self.until(transfer, {"active"})
        self.assertTrue(capture.exists())
        for table, count in counts.items():
            self.assertEqual(self.target_rows(table, session), count, table)
        self.gone(staged)
        self.say(self.target, session, "still answers after the resumed install")

    def test_moves_carry_receipts_across_daemon_versions(self) -> None:
        """An export carries mail and webhook deliveries in the columns daemons
        before letters were filed carry, so either can import it; and receipts
        an older daemon exported, with letters it posted unfiled, show on this
        one as soon as the import goes live. A hook leaves without its key and
        turned off; one an older daemon exported with its key arrives unable
        to verify with it, and the move names it to set up again."""
        # The target serves the webhooks resources, as the shared daemon does.
        self.target.install_shared_features()
        session = self.app.session(name="webhook receipts move")
        with self.app.api(
            "/extensions/webhooks/hooks",
            {"name": f"moved-{self.provider.route}", "session_id": session},
        ) as response:
            created = json.load(response)
        hook, secret = created["resource"]["value"]["id"], created["secret"]
        label = created["resource"]["value"]["name"]
        route = f"/extensions/webhooks/hooks/{hook}/deliveries"
        body = b'{"status":"down"}'
        signature = "sha256=" + hmac.new(secret.encode(), body, sha256).hexdigest()
        delivery = json.loads(
            urllib.request.urlopen(
                urllib.request.Request(
                    self.app.base + route,
                    data=body,
                    headers={"X-Albedo-Signature": signature},
                ),
                timeout=25,
            ).read()
        )["delivery_id"]
        self.app.idle(session)

        transfer, manifest, segments = self.exported(session)
        columns = {
            ("core", "mail"): MAIL_COLUMNS,
            ("webhooks", "webhook_deliveries"): DELIVERY_COLUMNS,
        }
        for (owner, name), expected in columns.items():
            self.assertEqual(
                find_segment(manifest, owner, name)[1]["columns"], expected
            )
        # What a daemon from before letters were filed exports: the same
        # letter, with no key.
        index, segment = find_segment(manifest, "core", "mail")
        key = segment["columns"].index("key")
        data = b"".join(
            encode([None if i == key else v for i, v in enumerate(row)])
            for row in rows(segments[index])
        )
        segments[index] = data
        segment.update(bytes=len(data), digest=hashlib.sha256(data).hexdigest())
        # The hook leaves without its key and turned off, since a daemon from
        # before staged secrets reads the secret column as the key.
        index, segment = find_segment(manifest, "webhooks", "webhook_hooks")
        self.assertNotIn(secret.encode(), segments[index])
        hooks = [
            dict(zip(segment["columns"], row, strict=True))
            for row in rows(segments[index])
        ]
        self.assertEqual([row["enabled"] for row in hooks], [0])
        # What such a daemon exports: the key itself, turned on, with no
        # column marking a reference.
        kept = [column for column in segment["columns"] if column != "secret_ref"]
        data = b"".join(
            encode([{**row, "secret": secret, "enabled": 1}[c] for c in kept])
            for row in hooks
        )
        segments[index] = data
        segment.update(
            columns=kept, bytes=len(data), digest=hashlib.sha256(data).hexdigest()
        )
        self.stage(transfer, json.dumps(manifest).encode(), segments)
        self.activate(transfer)
        status = self.until(transfer, {"active"})
        self.assertIsNone(status["error"])
        self.assertTrue(any(label in note for note in status["lost"]), status)
        # The key the archive carried verifies nothing here.
        with self.assertRaises(urllib.error.HTTPError) as refused:
            urllib.request.urlopen(
                urllib.request.Request(
                    self.target.base + route,
                    data=body,
                    headers={"X-Albedo-Signature": signature},
                ),
                timeout=25,
            )
        self.assertEqual(json.load(refused.exception)["code"], "invalid_signature")

        def receipts(state: str) -> list[str]:
            found = answer(self.target, "GET", f"{route}?state={state}")
            return [item["id"] for item in found["items"]]

        self.assertEqual(receipts("delivered"), [delivery])
        self.assertEqual(receipts("pending"), [])


# The columns daemons before letters were filed export for these tables. A
# daemon refuses a segment whose columns its table lacks, so a move to such a
# daemon works only while these stay the same.
MAIL_COLUMNS = [
    "id",
    "recipient",
    "sender",
    "sender_name",
    "kind",
    "body",
    "created_at",
    "delivered_at",
    "delivery_owner",
    "attempts",
    "last_error",
    "position",
    "display",
    "payload",
    "dropped_at",
    "deliver",
    "key",
    "held_until",
]
DELIVERY_COLUMNS = [
    "id",
    "hook",
    "name",
    "session",
    "body",
    "body_sha256",
    "event_key",
    "received_at",
    "delivered_at",
    "attempts",
    "last_error",
]


if __name__ == "__main__":
    unittest.main()
