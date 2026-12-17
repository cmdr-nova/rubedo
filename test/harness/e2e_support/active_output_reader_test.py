"""The active-output collector must observe the scripted prefix and completion.

A real daemon normally sends both. Use authored frames to verify that a
same-length replacement or a clean EOF cannot satisfy the assertions.
"""

import sys
from pathlib import Path
from types import SimpleNamespace
from typing import Any, Self, cast
from unittest.mock import Mock, patch

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "e2e"))
from scenarios.runtime import active_output_test
from scenarios.runtime.active_output_test import PausedOutput


def authored(batches: list[dict[str, Any]]) -> type:
    """An event socket class that answers its one follow with `batches`, then
    ends."""

    class AuthoredSocket:
        def __init__(self, _app: object) -> None:
            self.pending = list(batches)

        def __enter__(self) -> Self:
            return self

        def __exit__(self, *_: object) -> None:
            pass

        def follow_session(self, _key: str, _session: str) -> None:
            pass

        def next_batch(self, _key: str) -> dict[str, Any] | None:
            return self.pending.pop(0) if self.pending else None

    return AuthoredSocket


def collect(prefix: str) -> PausedOutput:
    app = Mock()
    app.session.return_value = "session"
    socket = authored(
        [
            {"events": [event]}
            for event in [
                {"type": "reset"},
                {"type": "text", "data": {"text": prefix}},
            ]
        ]
    )
    with patch.object(active_output_test, "EventSocket", socket):
        return PausedOutput(app, cast("Any", SimpleNamespace()), ["expected"])


def test_rejects_replaced_prefix_of_the_same_length() -> None:
    with pytest.raises(AssertionError, match="streamed prefix differs"):
        collect("replaced")


def test_rejects_eof_without_turn_completed() -> None:
    with pytest.raises(AssertionError, match="stream ended before turn_completed"):
        collect("expected").finish()
