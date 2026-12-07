"""Spawning a child asks endpoints that never answer once, together.

A bare model the parent's provider does not list is looked up on every other
profile, and a generic profile asks its endpoint's `/models`. An endpoint that
accepts connections and never answers costs one fetch timeout: asked one after
another, three of them held a spawn for three timeouts, and two spawns that
arrived together each opened their own connection and waited their own
timeout. The parent's own profile, when its list must be fetched, is asked
with them, so a slow parent endpoint does not put its wait ahead of theirs; a
parent list at hand answers alone. The wait is the daemon's, so this runs
through the real daemon.
"""

import json
import socket
import threading
import time
import unittest
from collections.abc import Sequence
from typing import Any

from harness import Albedo, Provider, exclusive, operation_id, text

STALLED = 3
# A list never fetched is waited on for 8 s (robot-docs/models.md). Asked
# together, the stalled endpoints are reached within moments of each other;
# asked in sequence, each one 8 s after the last. The spawn's wall time also
# holds the child's creation, which stretches on a starved machine, so it is
# only bounded below two sequential waits.
WINDOW_SECONDS = 4
CEILING_SECONDS = 16


class Listing(Provider):
    """A provider whose /models lists `ids` after `delay` seconds, counting asks."""

    def __init__(self, ids: Sequence[str]) -> None:
        super().__init__(
            lambda _request: text("ok"), catalog={"data": [{"id": i} for i in ids]}
        )
        self.delay: float = 0
        self.asked = 0
        self.answered_at: float | None = None

    def _get(owner, self: Any) -> None:
        owner.asked += 1
        time.sleep(owner.delay)
        owner.answered_at = time.monotonic()
        super()._get(self)


class StalledEndpointsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(lambda _request: text("ok"))
        self.addCleanup(self.provider.close)
        self.held: list[list[socket.socket]] = []
        self.accepted: list[list[float]] = []
        route = self.provider.route
        self.shared = f"shared-{route}"
        self.parent = Listing([f"fixture-alpha-{route}", self.shared])
        self.addCleanup(self.parent.close)
        profiles = {
            f"alpha-{route}": self.profile(
                self.parent.url + "/v1", f"fixture-alpha-{route}"
            ),
            f"beta-{route}": self.profile(
                self.provider.url + "/beta/v1", f"fixture-beta-{route}"
            ),
        }
        for number in range(STALLED):
            profiles[f"stalled{number}-{self.provider.route}"] = self.profile(
                self.stall(), f"fixture-stalled{number}-{self.provider.route}"
            )
        self.alpha = f"alpha-{self.provider.route}"
        self.beta = f"beta-{self.provider.route}"
        self.model = f"fixture-beta-{self.provider.route}"
        self.app = Albedo(self.provider, providers=profiles).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def profile(self, url: str, model: str) -> dict[str, str]:
        return {
            "extension": "openai",
            "baseUrl": url,
            "apiKey": "key",
            "model": model,
            "protocol": "chat_completions",
        }

    def stall(self) -> str:
        """An endpoint url whose server accepts connections and never answers."""
        server = socket.create_server(("127.0.0.1", 0))
        connections: list[socket.socket] = []
        accepted: list[float] = []

        def hold() -> None:
            while True:
                try:
                    connections.append(server.accept()[0])
                    accepted.append(time.monotonic())
                except OSError:
                    return

        threading.Thread(target=hold, daemon=True).start()
        self.held.append(connections)
        self.accepted.append(accepted)
        self.addCleanup(lambda: [c.close() for c in connections])
        self.addCleanup(server.close)
        return f"http://127.0.0.1:{server.getsockname()[1]}/v1"

    def spawn(self, parent: str, name: str, model: str | None = None) -> dict[str, Any]:
        session = operation_id()
        body = {
            "kind": "child",
            "parent_id": parent,
            "address": name,
            "name": name,
            "initial_input_id": operation_id(),
            "task": "scan",
            "model": model or self.model,
        }
        with self.app.api(
            f"/sessions/{session}", body, method="PUT", headers={"If-None-Match": "*"}
        ) as response:
            return json.load(response)

    def asked_together(self) -> list[float]:
        """When the stalled endpoints were first reached, after checking
        they were reached within one window of each other."""
        self.assertEqual([len(c) for c in self.held], [1] * STALLED)
        first = [times[0] for times in self.accepted]
        self.assertLess(max(first) - min(first), WINDOW_SECONDS)
        return first

    def test_stalled_endpoints_are_asked_together_not_in_sequence(self) -> None:
        parent = self.app.session()
        began = time.monotonic()
        made = self.spawn(parent, "scout")
        elapsed = time.monotonic() - began
        self.assertEqual(made["provider_profile"], self.beta)
        self.asked_together()
        self.assertLess(elapsed, CEILING_SECONDS)

    # exclusive: another test's spawn on the shared daemon asks this parent's
    # endpoint before its delay is set, so it answers at once
    @exclusive
    def test_a_slow_parent_endpoint_is_asked_with_the_stalled_ones(self) -> None:
        parent = self.app.session()
        self.parent.delay = 3
        began = time.monotonic()
        made = self.spawn(parent, "scout")
        elapsed = time.monotonic() - began
        self.assertEqual(made["provider_profile"], self.beta)
        self.assertEqual(self.parent.asked, 1)
        # The stalled endpoints were reached while the parent's was still
        # answering, not after it.
        assert self.parent.answered_at is not None
        self.assertLess(max(self.asked_together()), self.parent.answered_at)
        self.assertLess(elapsed, CEILING_SECONDS)

    # exclusive: on the shared daemon, other tests' spawns ask every saved
    # profile, these stalled ones included
    @exclusive
    def test_a_parent_list_at_hand_asks_no_other_endpoint(self) -> None:
        parent = self.app.session()
        with self.app.api(f"/models?provider_profile={self.alpha}") as response:
            listed = [item["id"] for item in json.load(response)["items"]]
        self.assertIn(self.shared, listed)
        made = self.spawn(parent, "scout", model=self.shared)
        self.assertEqual(made["provider_profile"], self.alpha)
        self.assertEqual(self.parent.asked, 1)
        self.assertEqual([len(c) for c in self.held], [0] * STALLED)

    def test_spawns_that_arrive_together_share_one_connection_per_endpoint(
        self,
    ) -> None:
        parent = self.app.session()
        made = []
        threads = [
            threading.Thread(target=lambda n=n: made.append(self.spawn(parent, n)))
            for n in ("scout-1", "scout-2")
        ]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(len(made), 2)
        self.assertEqual([len(c) for c in self.held], [1] * STALLED)


if __name__ == "__main__":
    unittest.main()
