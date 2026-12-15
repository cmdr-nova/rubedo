"""A paired iMessage turn can text back once, even when Photon replays it
across a daemon restart. The daemon runs the Photon helper as its own process
against a local Photon fixture; only the assembled daemon spawns it, carries
its events into the session, and resumes it from its checkpoint after a
restart. Formatting, frame budgets, photos, and refusal trailers are tested in
test/photon, and the pairing and outbox rules in extensions/photon/test."""

import contextlib
import json
import os
import selectors
import subprocess
from collections.abc import Generator
from pathlib import Path
from typing import Any

import subproc
from harness import Albedo, Provider, Reply, python, text, wait_until

FIXTURE = Path(__file__).resolve().parents[3] / "e2e" / "fixtures" / "photon"
RECIPIENT = "+15550101111"


def respond(request: dict[str, Any]) -> Reply:
    last = request["input"][-1]
    if last.get("type") != "function_call_output":
        # The first answer threads under its text; the second does not.
        for guid, thread in (("first-text", True), ("offline-text", False)):
            if f"iMessage [{guid}]" in json.dumps(last):
                return python(
                    "from pathlib import Path\n"
                    + (
                        "assert await photon.react('first-text', '🎉') "
                        "== 'reaction-guid'\n"
                        if guid == "first-text"
                        else ""
                    )
                    + "try:\n"
                    "    await photon.react('first-text', '👍')\n"
                    "except PhotonError:\n"
                    "    pass\n"
                    "else:\n"
                    "    raise AssertionError('duplicate Tapback was accepted')\n"
                    + f"receipt = await photon.reply({guid!r}, "
                    f"'answer to {guid}', thread={thread})\n"
                    "assert receipt == 'sent-guid', receipt\n"
                    f"assert await photon.reply({guid!r}, "
                    f"'answer to {guid}') == receipt\n"
                    + (
                        "att = await photon.send_file("
                        "b'hello file', name='note.txt', key='att-k1')\n"
                        "assert att == 'sent-attachment-guid', att\n"
                        "assert await photon.send_file("
                        "b'hello file', name='note.txt', key='att-k1') == att\n"
                        if guid == "first-text"
                        else ""
                    )
                    + f"Path({guid!r}).write_text(receipt)\nawait end_turn()"
                )
    return text("done")


@contextlib.contextmanager
def provider_fixture(app: Albedo) -> Generator[tuple[str, str]]:
    """The fixture's address and cloud endpoints while it runs."""
    server = subproc.popen(
        ["node", FIXTURE / "server.cjs", app.root],
        env={
            **os.environ,
            "NODE_PATH": os.environ.get("ALBEDO_PHOTON_FIXTURE_MODULES", ""),
        },
        stdout=subprocess.PIPE,
        text=True,
    )
    output = server.stdout
    assert output is not None
    try:
        # The fixture prints both endpoints once both listen, in about 0.1 s.
        # A wait on the pipe sees a line written before the deadline even
        # when this thread runs again only after it, and ends at once if the
        # fixture dies; the deadline only bounds a hang, and CI once stalled
        # three fixtures past 10 s together.
        with selectors.DefaultSelector() as pipe:
            pipe.register(output, selectors.EVENT_READ)
            if not pipe.select(30):
                raise AssertionError("fixture did not bind in 30 s")
        line = output.readline()
        if not line:
            raise AssertionError(f"fixture exited with {server.wait()} before binding")
        bound = json.loads(line)
        app.env.update(
            SSL_CERT_FILE=str(FIXTURE / "localhost.pem"),
            NIX_SSL_CERT_FILE=str(FIXTURE / "localhost.pem"),
        )
        yield bound["address"], bound["cloud"]
    finally:
        server.terminate()
        server.wait()
        output.close()


