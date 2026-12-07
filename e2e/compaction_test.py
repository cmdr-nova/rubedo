"""Image tool outputs reach the model, and compaction reclaims the ones it evicts."""

import base64
import hashlib
import json
import sqlite3
import unittest
import uuid
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    conversation,
    error,
    exclusive,
    latest_user,
    operation_id,
    python,
    text,
    wait_until,
)

PNG = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAADCAIAAAA2iEnWAAAAAElFTkSuQmCC"
SHOWN = "iVBORw0KGgoAAAANSUhEUgAAABEAAAADCAIAAAD6EXM9AAAAAElFTkSuQmCC"
UPLOADED = "iVBORw0KGgoAAAANSUhEUgAAABIAAAADCAIAAAARJsg+AAAAAElFTkSuQmCC"
MARKER = "image elided and is no longer available"


class ImageToolOutputTest(unittest.TestCase):
    def test_python_image_is_attached_and_invalid_image_is_reported(self) -> None:
        def reply(request: dict[str, Any]) -> Reply:
            inputs = request["input"]
            if inputs[-1].get("type") == "function_call_output":
                return text("done")
            user = latest_user(request)
            if user == "show a valid image":
                return python(
                    "import base64\nshow_image(base64.b64decode('" + PNG + "'))"
                )
            return python("show_image(b'\\x89PNG\\r\\n\\x1a\\nnot a header')")

        def tool_output(provider: Provider) -> dict[str, Any]:
            inputs = provider.requests[-1]["request"]["input"]
            return next(
                item for item in inputs if item.get("type") == "function_call_output"
            )

        provider = Provider(reply)
        try:
            with Albedo(provider, protocol="responses") as app:
                session = app.session()
                app.prompt(session, "show a valid image").close()
                app.idle(session)
                output = tool_output(provider)
                self.assertIn("attached image/png", json.dumps(output))
                request = provider.requests[-1]["request"]
                self.assertIn(PNG, json.dumps(request))

                second = app.session()
                app.prompt(second, "show an invalid image").close()
                app.idle(second)
                output = tool_output(provider)
                self.assertIn("image_errors", json.dumps(output))
                self.assertNotIn(PNG, json.dumps(output))
        finally:
            provider.close()

    # exclusive: restarts the daemon
    @exclusive
    def test_top_level_and_nested_images_survive_restart(self) -> None:
        code = ""

        def reply(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("type") == "function_call_output":
                return text("done")
            return python(code) if code else text("history restored")

        provider = Provider(reply)
        try:
            with Albedo(provider, protocol="responses") as app:
                session = app.session()

                def run(source: str) -> dict[str, Any]:
                    nonlocal code
                    code = source
                    app.prompt(session, "run image scenario").close()
                    app.idle(session)
                    result = next(
                        json.loads(part["value"])
                        for entry in reversed(app.history(session)["items"])
                        if entry["kind"] == "tool_result"
                        and entry["tool"]["name"] == "python"
                        for part in entry["content"]
                        if part["kind"] == "json" and part["field"] == "result"
                    )
                    self.assertEqual(result["status"], "ok", result)
                    return result

                first = run(f"show_image(__import__('base64').b64decode({SHOWN!r}))")
                run(f"await cells.run({first['cell_id']!r}, allow_partial=True)")
                attachment = "data:image/png;base64," + SHOWN
                self.assertEqual(
                    json.dumps(provider.requests[-1]["request"]).count(attachment), 2
                )
                code = ""
                app.restart()
                app.prompt(session, "recall delivered images").close()
                app.idle(session)
                self.assertEqual(
                    json.dumps(provider.requests[-1]["request"]).count(attachment), 2
                )
        finally:
            provider.close()

    def test_compaction_elides_evicted_tool_images_only(self) -> None:
        # Unique hashes keep global image reclamation assertions fixture-local.
        suffix = uuid.uuid4().bytes
        shown_image = base64.b64encode(base64.b64decode(SHOWN) + suffix).decode()
        uploaded_image = base64.b64encode(base64.b64decode(UPLOADED) + suffix).decode()

        def reply(request: dict[str, Any]) -> Reply:
            inputs = request["input"]
            user = latest_user(request)
            if "<newly-evicted-history>" in user:
                return text("older conversation summary")
            if inputs[-1].get("type") != "function_call_output" and user == "show":
                return python(
                    "show_image(__import__('base64').b64decode('" + shown_image + "'))"
                )
            return text("done")

        provider = Provider(reply)
        try:
            with Albedo(provider, protocol="responses") as app:
                shown = hashlib.sha256(shown_image.encode()).hexdigest()
                uploaded = hashlib.sha256(uploaded_image.encode()).hexdigest()
                database = f"file:{app.home / 'albedo.sqlite'}?mode=ro"

                def converse(sid: str, prompts: list[str]) -> None:
                    for prompt in prompts:
                        app.prompt(sid, prompt).close()
                        app.idle(sid)
                    response = app.compact(sid, {})
                    self.assertEqual(response["state"], "compacted")
                    app.idle(sid)

                def rows(sid: str, table: str, needle: str) -> int:
                    with sqlite3.connect(database, uri=True) as db:
                        return db.execute(
                            f"SELECT count(*) FROM {table} WHERE session=? "
                            "AND instr(payload, CAST(? AS BLOB))>0",
                            (sid, needle),
                        ).fetchone()[0]

                old = app.session()
                app.api(
                    f"/sessions/{old}/inputs/{operation_id()}",
                    {
                        "kind": "message",
                        "text": "keep this upload",
                        "images": [
                            {
                                "mime_type": "image/png",
                                "data": uploaded_image,
                            }
                        ],
                    },
                    method="PUT",
                ).close()
                app.idle(old)
                converse(old, ["show", "second", "third", "fourth"])
                self.assertEqual(rows(old, "transcript", shown), 0)
                self.assertEqual(rows(old, "cells", shown), 0)
                self.assertEqual(rows(old, "transcript", MARKER), 1)
                self.assertEqual(rows(old, "cells", MARKER), 1)
                self.assertEqual(rows(old, "transcript", uploaded), 1)
                with sqlite3.connect(database, uri=True) as db:
                    stored = {row[0] for row in db.execute("SELECT hash FROM images")}
                self.assertNotIn(shown, stored)
                self.assertIn(uploaded, stored)
                # Rows naming images are found by index, never by reading
                # every payload (that scan once held the store for 31 s).
                with sqlite3.connect(database, uri=True) as db:
                    for table, extra in (
                        ("transcript", ""),
                        ("cells", "payload IS NOT NULL AND "),
                    ):
                        plan = db.execute(
                            f"EXPLAIN QUERY PLAN SELECT payload FROM {table} WHERE "
                            f"{extra}instr(payload,CAST('stored_data' AS BLOB))>0"
                        ).fetchall()
                        self.assertIn(f"USING INDEX {table}_images", str(plan))
                app.prompt(old, "after compaction").close()
                app.idle(old)
                self.assertIn(
                    "older conversation summary",
                    json.dumps(conversation(provider.requests[-1]["request"])),
                )

                recent = app.session()
                converse(recent, ["first", "second", "third", "show"])
                self.assertEqual(rows(recent, "transcript", shown), 1)
                self.assertEqual(rows(recent, "cells", shown), 1)
                self.assertEqual(rows(recent, "cells", shown_image), 0)
        finally:
            provider.close()

    # exclusive: shortens the daemon's sweep, unload and image retention
    @exclusive
    def test_tool_images_past_the_retention_are_elided_and_uploads_stay(self) -> None:
        suffix = uuid.uuid4().bytes
        shown_image = base64.b64encode(base64.b64decode(SHOWN) + suffix).decode()
        uploaded_image = base64.b64encode(base64.b64decode(UPLOADED) + suffix).decode()

        def reply(request: dict[str, Any]) -> Reply:
            inputs = request["input"]
            if inputs[-1].get("type") != "function_call_output" and "show" in str(
                inputs[-1].get("content", "")
            ):
                return python(
                    "show_image(__import__('base64').b64decode('" + shown_image + "'))"
                )
            return text("done")

        provider = Provider(reply)
        try:
            with Albedo(
                provider,
                protocol="responses",
                prepare=lambda app: app.env.update(
                    ALBEDO_IDLE_SECONDS="1",
                    ALBEDO_UNLOAD_SECONDS="1",
                    ALBEDO_IMAGE_RETENTION_SECONDS="1",
                ),
            ) as app:
                shown = hashlib.sha256(shown_image.encode()).hexdigest()
                uploaded = hashlib.sha256(uploaded_image.encode()).hexdigest()
                database = f"file:{app.home / 'albedo.sqlite'}?mode=ro"
                sid = app.session()
                app.api(
                    f"/sessions/{sid}/inputs/{operation_id()}",
                    {
                        "kind": "message",
                        "text": "keep this upload",
                        "images": [{"mime_type": "image/png", "data": uploaded_image}],
                    },
                    method="PUT",
                ).close()
                app.idle(sid)
                app.prompt(sid, "show").close()
                app.idle(sid)

                def stored() -> set[str]:
                    with sqlite3.connect(database, uri=True) as db:
                        return {row[0] for row in db.execute("SELECT hash FROM images")}

                self.assertIn(shown, stored())
                # The session unloads once quiet; the next sweep finds it.
                wait_until(
                    lambda: shown not in stored(), 60, "old tool image never expired"
                )
                with sqlite3.connect(database, uri=True) as db:
                    elided = db.execute(
                        "SELECT count(*) FROM transcript WHERE session=? "
                        "AND instr(payload, CAST(? AS BLOB))>0",
                        (sid, MARKER),
                    ).fetchone()[0]
                self.assertEqual(elided, 1)
                self.assertIn(uploaded, stored())
                # The session still opens and answers after its images went.
                app.prompt(sid, "after expiry").close()
                app.idle(sid)
                inputs = conversation(provider.requests[-1]["request"])
                output = next(
                    item
                    for item in inputs
                    if item.get("type") == "function_call_output"
                )
                self.assertIn(MARKER, output["output"])
                self.assertIn(uploaded_image, json.dumps(inputs[0]))
        finally:
            provider.close()

    # exclusive: changes global rolling settings and restarts the daemon
    @exclusive
    def test_automatic_compaction_elides_evicted_tool_images(self) -> None:
        fail_summary = True
        attempts = []
        cleaned_before_request = []

        def reply(request: dict[str, Any]) -> Reply:
            inputs = request["input"]
            user = latest_user(request)
            if "<newly-evicted-history>" in user:
                attempts.append(fail_summary)
                if fail_summary:
                    return error(400, "summary refused")
                return text("older conversation summary")
            if "[older conversation summary;" in json.dumps(inputs):
                cleaned_before_request.append(
                    (rows("transcript", MARKER), rows("cells", MARKER))
                )
                return error(400, "provider refused after committed compaction")
            if inputs[-1].get("type") != "function_call_output" and user == "show":
                return python(
                    "show_image(__import__('base64').b64decode('" + SHOWN + "'))"
                )
            return text("done", usage={"input_tokens": 48000, "output_tokens": 2})

        provider = Provider(reply)
        try:
            with Albedo(provider, protocol="responses") as app:
                settings_path = app.home / "extensions.json"
                original = settings_path.read_text()

                def restore() -> None:
                    settings_path.write_text(original)
                    app.restart()

                self.addCleanup(restore)
                settings = json.loads(original)
                settings["rolling"] = {"contextWindowTokens": 50000}
                settings_path.write_text(json.dumps(settings))
                app.restart()
                session = app.session()
                shown = hashlib.sha256(SHOWN.encode()).hexdigest()
                database = f"file:{app.home / 'albedo.sqlite'}?mode=ro"

                def rows(table: str, needle: str) -> int:
                    with sqlite3.connect(database, uri=True) as db:
                        return db.execute(
                            f"SELECT count(*) FROM {table} WHERE session=? "
                            "AND instr(payload, CAST(? AS BLOB))>0",
                            (session, needle),
                        ).fetchone()[0]

                app.prompt(session, "show").close()
                app.idle(session)
                self.assertEqual(rows("transcript", shown), 1)
                self.assertEqual(rows("cells", shown), 1)
                pad = "history " * 8000
                for prompt in (pad, pad, pad):
                    app.prompt(session, prompt).close()
                    app.idle(session)
                self.assertTrue(
                    attempts, "the automatic trigger must attempt compaction"
                )
                self.assertEqual(rows("transcript", shown), 1)
                self.assertEqual(rows("cells", shown), 1)
                fail_summary = False
                app.prompt(session, "retry compaction").close()
                app.idle(session)
                self.assertTrue(
                    cleaned_before_request, "expected a post-compaction request"
                )
                self.assertTrue(all(pair == (1, 1) for pair in cleaned_before_request))
                self.assertEqual(rows("transcript", shown), 0)
                self.assertEqual(rows("cells", shown), 0)
                self.assertEqual(rows("transcript", MARKER), 1)
                self.assertEqual(rows("cells", MARKER), 1)
                summaries = len(attempts)
                app.prompt(session, "after compaction").close()
                app.idle(session)
                self.assertEqual(
                    len(attempts), summaries, "reuse the committed summary"
                )
                self.assertIn(
                    "older conversation summary",
                    json.dumps(conversation(provider.requests[-1]["request"])),
                )
        finally:
            provider.close()


class ContextOverflowTest(unittest.TestCase):
    def test_a_request_the_provider_finds_too_long_is_compacted_and_sent_again(
        self,
    ) -> None:
        def reply(request: dict[str, Any]) -> Reply:
            user = latest_user(request)
            if "<newly-evicted-history>" in user:
                return text("older conversation summary")
            if user != "now the long one":
                return text("noted")
            if "older conversation summary" in json.dumps(conversation(request)):
                return text("fits now")
            return Reply(
                "error",
                "too long",
                status=400,
                error_body={
                    "error": {
                        "type": "invalid_request_error",
                        "code": "context_length_exceeded",
                        "message": "This model's maximum context length is exceeded.",
                    }
                },
            )

        provider = Provider(reply)
        try:
            with Albedo(provider, protocol="responses") as app:
                session = app.session()
                for prompt in ("first point", "second point", "now the long one"):
                    app.prompt(session, prompt).close()
                    app.idle(session)
                replies = [
                    entry
                    for entry in app.history(session)["items"]
                    if entry["kind"] == "assistant"
                ]
                self.assertIn("fits now", json.dumps(replies[-1]))
                long = [
                    "older conversation summary" in json.dumps(request["request"])
                    for request in provider.requests
                    if latest_user(request["request"]) == "now the long one"
                ]
                self.assertEqual(long, [False, True])
        finally:
            provider.close()
