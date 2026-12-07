"""A provider's declared image edge holds for every image it is sent.

A profile's `imageEdge` stands in for Claude's 2000px limit, which only the
real Anthropic upstream declares.
"""

import base64
import hashlib
import json
import sqlite3
import struct
import sys
import unittest
import urllib.error
import uuid
import zlib
from pathlib import Path
from typing import Any

import harness
from harness import (
    LOOPBACK_REMOTE,
    Albedo,
    Provider,
    Reply,
    exclusive,
    operation_id,
    python,
    system_prompt,
    text,
)

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "python"))
from albedo_capture import image_size


def png(width: int, height: int, metadata: bytes = b"") -> bytes:
    def chunk(kind: bytes, data: bytes) -> bytes:
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body))

    rows = b"".join(b"\x00" + b"\x80\x40\x20" * width for _ in range(height))
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
        + (chunk(b"npAD", metadata) if metadata else b"")
        + chunk(b"IDAT", zlib.compress(rows))
        + chunk(b"IEND", b"")
    )


WIDE = png(1200, 10)
WIDE_DATA = base64.b64encode(WIDE).decode()


def pictures(parts: Any) -> list[tuple[str, bytes]]:
    """MIME and bytes of the pictures in a Responses message or tool result."""
    if not isinstance(parts, list):
        return []
    found = []
    for part in parts:
        if part["type"] == "input_image":
            header, data = part["image_url"].split(",", 1)
            mime = header.removeprefix("data:").removesuffix(";base64")
            found.append((mime, base64.b64decode(data, validate=True)))
    return found


def wire_pictures(request: dict[str, Any]) -> list[tuple[str, bytes]]:
    return [
        picture
        for item in request["input"]
        for field in ("content", "output")
        for picture in pictures(item.get(field))
    ]


def cell_result(output: dict[str, Any]) -> dict[str, Any]:
    """The python tool's result: plain text, or the text part beside images."""
    body = output["output"]
    if isinstance(body, str):
        return harness.cell_result(body)
    [text] = [part["text"] for part in body if part.get("type") == "input_text"]
    return harness.cell_result(text)


def fit_note(edge: int) -> str:
    return f"[1 picture(s) scaled to fit within {edge} px]"


