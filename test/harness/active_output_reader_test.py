"""The active-output collector must observe the scripted prefix and completion.

A real daemon normally sends both. Use authored frames to verify that a
same-length replacement or a clean EOF cannot satisfy the assertions.
"""

import io
import json
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from typing import Any, cast
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "e2e"))
from active_output_test import PausedOutput


class ActiveOutputReaderTests(unittest.TestCase):
    def collect(self, prefix: str) -> PausedOutput:
        app = Mock()
        app.session.return_value = "session"
        stream = b"".join(
            b"data: " + json.dumps({"events": [event]}).encode() + b"\n\n"
            for event in [
                {"type": "reset"},
                {"type": "text", "data": {"text": prefix}},
            ]
        )
        app.api.side_effect = [io.BytesIO(stream), io.BytesIO()]
        return PausedOutput(self, app, cast("Any", SimpleNamespace()), ["expected"])

    def test_rejects_replaced_prefix_of_the_same_length(self) -> None:
        with self.assertRaisesRegex(AssertionError, "streamed prefix differs"):
            self.collect("replaced")

    def test_rejects_eof_without_turn_completed(self) -> None:
        with self.assertRaisesRegex(
            AssertionError, "stream ended before turn_completed"
        ):
            self.collect("expected").finish(self)
