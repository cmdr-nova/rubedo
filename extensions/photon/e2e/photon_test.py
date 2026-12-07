"""A paired iMessage turn can text back once, even when Photon replays it
across a daemon restart. The daemon runs the Photon helper as its own process
against a local Photon fixture; only the assembled daemon spawns it, carries
its events into the session, and resumes it from its checkpoint after a
restart. Formatting, frame budgets, photos, and refusal trailers are tested in
test/photon, and the pairing and outbox rules in extensions/photon/test."""

import json
import os
import selectors
import subprocess
import unittest
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, Reply, exclusive, python, text, wait_until

FIXTURE = Path(__file__).resolve().parents[3] / "e2e" / "fixtures" / "photon"
RECIPIENT = "+15550101111"


@exclusive
class PhotonTests(unittest.TestCase):
    def respond(self, request: dict[str, Any]) -> Reply:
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
                        f"Path({guid!r}).write_text(receipt)\nawait end_turn()"
                    )
        return text("done")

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

    def start_provider_fixture(self, app: Albedo) -> tuple[str, str]:
        server = subprocess.Popen(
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
        self.addCleanup(output.close)
        self.addCleanup(server.wait)
        self.addCleanup(server.terminate)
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
        return bound["address"], bound["cloud"]

    def test_text_and_resume(self) -> None:
        provider = Provider(self.respond)
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as self.app:
            session = self.app.session()
            self.events: list[dict[str, Any]] = []
            self.publish({"guid": "old", "text": "before pairing"})
            address, _ = self.start_provider_fixture(self.app)
            token_file = self.app.root / "photon-token"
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

            self.app.restart(prepare=pair)
            wait_until(
                lambda: any(c.get("after") == 1 for c in self.calls()),
                30,
                "no initial Photon checkpoint",
            )
            self.publish(
                {"guid": "echo", "text": "outgoing", "outgoing": True},
                {"guid": "first-text", "text": "hello"},
            )
            self.wait_reply("first-text")
            self.app.restart(
                prepare=lambda _: self.publish(
                    {"guid": "offline-text", "text": "hello again"}
                )
            )
            self.wait_reply("offline-text")
            sends = [c for c in self.calls() if c["kind"] == "send"]
            self.assertEqual(
                [c["text"] for c in sends],
                ["answer to first-text", "answer to offline-text"],
            )
            self.assertEqual({c["chatGuid"] for c in sends}, {f"any;-;{RECIPIENT}"})
            self.assertEqual(
                [c.get("replyTo") for c in sends],
                [{"messageGuid": "first-text"}, None],
            )
            reactions = [c for c in self.calls() if c["kind"] == "react"]
            self.assertEqual(
                len(reactions), 1, "Tapback duplicated or missing across restart"
            )
            self.assertEqual(
                reactions[0]["target"],
                {"chatGuid": f"any;-;{RECIPIENT}", "messageGuid": "first-text"},
            )
            self.assertEqual(reactions[0]["reaction"], {"kind": 6, "emoji": "🎉"})
            self.assertTrue(reactions[0]["isSet"])
            prompts = json.dumps(provider.requests)
            self.assertNotIn("iMessage [old]", prompts)
            self.assertNotIn("iMessage [echo]", prompts)

    def wait_reply(self, guid: str) -> None:
        wait_until(
            lambda: (self.app.workspace / guid).exists(),
            45,
            f"no iMessage reply for {guid}",
        )