class ImageLimitsTest(unittest.TestCase):
    def test_overflow_images_are_saved_and_can_be_shown_in_another_cell(self) -> None:
        small = [base64.b64encode(png(2, 3, bytes([i]))).decode() for i in range(6)]
        code = f"""
images = [base64.b64decode(image) for image in {small!r}]
notice = str(show_image(*images))
print(notice)
paths = re.findall(r"saved to (.*?); show_media", notice)
assert [Path(path).read_bytes() for path in paths] == images[4:], notice
print('six images preserved')
"""
        calls = 0

        def reply(request: dict[str, Any]) -> Reply:
            nonlocal calls
            calls += 1
            if calls == 1:
                return python(code)
            if calls == 2:
                return python("show_image(*paths)")
            return text("done")

        provider = Provider(reply)
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            app.prompt(session, "show six images").close()
            app.idle(session)
            outputs = [
                item
                for item in provider.requests[-1]["request"]["input"]
                if item.get("type") == "function_call_output"
            ]
            self.assertEqual(len(outputs), 2)
            results = [cell_result(item) for item in outputs]
            self.assertTrue(all(r["status"] == "ok" for r in results), results)
            self.assertIn("six images preserved", results[0]["output"])
            self.assertIn("in another cell", results[0]["output"])
            self.assertEqual(
                [len(pictures(item["output"])) for item in outputs], [4, 2]
            )

    def test_image_byte_budget_saves_overflow_without_failing_the_cell(self) -> None:
        import inspect

        code = (
            "import struct, zlib\n"
            + inspect.getsource(png)
            + """
image = png(2, 3, b'x' * (3 * 1024 * 1024))
other = png(2, 3, b'y' * (3 * 1024 * 1024))
notice = str(show_image(image, other))
print(notice)
path = re.search(r"saved to (.*?); show_media", notice)[1]
assert Path(path).read_bytes() == other
large = png(2, 3, b'x' * (6 * 1024 * 1024))
original = Path('large.png')
original.write_bytes(large)
for source in (original, large):
    try:
        show_image(source)
    except ValueError as error:
        message = str(error)
        assert str(len(large)) in message, message
        assert '5 MiB' in message, message
        assert 'downscale or crop' in message, message
    else:
        raise AssertionError('oversize image must not suggest showing it again')
assert original.read_bytes() == large
print('byte overflow preserved')
"""
        )

        def reply(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("type") == "function_call_output":
                return text("done")
            return python(code)

        provider = Provider(reply)
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            app.prompt(session, "show large images").close()
            app.idle(session)
            output = next(
                item
                for item in provider.requests[-1]["request"]["input"]
                if item.get("type") == "function_call_output"
            )
            result = cell_result(output)
            self.assertEqual(result["status"], "ok", result)
            self.assertIn("byte overflow preserved", result["output"])
            self.assertEqual(len(pictures(output["output"])), 1)

    @exclusive
    def test_large_valid_image_remains_available_after_durable_reload(self) -> None:
        # A valid ancillary chunk makes encoded length exceed 5 MiB while the
        # decoded PNG remains below the advertised file-size boundary.
        image = png(2, 3, b"x" * (4 * 1024 * 1024))
        data = base64.b64encode(image).decode()
        self.assertLess(len(image), 5 * 1024 * 1024)
        self.assertGreater(len(data), 5 * 1024 * 1024)
        provider = Provider(lambda _: text("image accepted"))
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            app.api(
                f"/sessions/{session}/inputs/{operation_id()}",
                {
                    "kind": "message",
                    "text": "look",
                    "images": [{"mime_type": "image/png", "data": data}],
                },
                method="PUT",
            ).close()
            app.idle(session)
            app.restart()
            app.prompt(session, "look again").close()
            app.idle(session)
            self.assertEqual(
                wire_pictures(provider.requests[-1]["request"]), [("image/png", image)]
            )

    def test_provider_edge_fits_user_and_tool_pictures_without_rewriting_history(
        self,
    ) -> None:
        # A unique source hash lets the test check collection on a shared daemon.
        upload = png(2400, 32, uuid.uuid4().bytes)
        shown = png(48, 2400)
        data = base64.b64encode(upload).decode()
        source = hashlib.sha256(data.encode()).hexdigest()

        def reply(request: dict[str, Any]) -> Reply:
            last = request["input"][-1]
            if harness.strip_timestamp(last.get("content")) == "show":
                return python('show_image("shown.png")')
            return text("ok")

        provider = Provider(reply)
        self.addCleanup(provider.close)
        profile = {
            "baseUrl": provider.url,
            "apiKey": "fixture-key",
            "model": "fixture-model",
            "protocol": "responses",
        }
        strict, stricter, loose = (
            f"{name}-{provider.route}" for name in ("strict", "stricter", "loose")
        )
        with Albedo(
            provider,
            protocol="responses",
            providers={
                strict: dict(profile, imageEdge=2000),
                stricter: dict(profile, imageEdge=1000),
                loose: profile,
            },
        ) as app:
            session = app.session()
            (app.workspace / "shown.png").write_bytes(shown)
            database = f"file:{app.home / 'albedo.sqlite'}?mode=ro"

            def copies() -> list[tuple[str, str, bytes]]:
                with sqlite3.connect(database, uri=True) as db:
                    return db.execute(
                        "SELECT profile, mime_type, data FROM image_copies "
                        "WHERE source=? ORDER BY profile DESC",
                        (source,),
                    ).fetchall()

            def send(message: str) -> dict[str, Any]:
                requests = len(provider.requests)
                app.prompt(session, message).close()
                app.idle(session)
                self.assertGreater(len(provider.requests), requests, message)
                return provider.requests[-1]["request"]

            def use(profile: str) -> None:
                app.patch_session(
                    session, {"provider_profile": profile, "model": "fixture-model"}
                )

            def user_message(request: dict[str, Any]) -> list[dict[str, Any]]:
                [user] = [
                    item["content"]
                    for item in request["input"]
                    if item.get("role") == "user" and pictures(item.get("content"))
                ]
                return user

            with app.api(
                f"/sessions/{session}/inputs/{operation_id()}",
                {
                    "kind": "message",
                    "text": "look",
                    "images": [{"mime_type": "image/png", "data": data}],
                },
                method="PUT",
            ) as response:
                self.assertEqual(response.status, 202)
            app.idle(session)
            first = user_message(provider.requests[-1]["request"])
            [fitted] = pictures(first)
            self.assert_fit(fitted, 2000)
            self.assertIn(fit_note(2000), first[0]["text"])
            self.assertEqual(copies(), [("1:fit:2000", *fitted)])

            self.assertEqual(user_message(send("again")), first)
            self.assertEqual(copies(), [("1:fit:2000", *fitted)])

            output = send("show")["input"][-1]
            self.assertEqual(output.get("type"), "function_call_output")
            result = cell_result(output)
            self.assertEqual(result["status"], "ok", result)
            self.assertNotIn("image_errors", result)
            [tool_fit] = pictures(output["output"])
            self.assert_fit(tool_fit, 2000)
            self.assertIn(fit_note(2000), output["output"][0]["text"])

            use(stricter)
            smaller = user_message(send("look more closely"))
            [narrower] = pictures(smaller)
            self.assert_fit(narrower, 1000)
            self.assertIn(fit_note(1000), smaller[0]["text"])
            self.assertEqual(
                copies(), [("1:fit:2000", *fitted), ("1:fit:1000", *narrower)]
            )

            use(loose)
            back = send("look at the originals")
            self.assertEqual(
                wire_pictures(back), [("image/png", upload), ("image/png", shown)]
            )
            self.assertNotIn("picture(s) scaled", json.dumps(back))
            with sqlite3.connect(database, uri=True) as db:
                self.assertEqual(
                    db.execute(
                        "SELECT data FROM images WHERE hash=?", (source,)
                    ).fetchone(),
                    (upload,),
                )
                self.assertIsNone(
                    db.execute(
                        (
                            "SELECT 1 FROM transcript WHERE session=? AND "
                            "row_class='image_fit'"
                        ),
                        (session,),
                    ).fetchone()
                )

            app.api(
                f"/sessions/{session}/media/shake", {"media": "all"}, method="POST"
            ).close()
            self.assertEqual(copies(), [])

    def assert_fit(self, picture: tuple[str, bytes], edge: int) -> None:
        mime, payload = picture
        size = image_size(payload)
        assert size is not None, mime
        actual_mime, width, height = size
        self.assertEqual(mime, actual_mime)
        self.assertEqual(max(width, height), edge)
        self.assertLessEqual(len(payload), 5 * 1024 * 1024)

    def test_an_image_cut_short_is_refused_where_it_is_attached(self) -> None:
        # A PNG cut off by a capped read kept a readable header, so it was
        # attached, and every later request carried an image the provider
        # could not decode: the session failed until it was forked.
        cut = png(2, 3, b"x" * 1000)[:500]
        cut_data = base64.b64encode(cut).decode()

        def reply(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("type") == "function_call_output":
                return text("done")
            return python(
                "import base64\nshow_image(base64.b64decode('" + cut_data + "'))"
            )

        provider = Provider(reply)
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            with self.assertRaises(urllib.error.HTTPError) as refused:
                app.api(
                    f"/sessions/{session}/inputs/{operation_id()}",
                    {
                        "kind": "message",
                        "text": "look",
                        "images": [{"mime_type": "image/png", "data": cut_data}],
                    },
                    method="PUT",
                ).close()
            self.assertEqual(refused.exception.code, 400)

            app.prompt(session, "show").close()
            app.idle(session)
            request = provider.requests[-1]["request"]
            output = next(
                item
                for item in request["input"]
                if item.get("type") == "function_call_output"
            )
            result = cell_result(output)
            self.assertEqual(result["status"], "error")
            self.assertIn(
                "ValueError: this 500-byte image/png stops before its IEND chunk",
                result["output"],
            )
            self.assertEqual(wire_pictures(request), [])

    def test_a_remote_image_is_shown_under_the_same_limits(self) -> None:
        cell = (
            LOOPBACK_REMOTE
            + """try:
    print(await rem.show_image("small.png"))
    await rem.show_image("wide.png")
finally:
    await rem.close()
"""
        )

        def reply(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("type") == "function_call_output":
                return text("done")
            return python(cell)

        provider = Provider(reply)
        profile = {
            "baseUrl": provider.url,
            "apiKey": "fixture-key",
            "model": "fixture-model",
            "protocol": "responses",
            "imageEdge": 1000,
        }
        self.addCleanup(provider.close)
        small, wide = png(10, 10), png(1200, 12, bytes(512))
        with Albedo(
            provider,
            protocol="responses",
            providers={f"strict-{provider.route}": profile},
        ) as app:
            (app.workspace / "small.png").write_bytes(small)
            (app.workspace / "wide.png").write_bytes(wide)
            session = app.session()
            app.prompt(session, "remote").close()
            app.idle(session)
            output = provider.requests[-1]["request"]["input"][-1]
            result = cell_result(output)
            self.assertEqual(result["status"], "ok", result)
            unchanged, fitted = pictures(output["output"])
            self.assertEqual(unchanged, ("image/png", small))
            self.assert_fit(fitted, 1000)


TEXT_ONLY = {
    "fixture-cloud": {
        "id": "fixture-cloud",
        "name": "Fixture Cloud",
        "env": ["FIXTURE_API_KEY"],
        "api": "http://127.0.0.1/v1",
        "models": {
            "fixture": {
                "id": "fixture",
                "limit": {"context": 200000, "output": 8000},
                "modalities": {"input": ["text"]},
            }
        },
    }
}


@exclusive
class TextOnlyModelTest(unittest.TestCase):
    def test_a_text_only_model_is_told_and_sent_notes_not_images(self) -> None:
        def reply(request: dict[str, Any]) -> Reply:
            if request["input"][-1].get("type") == "function_call_output":
                return text("done")
            if "show" in json.dumps(request["input"][-1]):
                return python(
                    "import base64\nshow_image(base64.b64decode('" + WIDE_DATA + "'))"
                )
            return text("ok")

        provider = Provider(reply, catalog=TEXT_ONLY)
        self.addCleanup(provider.close)

        def prepare(app: Albedo) -> None:
            (app.home / "models.json").unlink(missing_ok=True)
            app.write_extensions(
                {"models": {"url": provider.url + "/models.json", "refreshHours": 24}}
            )

        with Albedo(
            provider,
            protocol="responses",
            prepare=prepare,
            providers={
                "fixture": {
                    "baseUrl": provider.url + "/v1",
                    "apiKey": "fixture-key",
                    "model": "fixture",
                    "protocol": "responses",
                }
            },
        ) as app:
            session = app.session()
            app.api(
                f"/sessions/{session}/inputs/{operation_id()}",
                {
                    "kind": "message",
                    "text": "look",
                    "images": [{"mime_type": "image/png", "data": WIDE_DATA}],
                },
                method="PUT",
            ).close()
            app.idle(session)
            app.prompt(session, "show").close()
            app.idle(session)
            for entry in provider.requests:
                sent = json.dumps(entry["request"])
                self.assertEqual(wire_pictures(entry["request"]), [], sent[:2000])
                self.assertIn(
                    "This model reads text only", system_prompt(entry["request"])
                )
            last = provider.requests[-1]["request"]
            # The user's image is a note; show_image refused at the call, so
            # the cell carries no image to omit.
            self.assertEqual(
                json.dumps(last).count("image(s) omitted: this model reads text only"),
                1,
            )
            output = next(
                item
                for item in last["input"]
                if item.get("type") == "function_call_output"
            )
            result = cell_result(output)
            self.assertEqual(result["status"], "error")
            self.assertIn("ValueError: this model reads text only", result["output"])
