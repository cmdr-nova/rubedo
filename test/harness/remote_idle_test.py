"""Idle SSH channels must close without ending jobs, calls, or remote objects."""

import asyncio
import pickle
import sys
import unittest
from pathlib import Path
from types import SimpleNamespace
from typing import cast
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "python"), str(ROOT / "test")]
from hypothesis import given, settings  # noqa: E402
from hypothesis import strategies as st  # noqa: E402

import hypothesis_profiles  # noqa: E402
from albedo_plugins import remote  # noqa: E402


class RemoteIdleTests(unittest.TestCase):
    @settings(max_examples=hypothesis_profiles.cases(100))
    @given(st.lists(st.booleans(), min_size=6, max_size=6), st.integers(1, 604800))
    def test_every_live_resource_restarts_the_idle_interval(
        self, held: list[bool], limit: int
    ) -> None:
        loop = asyncio.new_event_loop()
        try:
            with patch.object(remote, "loop", loop, create=True):
                connection = remote.RemoteConnection({"host": "fake"})
                connection._idle_seconds = limit
                connection._used_at = 0
                connection._calls = int(held[0])
                if held[1]:
                    connection._pending["call"] = loop.create_future()
                if held[2]:
                    connection._unsent["call"] = {}
                if held[3]:
                    connection._live["job"] = remote._live_job("job", "sleep", False)
                if held[4]:
                    connection._refs["handle"] = remote.RemoteRef(
                        connection, handle="handle"
                    )
                jobs = (
                    {
                        "job": cast(
                            "remote.FallbackJob",
                            SimpleNamespace(_connection=connection),
                        )
                    }
                    if held[5]
                    else {}
                )
                with patch.object(remote, "_fallback_jobs", jobs):
                    self.assertEqual(
                        connection._idle_delay(limit + 10), limit if any(held) else 0
                    )
                if any(held):
                    connection._calls = 0
                    connection._pending.clear()
                    connection._unsent.clear()
                    connection._live.clear()
                    connection._refs.clear()
                    self.assertEqual(connection._idle_delay(limit + 10), limit)
                    self.assertEqual(connection._idle_delay(limit * 2 + 10), 0)
        finally:
            loop.close()

    def test_an_idle_closed_connection_saves_only_its_target_and_reason(self) -> None:
        loop = asyncio.new_event_loop()
        try:
            with patch.object(remote, "loop", loop, create=True):
                connection = remote.RemoteConnection(
                    {"host": "fake", "remote_cwd": "/work"}
                )
                with self.assertRaises(TypeError):
                    pickle.dumps(connection)
                connection.closed = True
                connection.lost = (
                    "the connection to fake was closed after 60 minutes idle; "
                    "connect again with remote.connect()"
                )
                packed = pickle.dumps(connection)
                restored = pickle.loads(packed)
                self.assertLess(len(packed), 512)
                self.assertEqual(restored.target, connection.target)
                self.assertEqual(restored.lost, connection.lost)
                self.assertIsNone(restored._process)
                with self.assertRaisesRegex(
                    remote.RemoteError, "60 minutes idle.*connect again"
                ):
                    restored.run("echo", "do not run")
        finally:
            loop.close()
