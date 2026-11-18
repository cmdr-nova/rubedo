"""Text the real daemon through Photon's SDK and resume the chat after restart."""

import json
from pathlib import Path
import shutil
import subprocess
import unittest

from harness import Albedo, Provider, exclusive, python, text, wait_until

FIXTURE = Path(__file__).parent.resolve() / "fixtures" / "photon"


@exclusive
class PhotonTests(unittest.TestCase):
    def respond(self, request):
        last = request["input"][-1]
        if last.get("type") != "function_call_output":
            for guid in ("first-text", "offline-text"):
                if f"iMessage [{guid}]" in json.dumps(last):
                    return python(
                        "from pathlib import Path\n"
                        f"receipt = await photon.reply({guid!r}, 'answer to {guid}')\n"
                        "assert receipt == 'sent-guid', receipt\n"
                        f"assert await photon.reply({guid!r}, 'answer to {guid}') == receipt\n"
                        f"Path({guid!r}).write_text(receipt)\nawait end_turn()"
                    )
        return text("done")

    def calls(self):
        log = self.app.root / "calls"
        return (
            [json.loads(line) for line in log.read_text().splitlines()]
            if log.exists()
            else []
        )

    def publish(self, *events):
        self.events.extend(events)
        path = self.app.root / "events"
        temporary = path.with_suffix(".new")
        temporary.write_text(json.dumps(self.events))
        temporary.replace(path)

    def test_text_and_resume(self):
        provider = Provider(self.respond)
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as self.app:
            session = self.app.session()
            self.events = []
            self.publish({"guid": "old", "text": "before pairing"})
            helper = shutil.which("albedo-photon")
            assert helper is not None, (
                "the development shell must provide albedo-photon"
            )
            with subprocess.Popen(
                ["node", FIXTURE / "server.cjs", Path(helper).resolve(), self.app.root]
            ) as server:
                try:
                    address = self.app.root / "address"
                    wait_until(address.exists, 10, "fixture failed to bind")

                    token_file = self.app.root / "photon-token"
                    token_file.write_text("local-fixture-token\n")
                    token_file.chmod(0o600)

                    def pair(app):
                        app.write_extensions({"enabled": {"photon": True}})
                        app.env.update(
                            ALBEDO_PHOTON_ADDRESS=address.read_text(),
                            ALBEDO_PHOTON_TOKEN_FILE=str(token_file),
                            ALBEDO_PHOTON_RECIPIENT="+15550101111",
                            ALBEDO_PHOTON_SESSION_ID=session,
                            SSL_CERT_FILE=str(FIXTURE / "localhost.pem"),
                            NIX_SSL_CERT_FILE=str(FIXTURE / "localhost.pem"),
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
                    self.assertEqual(
                        {c["chatGuid"] for c in sends}, {"any;-;+15550101111"}
                    )
                    prompts = json.dumps(provider.requests)
                    self.assertNotIn("iMessage [old]", prompts)
                    self.assertNotIn("iMessage [echo]", prompts)
                finally:
                    server.terminate()

    def wait_reply(self, guid):
        wait_until(
            lambda: (self.app.workspace / guid).exists(),
            45,
            f"no iMessage reply for {guid}",
        )
