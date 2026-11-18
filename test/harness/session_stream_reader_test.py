"""Sequential stream assertions must see later events in the same SSE batch.

The real daemon can split or coalesce these events, so feed one authored batch
to the test reader to exercise the coalesced schedule deterministically.
"""

import json
from pathlib import Path
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "e2e"))
from session_status_test import Stream


class SessionStreamReaderTests(unittest.TestCase):
    def test_second_match_survives_in_the_same_batch(self):
        started = {"type": "kernel", "data": {"live_job_count": 1}}
        ended = {"type": "kernel", "data": {"live_job_count": 0}}
        batch = json.dumps({"events": [started, ended]}).encode()
        app = SimpleNamespace(connection={"port": 1, "token": "fixture"})
        with patch("session_status_test.http.client.HTTPConnection") as connect:
            connect.return_value.getresponse.return_value = [
                b"data: " + batch + b"\n\n"
            ]
            stream = Stream(app, "session")
            self.addCleanup(stream.close)

        self.assertEqual(stream.pushed(lambda event: event == started, 1), started)
        self.assertEqual(stream.pushed(lambda event: event == ended, 1), ended)
