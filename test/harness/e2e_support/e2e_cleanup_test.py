"""A fixture releases every resource it owns after one release fails."""

import sys
from pathlib import Path
from typing import Any, cast
from unittest.mock import Mock

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "e2e"))
import harness


def test_a_failed_peer_release_still_releases_the_rest() -> None:
    daemon, peer, other_peer, provider = Mock(), Mock(), Mock(), Mock()
    peer.discard.side_effect = OSError("cannot stop peer")
    app = harness.Albedo(cast("Any", provider), daemon=cast("Any", daemon))
    app._owns_daemon = app._owns_provider = True
    app.peers = [peer, other_peer]

    with pytest.raises(OSError, match="cannot stop peer"):
        app.__exit__(None, None, None)

    other_peer.discard.assert_called_once_with()
    daemon.discard.assert_called_once_with()
    provider.release.assert_called_once_with()
