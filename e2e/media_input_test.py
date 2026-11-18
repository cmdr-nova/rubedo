"""Audio and video reach a model that reads them, and no other.

Catches a clip sent to a wire or model that refuses it, which fails every
request after it: the gate between a session's history and its provider
spans the kernel, uploads, the transcript and each wire, and a model switch
reaches it with clips already saved. OpenCode Go is the adapter because it
picks the Gemini, Chat Completions or Messages wire from the model's name;
the models.dev catalogue says which of them reads audio and video. The
catalogue is daemon-wide, so the class is exclusive.
"""

import base64
import hashlib
import inspect
import json
import struct
import unittest
import urllib.error

from harness import (
    Albedo,
    Provider,
    cell_result,
    exclusive_class,
    operation_id,
    python,
    text,
)

GEMINI = "gemini-media-fixture"
CLAUDE = "claude-media-fixture"
CHAT = "glm-media-fixture"
MODALITIES = {
    GEMINI: ["text", "image", "audio", "video"],
    CLAUDE: ["text", "image"],
    CHAT: ["text", "audio"],
}
MODELS_DEV = {
    "fixture": {
        "id": "fixture",
        "name": "Fixture",
        "api": "http://127.0.0.1",
        "models": {
            model: {
                "limit": {"context": 200000, "output": 4096},
                "modalities": {"input": modalities, "output": ["text"]},
            }
            for model, modalities in MODALITIES.items()
        },
    }
}


def wav(samples: int = 4) -> bytes:
    """A whole 16-bit mono WAV of silent samples."""
    fmt = struct.pack("<HHIIHH", 1, 1, 8000, 16000, 2, 16)
    data = b"\x00" * (2 * samples)
    chunks = b"fmt " + struct.pack("<I", 16) + fmt + b"data"
    chunks += struct.pack("<I", len(data)) + data
    return b"RIFF" + struct.pack("<I", 4 + len(chunks)) + b"WAVE" + chunks


def webm() -> bytes:
    """An EBML header naming WebM, then a segment that runs to the end."""
    doctype = b"\x42\x82\x84webm"
    segment = b"\xec\x81\x00"
    return (
        b"\x1a\x45\xdf\xa3"
        + bytes([0x80 | len(doctype)])
        + doctype
        + b"\x18\x53\x80\x67"
        + bytes([0x80 | len(segment)])
        + segment
    )


WAV, WEBM = wav(), webm()
WAV_DATA = base64.b64encode(WAV).decode()
# Past a picture's 5 MiB bound, within a clip's 20 MiB.
LONG_WAV = wav(3_500_000)
LONG_WAV_DATA = base64.b64encode(LONG_WAV).decode()
WEBM_DATA = base64.b64encode(WEBM).decode()
OMITTED = "[1 clip(s) omitted: this model does not read audio/wav]"


def answered(request: dict) -> bool:
    """Whether the request carries a tool result, on the Gemini or Messages wire."""
    return "functionResponse" in json.dumps(request) or '"tool_result"' in json.dumps(
        request
    )


def asking(provider: Provider, words: str) -> list[dict]:
    """The requests whose conversation holds `words`."""
    return [
        request["request"]
        for request in provider.requests
        if words in json.dumps(request["request"])
    ]


def inline(request: dict) -> list[tuple[str, str]]:
    """Every Gemini inline part of a request, as (MIME type, base64)."""
    return [
        (part["inlineData"]["mimeType"], part["inlineData"]["data"])
        for content in request["contents"]
        for part in content["parts"]
        if "inlineData" in part
    ]


