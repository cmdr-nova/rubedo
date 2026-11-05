"""Moving a session's state to another daemon: export, staging, readiness.

Two daemons with separate homes: the shared one is the source, a private one
the target. The test is the pump between them, chunk by chunk, as the /cd
move's transport is. Nothing staged may become a live session on the target.
"""

from contextlib import closing
import hashlib
import os
import stat
import json
import sqlite3
import threading
import unittest
import urllib.error
import urllib.request

from harness import Albedo, Daemon, Provider, operation_id, python, text

# A valid PNG, so the session's history references a stored image.
PNG = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"

_target = None
_target_lock = threading.Lock()


def target_daemon():
    """One private target daemon for this module's tests."""
    global _target
    with _target_lock:
        if _target is None:
            _target = Daemon("transfer-target")
            _target.boot()
        return _target


class Refused(Exception):
    """A daemon's problem answer: status and decoded body."""

    def __init__(self, code, body):
        super().__init__(f"{code}: {body}")
        self.code = code
        self.body = body


def request(daemon, method, path, data=None, content_type="application/json"):
    """A raw request, for bodies and answers that are not JSON objects."""
    headers = {"Authorization": f"Bearer {daemon.connection['token']}"}
    if data is not None:
        headers["Content-Type"] = content_type
    req = urllib.request.Request(
        daemon.base + path, data=data, method=method, headers=headers
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as response:
            return response.read()
    except urllib.error.HTTPError as failure:
        raise Refused(failure.code, json.loads(failure.read())) from None


def refusal(call):
    try:
        call()
    except Refused as refused:
        return refused.code, refused.body
    raise AssertionError("the request was not refused")


class TransferTests(unittest.TestCase):
    def setUp(self):
        self.cells = [
            "print('kernel ran')",
            "memory.append('a note the target must receive')",
        ]

        def script(request):
            if request["input"][-1].get("role") == "user" and self.cells:
                return python(self.cells.pop(0))
            return text("summary of the older conversation")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses")
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.target = target_daemon()

    def source_rows(self, table, session):
        path = self.app.home / "albedo.sqlite"
        with closing(sqlite3.connect(f"file:{path}?mode=ro", uri=True)) as db:
            return db.execute(
                f"SELECT count(*) FROM {table} WHERE session=?", (session,)
            ).fetchone()[0]

    def folded_session(self):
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
        for prompt in ("second", "third", "fourth"):
            self.app.prompt(session, prompt + " " + "x" * 6000).close()
            self.app.idle(session)
        with self.app.api(
            f"/sessions/{session}/compaction", {"strategy": "coding-lcm"}
        ) as response:
            self.assertEqual(json.load(response)["state"], "compacted")
        self.app.idle(session)
        with self.app.api(
            "/extensions/webhooks/hooks",
            {"name": f"moved-{self.provider.route}", "session_id": session},
        ) as response:
            self.secret = json.load(response)["secret"]
        return session

    def export(self, transfer, session):
        return request(
            self.app.daemon,
            "POST",
            f"/transfers/{transfer}/export",
            json.dumps({"session_id": session}).encode(),
        )

    def pump(self, transfer, manifest, skip=()):
        """Copies every segment in chunks, as the transport does."""
        for index, segment in enumerate(manifest["segments"]):
            if index in skip:
                continue
            offset = 0
            while offset < segment["bytes"]:
                chunk = request(
                    self.app.daemon,
                    "GET",
                    f"/transfers/{transfer}/export/segments/{index}?offset={offset}",
                )
                request(
                    self.target,
                    "PUT",
                    f"/transfers/{transfer}/import/segments/{index}?offset={offset}",
                    chunk,
                    "application/octet-stream",
                )
                offset += len(chunk)

    def stage(self, transfer, text):
        return json.loads(
            request(self.target, "PUT", f"/transfers/{transfer}/import", text)
        )

    def ready(self, transfer):
        return json.loads(
            request(self.target, "POST", f"/transfers/{transfer}/import/ready")
        )

    def segment(self, manifest, owner, name):
        return next(
            (i, s)
            for i, s in enumerate(manifest["segments"])
            if s["owner"] == owner and s["name"] == name
        )

    def test_staged_import_carries_the_whole_snapshot_and_stays_inactive(self):
        session = self.folded_session()
        transfer = operation_id()
        text = self.export(transfer, session)
        manifest = json.loads(text)
        self.assertEqual(manifest["sessions"], [session])
        self.assertGreater(manifest["watermark"], 0)
        for table in ("transcript", "provider_requests"):
            _, segment = self.segment(manifest, "core", table)
            self.assertEqual(segment["rows"], self.source_rows(table, session), table)
        self.assertEqual(self.segment(manifest, "core", "images")[1]["rows"], 1)
        self.assertGreater(self.segment(manifest, "python", "cells")[1]["rows"], 0)
        nodes = self.segment(manifest, "lcm-memory", "lcm_compaction_node")[1]
        self.assertEqual(
            nodes["rows"], self.source_rows("lcm_compaction_node", session)
        )
        self.assertGreater(nodes["rows"], 0)
        memory_index, memory = self.segment(manifest, "memory", "memory/memory.md")
        # The export is the same transfer when asked again.
        self.assertEqual(self.export(transfer, session), text)

        status = self.stage(transfer, text)
        self.assertEqual(status["state"], "staging")
        self.assertEqual(status["received"], [0] * len(manifest["segments"]))
        self.pump(transfer, manifest)
        status = self.ready(transfer)
        self.assertEqual(status["state"], "ready")
        self.assertEqual(status["received"], [s["bytes"] for s in manifest["segments"]])
        staged = (
            self.target.home / "transfers" / transfer / "import" / f"{memory_index}.seg"
        )
        self.assertIn(b"a note the target must receive", staged.read_bytes())
        self.assertEqual(
            hashlib.sha256(staged.read_bytes()).hexdigest(), memory["digest"]
        )
        # Staging is inactive: the target has no such session yet.
        code, _ = refusal(lambda: request(self.target, "GET", f"/sessions/{session}"))
        self.assertEqual(code, 404)
        # The hook's secret travels only inside private segment files.
        root = self.target.home / "transfers" / transfer
        for path in [root, *root.rglob("*")]:
            mode = stat.S_IMODE(os.stat(path).st_mode)
            self.assertEqual(mode, 0o700 if path.is_dir() else 0o600, path)
        hooks = self.segment(manifest, "webhooks", "webhook_hooks")[0]
        self.assertIn(
            self.secret.encode(), (root / "import" / f"{hooks}.seg").read_bytes()
        )
        self.assertNotIn(self.secret, text.decode())
        receipts = self.target.home / "albedo.sqlite"
        with closing(sqlite3.connect(f"file:{receipts}?mode=ro", uri=True)) as db:
            for row in db.execute("SELECT manifest FROM transfers"):
                self.assertNotIn(self.secret, row[0])
        for log in self.target.home.glob("*.log"):
            self.assertNotIn(self.secret, log.read_text(errors="replace"))
        # Readiness and staging are idempotent.
        self.assertEqual(self.ready(transfer)["state"], "ready")
        self.assertEqual(self.stage(transfer, text)["state"], "ready")

    def test_a_transfer_id_keeps_its_intent(self):
        session = self.app.session()
        other = self.app.session()
        transfer = operation_id()
        text = self.export(transfer, session)
        code, body = refusal(lambda: self.export(transfer, other))
        self.assertEqual((code, body["code"]), (409, "transfer_conflict"))
        self.stage(transfer, text)
        changed = json.loads(text)
        changed["watermark"] += 1
        code, body = refusal(lambda: self.stage(transfer, json.dumps(changed).encode()))
        self.assertEqual((code, body["code"]), (409, "transfer_conflict"))

    def test_a_corrupted_segment_is_named_and_can_be_sent_again(self):
        session = self.folded_session()
        transfer = operation_id()
        text = self.export(transfer, session)
        manifest = json.loads(text)
        index, segment = self.segment(manifest, "core", "transcript")
        self.stage(transfer, text)
        self.pump(transfer, manifest, skip={index})
        good = request(
            self.app.daemon, "GET", f"/transfers/{transfer}/export/segments/{index}"
        )
        bad = bytes([good[0] ^ 1]) + good[1:]
        path = f"/transfers/{transfer}/import/segments/{index}?offset=0"
        request(self.target, "PUT", path, bad, "application/octet-stream")
        # A resend of other bytes over what arrived is refused, not merged.
        code, body = refusal(
            lambda: request(self.target, "PUT", path, good, "application/octet-stream")
        )
        self.assertEqual((code, body["code"]), (409, "segment_conflict"))
        code, body = refusal(lambda: self.ready(transfer))
        self.assertEqual((code, body["code"]), (409, "segment_invalid"))
        self.assertIn(f"segment {index} (core/transcript)", body["detail"])
        status = json.loads(
            request(self.target, "GET", f"/transfers/{transfer}/import")
        )
        self.assertEqual(status["received"][index], 0)
        self.pump(
            transfer, manifest, skip=set(range(len(manifest["segments"]))) - {index}
        )
        self.assertEqual(self.ready(transfer)["state"], "ready")
        self.assertEqual(segment["bytes"], len(good))

    def test_a_table_version_the_target_does_not_know_is_refused(self):
        session = self.app.session()
        transfer = operation_id()
        manifest = json.loads(self.export(transfer, session))
        _, segment = self.segment(manifest, "python", "cells")
        segment["version"] = 99
        code, body = refusal(
            lambda: self.stage(transfer, json.dumps(manifest).encode())
        )
        self.assertEqual((code, body["code"]), (422, "transfer_version"))
        self.assertIn("extension python", body["detail"])
        self.assertIn("version 99", body["detail"])
        self.assertIn("version 1", body["detail"])


if __name__ == "__main__":
    unittest.main()