class Photon:
    """A test's published iMessage events and the fixture's call log."""

    def __init__(self, app: Albedo) -> None:
        self.app = app
        self.events: list[dict[str, Any]] = []

    def calls(self) -> list[dict[str, Any]]:
        log = self.app.root / "calls"
        return (
            [json.loads(line) for line in log.read_text().splitlines()]
            if log.exists()
            else []
        )

    def publish(self, *events: dict[str, Any]) -> None:
        self.events.extend(events)
        path = self.app.root / "events"
        temporary = path.with_suffix(".new")
        temporary.write_text(json.dumps(self.events))
        temporary.replace(path)

    def wait_reply(self, guid: str) -> None:
        wait_until(
            (self.app.workspace / guid).exists,
            45,
            f"no iMessage reply for {guid}",
        )


def test_text_and_resume() -> None:
    with (
        Provider(respond) as provider,
        Albedo(provider, protocol="responses") as app,
    ):
        photon = Photon(app)
        session = app.session()
        photon.publish({"guid": "old", "text": "before pairing"})
        with provider_fixture(app) as (address, _):
            token_file = app.root / "photon-token"
            token_file.write_text("local-fixture-token\n")
            token_file.chmod(0o600)

            def pair(app: Albedo) -> None:
                app.write_extensions({"enabled": {"photon": True}})
                app.env.update(
                    ALBEDO_PHOTON_ADDRESS=address,
                    ALBEDO_PHOTON_TOKEN_FILE=str(token_file),
                    ALBEDO_PHOTON_RECIPIENT=RECIPIENT,
                    ALBEDO_PHOTON_SESSION_ID=session,
                )

            app.restart(prepare=pair)
            wait_until(
                lambda: any(c.get("after") == 1 for c in photon.calls()),
                30,
                "no initial Photon checkpoint",
            )
            photon.publish(
                {"guid": "echo", "text": "outgoing", "outgoing": True},
                {"guid": "first-text", "text": "hello"},
            )
            photon.wait_reply("first-text")
            app.restart(
                prepare=lambda _: photon.publish(
                    {"guid": "offline-text", "text": "hello again"}
                )
            )
            photon.wait_reply("offline-text")
            sends = [c for c in photon.calls() if c["kind"] == "send"]
            assert [c["text"] for c in sends] == [
                "answer to first-text",
                "answer to offline-text",
            ]
            assert {c["chatGuid"] for c in sends} == {f"any;-;{RECIPIENT}"}
            assert [c.get("replyTo") for c in sends] == [
                {"messageGuid": "first-text"},
                None,
            ]
            reactions = [c for c in photon.calls() if c["kind"] == "react"]
            assert len(reactions) == 1, "Tapback duplicated or missing across restart"
            assert reactions[0]["target"] == {
                "chatGuid": f"any;-;{RECIPIENT}",
                "messageGuid": "first-text",
            }
            assert reactions[0]["reaction"] == {"kind": 6, "emoji": "🎉"}
            assert reactions[0]["isSet"]
            uploads = [c for c in photon.calls() if c["kind"] == "upload"]
            assert len(uploads) == 1
            assert uploads[0]["fileName"] == "note.txt"
            assert uploads[0]["size"] == len(b"hello file")
            assert uploads[0]["dataBase64"] == "aGVsbG8gZmlsZQ=="
            att_sends = [c for c in photon.calls() if c["kind"] == "send_attachment"]
            assert len(att_sends) == 1
            assert att_sends[0]["chatGuid"] == f"any;-;{RECIPIENT}"
            assert att_sends[0]["attachment"] == {
                "attachmentGuid": "spc-att-fixture",
                "attachmentName": "note.txt",
            }
            assert att_sends[0]["clientMessageId"].startswith("albedo-photon-send-")
            staging_dir = app.root / "photon-staging"
            assert not staging_dir.exists() or list(staging_dir.iterdir()) == []
            prompts = json.dumps(provider.requests)
            assert "iMessage [old]" not in prompts
            assert "iMessage [echo]" not in prompts
