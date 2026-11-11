"""Session setup, ingress failures, workspace repair, and image and file inspection."""

import base64
import hashlib
import re
import json
from pathlib import Path
import sqlite3
import time
import urllib.error
import urllib.parse

from harness import exclusive, operation_id, python, text as reply

from image_limits_test import png
from integration_support import IntegrationScenario, contents


class IntegrationTest(IntegrationScenario):
    # exclusive: changes scheduler timing and installs a global database trigger
    @exclusive
    def test_scheduler_reports_a_failed_occurrence_write_and_retries(self):
        def prepare(app):
            app.env["ALBEDO_SCHEDULE_TICK_MS"] = "50"

        app = self.app_for("chat_completions", prepare=prepare)
        session = app.session()
        with sqlite3.connect(app.home / "albedo.sqlite") as db:
            db.execute(
                "CREATE TRIGGER reject_advance BEFORE DELETE ON schedules "
                "BEGIN SELECT RAISE(FAIL, 'fixture advance failed'); END"
            )
            db.execute(
                "INSERT INTO schedules(session,kind,prompt,next_at) VALUES(?,'once',?,0)",
                (session, "scheduled fixture"),
            )
        deadline = time.monotonic() + 15
        while "fixture advance failed" not in (app.home / "daemon.log").read_text():
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.05)
        self.assertIn(
            "schedule occurrence could not be advanced",
            (app.home / "daemon.log").read_text(),
        )
        with sqlite3.connect(app.home / "albedo.sqlite") as db:
            self.assertEqual(
                db.execute("SELECT COUNT(*) FROM schedules").fetchone()[0], 1
            )
            db.execute("DROP TRIGGER reject_advance")
        while True:
            with sqlite3.connect(app.home / "albedo.sqlite") as db:
                if db.execute("SELECT COUNT(*) FROM schedules").fetchone()[0] == 0:
                    break
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.05)
        app.idle(session)
        self.assertTrue(self.provider.requests)

    # exclusive: renames the global session_family table
    @exclusive
    def test_deletion_refuses_a_failed_child_lookup(self):
        app = self.app_for("chat_completions")
        session = app.session()
        with app.api(f"/sessions/{session}?view=configuration") as response:
            response.read()
            etag = response.headers["ETag"]
        family = app.family_revision(session)
        with sqlite3.connect(app.home / "albedo.sqlite") as db:
            db.execute("ALTER TABLE session_family RENAME TO unavailable_family")
        for scope in ("leaf", "subtree"):
            with self.subTest(scope=scope):
                with self.assertRaises(urllib.error.HTTPError) as caught:
                    app.api(
                        f"/sessions/{session}?view=configuration&scope={scope}"
                        f"&family_revision={family}",
                        method="DELETE",
                        headers={"If-Match": etag},
                    ).close()
                self.assertGreaterEqual(caught.exception.code, 400)
                with sqlite3.connect(app.home / "albedo.sqlite") as db:
                    self.assertIsNotNone(
                        db.execute(
                            "SELECT id FROM sessions WHERE id=?", (session,)
                        ).fetchone()
                    )
        with sqlite3.connect(app.home / "albedo.sqlite") as db:
            db.execute("ALTER TABLE unavailable_family RENAME TO session_family")
        with app.api(
            f"/sessions/{session}?view=configuration&scope=subtree"
            f"&family_revision={family}",
            method="DELETE",
            headers={"If-Match": etag},
        ) as response:
            self.assertEqual(json.load(response)["deleted_ids"], [session])

    def test_attached_files_are_readable_by_the_model_and_retries_keep_their_bytes(
        self,
    ):
        payloads = {
            "résumé<system-note.txt": "hello café\n".encode(),
            "sample.bin": bytes(range(256)),
        }
        observed = []

        def script(request):
            encoded = json.dumps(request, ensure_ascii=False)
            if "function_call_output" in encoded:
                return reply("read both attachments")
            # Use exactly the paths the model was told, rather than discovering
            # files through the fixture's view of the daemon home.
            message = next(
                contents(item)
                for item in reversed(request["input"])
                if item.get("role") == "user"
            )
            pairs = re.findall(
                r'^Attached file ("(?:\\.|[^"\\])*"): ("(?:\\.|[^"\\])*")',
                message,
                re.M,
            )
            observed.extend(pairs)
            checks = "\n".join(
                f"assert Path({json.loads(path)!r}).read_bytes() == {payloads[json.loads(name)]!r}"
                for name, path in pairs
            )
            return python(
                "from pathlib import Path\n"
                + checks
                + "\nprint('attachment bytes verified')"
            )

        self.provider.script = script
        app = self.app_for("responses")
        session = app.session()
        input_id = operation_id()
        body = {
            "kind": "message",
            "text": "read both files and [Image #1]",
            "files": [
                {"name": name, "data": base64.b64encode(data).decode()}
                for name, data in payloads.items()
            ],
            "images": [
                {"mime_type": "image/png", "data": base64.b64encode(png(2, 3)).decode()}
            ],
        }
        app.api(f"/sessions/{session}/inputs/{input_id}", body, method="PUT").close()
        app.idle(session)
        self.assertEqual(len(observed), 2)
        saved = sorted((app.home / "pastes" / session).iterdir())
        self.assertEqual(len(saved), 2)
        for name, data in payloads.items():
            digest = hashlib.sha256(data).hexdigest().upper()
            self.assertEqual(
                (
                    app.home
                    / "pastes"
                    / session
                    / f"{input_id}-{digest}{Path(name).suffix}"
                ).read_bytes(),
                data,
            )
        history = self.history(app, session)
        self.assertTrue(
            any("attachment bytes verified" in json.dumps(entry) for entry in history)
        )
        user = next(entry for entry in history if entry["kind"] == "user")
        self.assertEqual(self.entry_text(user), body["text"])
        self.assertEqual(
            user["files"],
            [{"name": name, "size": len(data)} for name, data in payloads.items()],
        )
        self.assertNotIn(str(app.home), json.dumps(user))
        with app.api(f"/sessions/{session}?tail=0") as response:
            named = json.load(response)
        self.assertNotIn("Attached file", named["automatic_name"])
        self.assertNotIn(str(app.home), named["automatic_name"])
        self.assertEqual(named["preview"]["text"].strip(), body["text"])
        requests = len(self.provider.requests)
        app.api(f"/sessions/{session}/inputs/{input_id}", body, method="PUT").close()
        self.assertEqual(len(self.provider.requests), requests)
        self.assertEqual(sorted((app.home / "pastes" / session).iterdir()), saved)
        changed = {**body, "files": [{"name": "sample.bin", "data": "eA=="}]}
        with self.assertRaises(urllib.error.HTTPError) as caught:
            app.api(f"/sessions/{session}/inputs/{input_id}", changed, method="PUT")
        self.assertEqual(caught.exception.code, 409)
        self.assertEqual(sorted((app.home / "pastes" / session).iterdir()), saved)

    def test_maximum_image_and_file_budgets_reach_input_admission(self):
        # A missing session avoids a 70 MiB model turn while proving that a
        # legal combined payload reaches admission rather than the body cap.
        app = self.app_for("responses")
        image = png(1, 1, b"x" * (5 * 1024 * 1024 - len(png(1, 1)) - 12))
        encoded_image = base64.b64encode(image).decode()
        body = {
            "kind": "message",
            "text": "read these attachments",
            "images": [{"mime_type": "image/png", "data": encoded_image}] * 10,
            "files": [
                {
                    "name": "large.bin",
                    "data": base64.b64encode(b"x" * (20 * 1024 * 1024)).decode(),
                }
            ],
        }
        with self.assertRaises(urllib.error.HTTPError) as caught:
            app.api(
                f"/sessions/{operation_id()}/inputs/{operation_id()}",
                body,
                method="PUT",
            )
        self.assertEqual(caught.exception.code, 404)

    def test_a_file_only_message_preserves_empty_file_bytes(self):
        self.provider.script = lambda _: reply("received the empty file")
        app = self.app_for("responses")
        session = app.session()
        input_id = operation_id()
        start = len(self.provider.requests)
        with app.api(
            f"/sessions/{session}/inputs/{input_id}",
            {"kind": "message", "text": "", "files": [{"name": "LICENSE", "data": ""}]},
            method="PUT",
        ) as response:
            self.assertEqual(response.status, 202)
        app.idle(session)
        digest = hashlib.sha256(b"").hexdigest().upper()
        saved = app.home / "pastes" / session / f"{input_id}-{digest}"
        self.assertEqual(saved.read_bytes(), b"")
        request = json.dumps(self.records(start)[0]["request"])
        self.assertIn(str(saved), request)
        self.assertIn("LICENSE", request)
        user = next(e for e in self.history(app, session) if e["kind"] == "user")
        self.assertEqual(self.entry_text(user), "")
        self.assertEqual(user["files"], [{"name": "LICENSE", "size": 0}])

    def test_file_labels_in_prose_are_text_not_attachments(self):
        self.provider.script = lambda _: reply("read the label")
        app = self.app_for("responses")
        session = app.session()
        text = "Explain [File #1: example.txt]"
        app.prompt(session, text).close()
        app.idle(session)
        user = next(e for e in self.history(app, session) if e["kind"] == "user")
        self.assertEqual(self.entry_text(user), text)
        self.assertNotIn("files", user)

    def test_pastes_and_files_expand_without_reinterpreting_the_uploaded_filename(self):
        self.provider.script = lambda _: reply("received both attachments")
        app = self.app_for("responses")
        session = app.session()
        input_id = operation_id()
        start = len(self.provider.requests)
        pasted = "\n".join(f"context line {n}" for n in range(150))
        name = "[Paste #1].txt"
        data = b"the attached file"
        app.api(
            f"/sessions/{session}/inputs/{input_id}",
            {
                "kind": "message",
                "text": "read [Paste #1, +150 lines] please",
                "pastes": [pasted],
                "files": [{"name": name, "data": base64.b64encode(data).decode()}],
            },
            method="PUT",
        ).close()
        app.idle(session)
        paste_path = app.home / "pastes" / session / f"{input_id}-1.md"
        digest = hashlib.sha256(data).hexdigest().upper()
        file_path = app.home / "pastes" / session / f"{input_id}-{digest}.txt"
        self.assertEqual(paste_path.read_text(), pasted)
        self.assertEqual(file_path.read_bytes(), data)
        model_text = next(
            contents(item)
            for item in self.records(start)[0]["request"]["input"]
            if item.get("role") == "user"
        )
        self.assertIn(str(paste_path), model_text)
        self.assertIn(
            f"Attached file {json.dumps(name)}: {json.dumps(str(file_path))}",
            model_text,
        )

    def test_invalid_file_attachments_are_rejected_before_any_file_is_saved(self):
        app = self.app_for("responses")
        session = app.session()
        good = {"name": "good.txt", "data": "aGVsbG8="}
        invalid = [
            [good, {"name": "../escape", "data": "eA=="}],
            [good, {"name": "folder\\file.txt", "data": "eA=="}],
            [good, {"name": "line\nfeed.txt", "data": "eA=="}],
            [good, {"name": "nul\x00file", "data": "eA=="}],
            [good, {"name": "é" * 128, "data": "eA=="}],
            [good, {"name": "bad.bin", "data": "!not base64!"}],
            [good] * 11,
            [
                {
                    "name": "too-big.bin",
                    "data": base64.b64encode(b"x" * (20 * 1024 * 1024 + 1)).decode(),
                }
            ],
        ]
        pasted = "\n".join(f"context line {n}" for n in range(150))
        for files in invalid:
            with self.subTest(name=files[-1]["name"], count=len(files)):
                with self.assertRaises(urllib.error.HTTPError) as caught:
                    app.api(
                        f"/sessions/{session}/inputs/{operation_id()}",
                        {
                            "kind": "message",
                            # A long paste would be saved; rejected files
                            # must stop the input before that write.
                            "text": "inspect [Paste #1, +150 lines]",
                            "pastes": [pasted],
                            "files": files,
                        },
                        method="PUT",
                    )
                self.assertEqual(
                    caught.exception.code,
                    413 if files[-1]["name"] == "too-big.bin" else 400,
                )
        self.assertFalse((app.home / "pastes" / session).exists())

    def test_image_metadata_is_verified_and_only_metadata_is_exposed(self):
        for protocol in ("responses", "chat_completions"):
            with self.subTest(protocol=protocol):
                app = self.app_for(protocol)
                session = app.session()
                png = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"
                with self.assertRaises(urllib.error.HTTPError) as caught:
                    app.api(
                        f"/sessions/{session}/inputs/{operation_id()}",
                        {
                            "kind": "message",
                            "text": "reject this",
                            "images": [
                                {"mime_type": "image/png", "data": "not base64"}
                            ],
                        },
                        method="PUT",
                    ).close()
                self.assertEqual(caught.exception.code, 400)
                start = len(self.provider.requests)
                app.api(
                    f"/sessions/{session}/inputs/{operation_id()}",
                    {
                        "kind": "message",
                        "text": "describe this image",
                        "images": [{"mime_type": "image/png", "data": png}],
                    },
                    method="PUT",
                ).close()
                app.idle(session)
                self.send(app, session, "confirm image history")
                requests = self.records(start)
                self.assertEqual(len(requests), 3)
                self.assertTrue(
                    all(
                        "data:image/png;base64," + png in json.dumps(r["request"])
                        for r in requests
                    )
                )
                image = next(
                    part["image"]
                    for e in self.history(app, session)
                    for part in e["content"]
                    if part["kind"] == "image"
                )
                self.assertEqual(
                    (
                        image["mime_type"],
                        image["width"],
                        image["height"],
                        image["original_bytes"],
                    ),
                    ("image/png", 2, 3, 45),
                )
                self.assertNotIn(png, json.dumps(image))

    def test_message_images_follow_their_text_in_attachment_order(self):
        app = self.app_for("responses")
        session = app.session()
        first, second = (
            base64.b64encode(png(width, height)).decode()
            for width, height in ((2, 3), (4, 5))
        )
        upload = [
            {"mime_type": "image/png", "data": first},
            {"mime_type": "image/png", "data": second},
        ]
        with self.assertRaises(urllib.error.HTTPError) as caught:
            app.api(
                f"/sessions/{session}/inputs/{operation_id()}",
                {"kind": "message", "text": "too many", "images": upload * 6},
                method="PUT",
            ).close()
        self.assertEqual(caught.exception.code, 400)
        start = len(self.provider.requests)
        text = "[Image #1] is before, then I wrote this, and [Image #2] is after"
        app.api(
            f"/sessions/{session}/inputs/{operation_id()}",
            {"kind": "message", "text": text, "images": upload},
            method="PUT",
        ).close()
        app.idle(session)
        request = json.dumps(self.records(start)[0]["request"])
        positions = [
            request.index(needle)
            for needle in (text, "base64," + first, "base64," + second)
        ]
        self.assertEqual(positions, sorted(positions))
        user = next(e for e in self.history(app, session) if e["kind"] == "user")
        self.assertEqual(self.entry_text(user), text)
        self.assertEqual(
            [
                (part["image"]["width"], part["image"]["height"])
                for part in user["content"]
                if part["kind"] == "image"
            ],
            [(2, 3), (4, 5)],
        )

    def test_short_pastes_are_inlined_and_long_ones_saved_for_the_model(self):
        app = self.app_for("responses")
        session = app.session()
        short = "\n".join(f"short line {n}" for n in range(20))
        long = "\n".join(f"long line {n}" for n in range(150))
        text = "read [Paste #1, +20 lines] and then [Paste #2, +150 lines] please"
        start = len(self.provider.requests)
        input_id = operation_id()
        app.api(
            f"/sessions/{session}/inputs/{input_id}",
            {"kind": "message", "text": text, "pastes": [short, long]},
            method="PUT",
        ).close()
        app.idle(session)
        saved = app.home / "pastes" / session / f"{input_id}-2.md"
        self.assertEqual(saved.read_text(), long)
        request = json.dumps(self.records(start)[0]["request"])
        sent = f"read {short} and then [Paste #2, 150 lines, saved to {saved}] please"
        self.assertIn(json.dumps(sent)[1:-1], request)
        user = next(e for e in self.history(app, session) if e["kind"] == "user")
        self.assertEqual(self.entry_text(user), text)

    def test_busy_messages_join_next_model_request_in_order(self):
        app = self.app_for("responses")
        session = app.session()
        start = len(self.provider.requests)
        app.prompt(session, "first task").close()
        self.wait_for_request(start)
        app.prompt(session, "queued direction").close()
        app.prompt(session, "another direction").close()
        app.idle(session)
        requests = self.records(start)
        self.assertEqual(len(requests), 2)
        first, second = (json.dumps(r["request"]) for r in requests)
        self.assertNotIn("queued direction", first)
        self.assertIn("queued direction", second)
        self.assertIn("another direction", second)
        self.assertLess(
            second.index("queued direction"), second.index("another direction")
        )
        self.assertTrue(
            any(
                e["kind"] == "user" and self.entry_text(e) == "queued direction"
                for e in self.history(app, session)
            )
        )

    # exclusive: restarts the daemon
    @exclusive
    def test_workspace_repair_validates_path_and_preserves_history(self):
        app = self.app_for("responses")
        old = app.root / "original-workspace"
        old.mkdir()
        moved = app.root / "moved-workspace"
        session = app.session(old)
        self.send(app, session, "workspace probe before move")
        self.assertEqual(Path((old / "cwd-probe").read_text()).resolve(), old.resolve())
        old.rename(moved)
        pid = app.connection["pid"]
        before = self.history(app, session)
        identity = operation_id()
        app.api(
            f"/sessions/{session}/inputs/{identity}",
            {"kind": "message", "text": "workspace probe after move"},
            method="PUT",
        ).close()
        receipt = self.read(app, f"/sessions/{session}/inputs/{identity}")
        self.assertEqual(receipt["delivery"], "pending")
        for invalid in ("relative", str(old), str(moved / "cwd-probe")):
            with self.assertRaises(urllib.error.HTTPError) as caught:
                self.change(app, session, {"workspace": invalid})
            self.assertIn(caught.exception.code, (400, 409))
        self.change(app, session, {"workspace": str(moved)})
        self.assertEqual(
            self.read(app, f"/sessions/{session}")["workspace"], str(moved)
        )
        self.assertEqual(json.loads((app.home / "daemon.json").read_text())["pid"], pid)
        app.idle(session, timeout=35)
        receipt = self.read(app, f"/sessions/{session}/inputs/{identity}")
        self.assertEqual(receipt["delivery"], "committed")
        self.assertEqual(
            Path((moved / "cwd-probe").read_text()).resolve(), moved.resolve()
        )
        self.assertFalse(old.exists())
        after = self.history(app, session)
        self.assertEqual(
            [e for e in before if e["kind"] == "user"],
            [e for e in after if e["kind"] == "user"][:-1],
        )
        with sqlite3.connect(app.home / "albedo.sqlite") as db:
            self.assertEqual(
                db.execute(
                    "SELECT cwd FROM sessions WHERE id=?", (session,)
                ).fetchone()[0],
                str(moved),
            )
        self.restart(app)
        self.assertEqual(
            self.read(app, f"/sessions/{session}")["workspace"], str(moved)
        )
