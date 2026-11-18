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
import unittest

from _transfer_support import (
    export,
    ready,
    refusal,
    request,
    find_segment,
    stage,
)
from harness import Albedo, Provider, operation_id, peer_daemon, python, text

# A valid PNG, so the session's history references a stored image.
PNG = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"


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
        self.target = peer_daemon("transfer-target")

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
        response = self.app.compact(session, {"strategy": "coding-lcm"})
        self.assertEqual(response["state"], "compacted")
        self.app.idle(session)
        with self.app.api(
            "/extensions/webhooks/hooks",
            {"name": f"moved-{self.provider.route}", "session_id": session},
        ) as response:
            self.secret = json.load(response)["secret"]
        return session

    def export(self, transfer, session):
        return export(self.app.daemon, transfer, session)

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
        return stage(self.target, transfer, text, self.target.root)

    def ready(self, transfer):
        return ready(self.target, transfer)

    def test_an_empty_exported_chunk_can_be_sent_and_repeated(self):
        self.cells.clear()
        session = self.app.session()
        self.app.prompt(session, "history to transfer").close()
        self.app.idle(session)
        transfer = operation_id()
        manifest_text = self.export(transfer, session)
        manifest = json.loads(manifest_text)
        index, segment = find_segment(manifest, "core", "transcript_traces")
        self.assertEqual(segment["bytes"], 0)
        self.stage(transfer, manifest_text)

        chunk = request(
            self.app.daemon,
            "GET",
            f"/transfers/{transfer}/export/segments/{index}?offset=0",
        )
        self.assertEqual(chunk, b"")
        for _ in range(2):
            status = request(
                self.target,
                "PUT",
                f"/transfers/{transfer}/import/segments/{index}?offset=0",
                chunk,
                "application/octet-stream",
            )
            self.assertEqual(json.loads(status)["state"], "staging")

        self.pump(transfer, manifest)
        self.assertEqual(self.ready(transfer)["state"], "ready")

    def test_staged_import_carries_the_whole_snapshot_and_stays_inactive(self):
        session = self.folded_session()
        transfer = operation_id()
        text = self.export(transfer, session)
        manifest = json.loads(text)
        self.assertEqual(manifest["sessions"], [session])
        self.assertGreater(manifest["watermark"], 0)
        for table in ("transcript", "provider_requests"):
            _, segment = find_segment(manifest, "core", table)
            self.assertEqual(segment["rows"], self.source_rows(table, session), table)
        self.assertEqual(find_segment(manifest, "core", "images")[1]["rows"], 1)
        self.assertGreater(find_segment(manifest, "python", "cells")[1]["rows"], 0)
        nodes = find_segment(manifest, "lcm-memory", "lcm_compaction_node")[1]
        self.assertEqual(
            nodes["rows"], self.source_rows("lcm_compaction_node", session)
        )
        self.assertGreater(nodes["rows"], 0)
        memory_index, memory = find_segment(manifest, "memory", "memory/memory.md")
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
        hooks = find_segment(manifest, "webhooks", "webhook_hooks")[0]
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
        index, segment = find_segment(manifest, "core", "transcript")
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

    def test_conflicting_overlap_does_not_overwrite_a_partial_segment(self) -> None:
        self.cells.clear()
        session = self.app.session()
        self.app.prompt(session, "history to transfer").close()
        self.app.idle(session)
        transfer = operation_id()
        manifest_text = self.export(transfer, session)
        manifest = json.loads(manifest_text)
        index, _ = find_segment(manifest, "core", "transcript")
        self.stage(transfer, manifest_text)
        path = f"/transfers/{transfer}/import/segments/{index}"
        good = request(
            self.app.daemon, "GET", f"/transfers/{transfer}/export/segments/{index}"
        )
        self.assertGreater(len(good), 2)

        def send_at(offset: int, chunk: bytes) -> list[int]:
            response = request(
                self.target,
                "PUT",
                f"{path}?offset={offset}",
                chunk,
                "application/octet-stream",
            )
            return json.loads(response)["received"]

        self.assertEqual(send_at(0, good[:2])[index], 2)
        conflict = bytes([good[1] ^ 1]) + good[2:]
        code, problem = refusal(lambda: send_at(1, conflict))
        self.assertEqual((code, problem["code"]), (409, "segment_conflict"))
        self.assertEqual(send_at(0, good[:2])[index], 2)
        self.assertEqual(send_at(1, good[1:])[index], len(good))
        self.pump(transfer, manifest, skip={index})
        self.assertEqual(self.ready(transfer)["state"], "ready")

    def test_a_table_version_the_target_does_not_know_is_refused(self):
        session = self.app.session()
        transfer = operation_id()
        manifest = json.loads(self.export(transfer, session))
        _, segment = find_segment(manifest, "python", "cells")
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
