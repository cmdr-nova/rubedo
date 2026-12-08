"""The active-output collector must observe the scripted prefix and completion.

A real daemon normally sends both. Use authored frames to verify that a
same-length replacement or a clean EOF cannot satisfy the assertions.
"""

import io
import json
import sys
from pathlib import Path
from types import SimpleNamespace
from typing import Any, cast
from unittest.mock import Mock

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "e2e"))
from active_output_test import PausedOutput


def collect(prefix: str) -> PausedOutput:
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
    return PausedOutput(app, cast("Any", SimpleNamespace()), ["expected"])


def test_rejects_replaced_prefix_of_the_same_length() -> None:
    with pytest.raises(AssertionError, match="streamed prefix differs"):
        collect("replaced")


def test_rejects_eof_without_turn_completed() -> None:
    with pytest.raises(AssertionError, match="stream ended before turn_completed"):
        collect("expected").finish()
