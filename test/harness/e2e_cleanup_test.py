"""The runner must finish independent fixture cleanup after a peer fails."""

import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from typing import Any, cast
from unittest.mock import Mock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "e2e"))
import harness
import run


class CleanupTests(unittest.TestCase):
    def test_runner_reports_peer_failure_after_releasing_remaining_resources(
        self,
    ) -> None:
        fixture = Mock()
        peer = Mock()
        peer.discard.side_effect = OSError("cannot stop peer")
        other_peer = Mock()
        provider = Mock()

        class PassingTest(unittest.TestCase):
            def runTest(self) -> None:
                harness._current.fixtures.append(fixture)
                harness._current.peers.extend((peer, other_peer))
                harness._current.providers.append(provider)

        with tempfile.TemporaryDirectory() as directory:
            daemon = cast("Any", SimpleNamespace(home=Path(directory), concurrent=True))
            _, result, _ = run.execute(PassingTest(), daemon)

        self.assertFalse(result.wasSuccessful())
        self.assertIn("cannot stop peer", result.errors[0][1])
        fixture.cleanup.assert_called_once_with()
        other_peer.discard.assert_called_once_with()
        provider.release.assert_called_once_with()
