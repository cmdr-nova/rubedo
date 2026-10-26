"""Pinned sessions keep an order a client can change, and archiving leaves it alone.

The daemon renumbers every pin in the commit that moves one, and refuses a move
that names a session that is not pinned; only a daemon with its storage shows both.
"""

import json
import unittest
import urllib.error

from harness import Albedo, Provider, text


class SessionPinsTests(unittest.TestCase):
    def setUp(self):
        provider = Provider(lambda _request: text("done"))
        self.addCleanup(provider.close)
        self.app = Albedo(provider).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.sessions = [self.app.session() for _ in range(3)]

    def patch(self, session, preferences, etag=None):
        route = f"/sessions/{session}?view=configuration"
        if etag is None:
            with self.app.api(route) as response:
                response.read()
                etag = response.headers["ETag"]
        with self.app.api(
            route,
            {"preferences": preferences},
            method="PATCH",
            headers={"If-Match": etag, "Content-Type": "application/merge-patch+json"},
        ) as response:
            return json.load(response)

    def rejected(self, session, preferences):
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.patch(session, preferences)
        return caught.exception.code, json.load(caught.exception)["code"]

    def pinned(self):
        """Our sessions, pinned, in the order the daemon lists them."""
        with self.app.api("/sessions?scope=roots&limit=200") as response:
            items = json.load(response)["items"]
        ours = [item for item in items if item["id"] in self.sessions]
        ranked = sorted(
            (item for item in ours if item["preferences"]["pinned"]),
            key=lambda item: item["preferences"]["pin_order"],
        )
        return [item["id"] for item in ranked]

    def test_pins_move_among_each_other(self):
        first, second, third = self.sessions
        for session in self.sessions:
            self.patch(session, {"pinned": True})
        self.assertEqual(self.pinned(), [first, second, third])

        self.patch(third, {"pin_before": first})
        self.assertEqual(self.pinned(), [third, first, second])

        self.patch(third, {"pin_before": None})
        self.assertEqual(self.pinned(), [first, second, third])

        self.patch(first, {"archived": True})
        self.assertEqual(self.pinned(), [first, second, third])

    def test_a_move_is_refused_unless_both_sessions_are_pinned(self):
        first, second, _ = self.sessions
        self.assertEqual(
            self.rejected(first, {"pin_before": second}),
            (400, "pin_move_unpinned"),
        )
        self.patch(first, {"pinned": True})
        self.assertEqual(
            self.rejected(first, {"pin_before": second}),
            (409, "pin_target_invalid"),
        )
        self.assertEqual(self.pinned(), [first])

    def test_a_pin_and_its_place_arrive_together(self):
        first, second, _ = self.sessions
        self.patch(first, {"pinned": True})
        self.patch(second, {"pinned": True, "pin_before": first})
        self.assertEqual(self.pinned(), [second, first])

    def test_a_move_renumbers_the_pins_other_clients_read(self):
        first, second, _ = self.sessions
        self.patch(first, {"pinned": True})
        self.patch(second, {"pinned": True})
        route = f"/sessions/{first}?view=configuration"
        with self.app.api(route) as response:
            response.read()
            stale = response.headers["ETag"]
        self.patch(second, {"pin_before": first})
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.patch(first, {"archived": True}, etag=stale)
        self.assertEqual(caught.exception.code, 412)


if __name__ == "__main__":
    unittest.main()
