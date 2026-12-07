"""The webhook intake listener in the assembled daemon.

The defect class: the daemon's boot binds no intake, binds the default port
someone else holds instead of walking up past it, advertises a delivery url
on a port it does not hold, serves its other routes on the intake, or files a
signed delivery that never wakes its session, or wakes it twice. The intake is
a second listener the daemon opens at boot, so only a real daemon on a real
port shows it. Signature, idempotency and receipt rules are modelled in
apps/albedo/test/albedo/composition/webhook_ledger_model_test.gleam, intake
gating in webhooks_test.gleam beside it, and secret storage in
extensions/webhooks/test.
"""

import hashlib
import hmac
import json
import random
import socket
import time
import unittest
import urllib.error
import urllib.request
from typing import Any

from harness import Albedo, Provider, exclusive, text


# exclusive: boots a daemon whose intake port a foreign socket already holds
@exclusive
class WebhookIntakeTests(unittest.TestCase):
    def setUp(self) -> None:
        self.held = held_run_below_a_free_port()
        for sock in self.held:
            self.addCleanup(sock.close)
        self.taken = self.held[0].getsockname()[1]
        self.provider = Provider(lambda _request: text("acknowledged"))
        self.addCleanup(self.provider.close)
        self.app = Albedo(
            self.provider,
            protocol="responses",
            prepare=lambda app: app.env.update(ALBEDO_WEBHOOK_PORT=str(self.taken)),
        )
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.app.daemon.install_shared_features()

    def test_a_delivery_through_a_walked_up_intake_wakes_its_session_once(
        self,
    ) -> None:
        intake_port = self.app.connection["webhook_port"]
        self.assertEqual(intake_port, self.taken + len(self.held))
        session = self.app.session()
        name = f"walk-up-{self.provider.route}"
        with self.app.api(
            "/extensions/webhooks/hooks",
            {"name": name, "session_id": session},
        ) as response:
            created = json.load(response)
        hook, secret = created["resource"]["value"], created["secret"]
        hook_route = f"/extensions/webhooks/hooks/{hook['id']}"
        path = hook_route + "/deliveries"
        body = b'{"status":"down"}'
        signature = (
            "sha256=" + hmac.new(secret.encode(), body, hashlib.sha256).hexdigest()
        )

        def deliver(port: int) -> Any:
            # Sent the way a proxy forwards it, under the proxy's own Host:
            # the signature admits a delivery, not the Host.
            request = urllib.request.Request(
                f"http://127.0.0.1:{port}{path}",
                data=body,
                headers={
                    "Host": "relay.tailnet.example:8089",
                    "X-Albedo-Signature": signature,
                    "X-Albedo-Event-Id": "alert-1",
                },
            )
            return urllib.request.urlopen(request, timeout=25)

        with self.app.api(
            f"/extensions/webhooks/hooks?session_id={session}"
        ) as response:
            listed = json.load(response)["items"]
        self.assertEqual(
            [item["delivery_url"] for item in listed],
            [f"http://127.0.0.1:{intake_port}{path}"],
        )
        with deliver(intake_port) as response:
            self.assertEqual(response.status, 202)
            delivery = json.load(response)["delivery_id"]
        with deliver(intake_port) as response:
            self.assertEqual(json.load(response)["delivery_id"], delivery)
        with self.assertRaises(urllib.error.HTTPError) as refused:
            urllib.request.urlopen(
                f"http://127.0.0.1:{intake_port}{hook_route}", timeout=25
            )
        self.assertEqual(refused.exception.code, 404)
        for sock in self.held:
            sock.close()
        with self.assertRaises(urllib.error.URLError) as unbound:
            deliver(self.taken)
        self.assertIsInstance(unbound.exception.reason, ConnectionRefusedError)

        deadline = time.monotonic() + 40
        while not self.provider.requests:
            self.assertLess(time.monotonic(), deadline, "the delivery woke nothing")
            time.sleep(0.25)
        self.app.idle(session, timeout=40)
        self.assertEqual(len(self.provider.requests), 1)
        self.assertIn(name, json.dumps(self.provider.requests[0]))


def held_run_below_a_free_port(length: int = 3) -> list[socket.socket]:
    """Listening sockets on `length` consecutive ports below the OS's
    ephemeral range, where daemons on port 0 never land, with the next port
    up free: a daemon told to start at the first must walk up past them all."""
    for _ in range(50):
        first = random.randrange(20_000, 30_000)
        held = []
        try:
            for port in range(first, first + length):
                sock = socket.socket()
                held.append(sock)
                sock.bind(("127.0.0.1", port))
                sock.listen()
            probe = socket.socket()
            try:
                probe.bind(("127.0.0.1", first + length))
            finally:
                probe.close()
            return held
        except OSError:
            for sock in held:
                sock.close()
    raise AssertionError("no free run of ports")


if __name__ == "__main__":
    unittest.main()