@exclusive_class
class MediaInputTests(unittest.TestCase):
    def start(self, model: str, script) -> tuple[Albedo, Provider]:
        provider = Provider(
            script, catalog={"data": [{"id": model_id} for model_id in MODALITIES]}
        )
        self.addCleanup(provider.close)

        def offline(app: Albedo) -> None:
            (app.home / "models.json").write_text(json.dumps(MODELS_DEV))
            (app.home / "models.json.index").unlink(missing_ok=True)
            app.write_extensions({"models": {"refreshHours": 0}})

        app = Albedo(
            provider,
            providers={
                "go": {
                    "extension": "opencode-go",
                    "baseUrl": provider.url,
                    "apiKey": "go-key",
                    "model": model,
                    "protocol": "chat_completions",
                }
            },
            prepare=offline,
        )
        app.__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        return app, provider

    def use(self, app: Albedo, session: str, model: str) -> None:
        with app.api(f"/sessions/{session}/configuration") as response:
            response.read()
            etag = response.headers["ETag"]
        app.api(
            f"/sessions/{session}/configuration",
            {"model": model},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()

    def attach(self, app: Albedo, session: str, mime: str, data: str):
        return app.api(
            f"/sessions/{session}/inputs/{operation_id()}",
            {
                "kind": "message",
                "text": "listen",
                "images": [{"mime_type": mime, "data": data}],
            },
            method="PUT",
        )

    def upload(self, app: Albedo, session: str, upload: str, mime: str, data: bytes):
        return app.api(
            f"/sessions/{session}/uploads/{upload}",
            data,
            method="PUT",
            headers={"Content-Type": mime},
        )

    def send(self, app: Albedo, session: str, words: str, upload: str):
        return app.api(
            f"/sessions/{session}/inputs/{operation_id()}",
            {"kind": "message", "text": words, "images": [{"upload": upload}]},
            method="PUT",
        )

    def refusal(self, call) -> tuple[int, str]:
        with self.assertRaises(urllib.error.HTTPError) as refused:
            call().close()
        return refused.exception.code, json.load(refused.exception)["code"]

    def test_a_raw_upload_reaches_the_model_once(self) -> None:
        app, provider = self.start(GEMINI, lambda request: text("ok"))
        session = app.session()
        upload = operation_id()
        with self.upload(app, session, upload, "audio/mpeg", LONG_MP3) as response:
            kept = json.load(response)
        self.assertEqual(
            (kept["id"], kept["mime_type"], kept["size"], kept["width"]),
            (upload, "audio/mpeg", len(LONG_MP3), 0),
        )
        with self.upload(app, session, upload, "audio/mpeg", LONG_MP3) as response:
            self.assertEqual(json.load(response), kept)
        self.assertEqual(
            self.refusal(lambda: self.upload(app, session, upload, "audio/wav", WAV)),
            (409, "id_conflict"),
        )
        for mime, data in (("audio/wav", WAV[:-1]), ("video/webm", WAV)):
            self.assertEqual(
                self.refusal(
                    lambda: self.upload(app, session, operation_id(), mime, data)
                ),
                (400, "image_invalid"),
            )

        sent = {"kind": "message", "text": "listen up", "images": [{"upload": upload}]}
        operation = operation_id()
        with app.api(
            f"/sessions/{session}/inputs/{operation}", sent, method="PUT"
        ) as response:
            self.assertEqual(response.status, 202)
        app.idle(session)
        # a client that lost the answer re-sends, and the model gets the clip once.
        self.upload(app, session, upload, "audio/mpeg", LONG_MP3).close()
        app.api(f"/sessions/{session}/inputs/{operation}", sent, method="PUT").close()
        self.assertFalse((app.home / "uploads" / session / upload).exists())
        self.assertEqual(
            inline(asking(provider, "listen up")[-1]), [("audio/mpeg", LONG_MP3_DATA)]
        )
        for name in (upload, operation_id()):
            self.assertEqual(
                self.refusal(lambda: self.send(app, session, "again", name)),
                (409, "upload_unknown"),
            )

        self.upload(app, session, operation_id(), "audio/mpeg", LONG_MP3).close()
        app.delete_tree(session)
        self.assertFalse((app.home / "uploads" / session).exists())

    def test_an_upload_waits_out_a_model_that_cannot_hear_it(self) -> None:
        app, provider = self.start(CLAUDE, lambda request: text("ok"))
        session = app.session()
        upload = operation_id()
        self.upload(app, session, upload, "audio/wav", WAV).close()
        self.assertEqual(
            self.refusal(lambda: self.send(app, session, "hear this", upload)),
            (409, "image_rejected"),
        )
        self.use(app, session, GEMINI)
        self.send(app, session, "hear this", upload).close()
        app.idle(session)
        self.assertEqual(
            inline(asking(provider, "hear this")[-1]), [("audio/wav", WAV_DATA)]
        )

    def test_a_cell_shows_clips_to_a_model_that_reads_them(self) -> None:
        code = (
            "import base64\n"
            f"print(show_image(base64.b64decode({WAV_DATA!r}), base64.b64decode({WEBM_DATA!r})))"
        )

        app, provider = self.start(
            GEMINI,
            lambda request: text("heard it") if answered(request) else python(code),
        )
        session = app.session()
        app.prompt(session, "play them").close()
        app.idle(session)

        [sent] = [
            request for request in asking(provider, "play them") if answered(request)
        ]
        self.assertEqual(
            inline(sent), [("audio/wav", WAV_DATA), ("video/webm", WEBM_DATA)]
        )
        self.assertIn("Tool result media:", json.dumps(sent))
        result = next(
            part["functionResponse"]["response"]["output"]
            for content in sent["contents"]
            for part in content["parts"]
            if "functionResponse" in part
        )
        self.assertIn("attached audio/wav, 52 bytes", cell_result(result)["output"])

    def test_a_cell_shows_a_clip_larger_than_a_result_frame(self) -> None:
        # past the kernel link's 8 MiB frame, so the clip crosses in raw parts.
        frames = 31_000
        code = f"{inspect.getsource(mp3)}\nprint(show_media(mp3({frames})))"
        app, provider = self.start(
            GEMINI,
            lambda request: text("heard it") if answered(request) else python(code),
        )
        session = app.session()
        app.prompt(session, "play the long one").close()
        app.idle(session)

        [sent] = [
            request
            for request in asking(provider, "play the long one")
            if answered(request)
        ]
        clip = mp3(frames)
        self.assertGreater(len(clip), 12 * 1024 * 1024)
        self.assertEqual(
            [
                (mime, hashlib.sha256(base64.b64decode(data)).hexdigest())
                for mime, data in inline(sent)
            ],
            [("audio/mpeg", hashlib.sha256(clip).hexdigest())],
        )

    def test_a_switch_away_from_clips_leaves_a_note_and_refuses_new_ones(self) -> None:
        app, provider = self.start(GEMINI, lambda request: text("ok"))
        session = app.session()
        self.attach(app, session, "audio/wav", WAV_DATA).close()
        app.idle(session)
        self.assertEqual(
            inline(asking(provider, "listen")[-1]), [("audio/wav", WAV_DATA)]
        )

        self.use(app, session, CLAUDE)
        sent = len(provider.requests)
        with self.assertRaises(urllib.error.HTTPError) as refused:
            self.attach(app, session, "audio/wav", WAV_DATA).close()
        self.assertEqual(refused.exception.code, 409)
        self.assertIn(
            "this model does not read audio/wav", json.load(refused.exception)["detail"]
        )
        self.assertEqual(len(provider.requests), sent)

        show = f"import base64\nshow_media(base64.b64decode({WAV_DATA!r}))"
        provider.script = lambda request: (
            text("done") if answered(request) else python(show)
        )
        app.prompt(session, "after the switch").close()
        app.idle(session)
        switched = asking(provider, "after the switch")
        self.assertEqual(len(switched), 2)
        for request in switched:
            # the cell's source quotes the clip, so only an attachment would carry it.
            blocks = [
                block
                for message in request["messages"]
                if isinstance(message["content"], list)
                for block in message["content"]
            ]
            self.assertEqual(
                [
                    block
                    for block in blocks
                    if block.get("type") in ("image", "document")
                ],
                [],
            )
            self.assertNotIn('"audio/wav"', json.dumps(request))
            self.assertIn(OMITTED, json.dumps(request))
        result = next(
            block
            for message in switched[-1]["messages"]
            if isinstance(message["content"], list)
            for block in message["content"]
            if block.get("type") == "tool_result"
        )
        failed = cell_result(result["content"][0]["text"])
        self.assertEqual(failed["status"], "error")
        self.assertIn(
            "ValueError: this model does not read audio/wav; it reads no audio or video",
            failed["output"],
        )

    def test_uploaded_clips_are_served_and_reload_after_a_restart(self) -> None:
        app, provider = self.start(GEMINI, lambda request: text("ok"))
        session = app.session()
        with self.attach(app, session, "video/webm", WEBM_DATA) as response:
            self.assertEqual(response.status, 202)
        app.idle(session)
        self.attach(app, session, "audio/wav", LONG_WAV_DATA).close()
        app.idle(session)

        [image, long] = [
            part["image"]
            for entry in app.history(session)["items"]
            if entry["kind"] == "user"
            for part in entry["content"]
            if part["kind"] == "image"
        ]
        self.assertEqual(long["original_bytes"], len(LONG_WAV))
        self.assertEqual(
            (
                image["mime_type"],
                image["width"],
                image["height"],
                image["original_bytes"],
            ),
            ("video/webm", 0, 0, len(WEBM)),
        )
        url = image["reference"]["url"]
        for query in ("", "?edge=256"):
            with app.api(url + query) as response:
                self.assertEqual(response.headers["content-type"], "video/webm")
                self.assertEqual(response.read(), WEBM)
        for query in ("", "?edge=256"):
            with app.api(url + query, headers={"Range": "bytes=4-9"}) as response:
                self.assertEqual(response.status, 206)
                self.assertEqual(
                    response.headers["content-range"], f"bytes 4-9/{len(WEBM)}"
                )
                self.assertEqual(response.read(), WEBM[4:10])

        app.restart()
        app.prompt(session, "once more").close()
        app.idle(session)
        self.assertEqual(
            inline(asking(provider, "once more")[-1]),
            [("video/webm", WEBM_DATA), ("audio/wav", LONG_WAV_DATA)],
        )
        with app.api(url) as response:
            self.assertEqual(response.read(), WEBM)
        with app.api(long["reference"]["url"]) as response:
            self.assertEqual(response.read(), LONG_WAV)

    def test_chat_completions_sends_audio_as_input_audio(self) -> None:
        app, provider = self.start(CHAT, lambda request: text("ok"))
        session = app.session()
        self.attach(app, session, "audio/wav", WAV_DATA).close()
        app.idle(session)

        [part] = [
            part
            for message in asking(provider, "listen")[-1]["messages"]
            if isinstance(message["content"], list)
            for part in message["content"]
            if part["type"] == "input_audio"
        ]
        self.assertEqual(part["input_audio"], {"data": WAV_DATA, "format": "wav"})

        with self.assertRaises(urllib.error.HTTPError) as refused:
            self.attach(app, session, "video/webm", WEBM_DATA).close()
        self.assertEqual(refused.exception.code, 409)


if __name__ == "__main__":
    unittest.main()
