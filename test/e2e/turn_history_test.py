"""A turn's worker reads its own history after the turn's opening commit.

The session no longer hands the worker a projected copy: the worker reads the
transcript through the boundary that commit returned. Inputs that joined the
turn just before it opened, and rows committed before them, must all reach the
turn's first request, once each.
"""

import json
import unittest
from urllib.parse import urlencode

from harness import Albedo, Provider, text


class TurnHistoryTests(unittest.TestCase):
    def test_inputs_queued_before_the_turn_are_in_its_first_request(self):
        requests = []
        provider = Provider(lambda request: requests.append(request) or text("noted"))
        self.addCleanup(provider.close)
        with Albedo(provider, protocol="responses") as app:
            session = app.session()
            app.prompt(session, "first-turn-7731").close()
            app.idle(session)
            # A note never starts a turn: it waits, then rides ahead of the
            # next message in that turn's opening commit.
            query = urlencode({"workspace": str(app.workspace)})
            with app.api(
                f"/extensions/work/items?{query}",
                {"title": "queued-note-5520", "notify_session_id": session},
                method="POST",
            ) as response:
                notification = json.load(response)["notification"]
            self.assertEqual(notification["state"], "queued", notification)
            self.assertEqual(len(requests), 1)
            app.prompt(session, "second-turn-9183").close()
            app.idle(session)
            self.assertEqual(len(requests), 2)
            sent = json.dumps(requests[1]["input"])
            for marker in ("first-turn-7731", "queued-note-5520", "second-turn-9183"):
                self.assertEqual(sent.count(marker), 1, (marker, sent))
            self.assertLess(
                sent.index("first-turn-7731"), sent.index("queued-note-5520")
            )
            self.assertLess(
                sent.index("queued-note-5520"), sent.index("second-turn-9183")
            )


if __name__ == "__main__":
    unittest.main()
