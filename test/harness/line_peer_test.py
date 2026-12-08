"""A contract peer that outlives its input must fail the run, not leak.

The contracts start their peers once per class and close them in cleanup, so
only a direct test of the shared helper can plant a peer that never exits.
"""

import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from contract.support import ROOT, LinePeer


def test_a_peer_that_does_not_exit_is_reaped_and_fails() -> None:
    peer = LinePeer(
        [sys.executable, "-c", "import time; time.sleep(60)"],
        ROOT,
        exit_seconds=0.2,
    )
    with pytest.raises(AssertionError):
        peer.close()
    assert peer._process.returncode is not None


def test_a_peer_that_exits_closes_quietly() -> None:
    peer = LinePeer(
        [sys.executable, "-c", "import sys; sys.stdin.read()"],
        ROOT,
        exit_seconds=10,
    )
    peer.close()
    assert peer._process.returncode == 0
