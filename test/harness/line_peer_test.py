"""A contract peer that outlives its input must fail the run, not leak.

The contracts start their peers once per class and close them in cleanup, so
only a direct test of the shared helper can plant a peer that never exits.
"""

from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from contract.support import ROOT, LinePeer  # noqa: E402


class LinePeerTest(unittest.TestCase):
    def test_a_peer_that_does_not_exit_is_reaped_and_fails(self) -> None:
        peer = LinePeer(
            [sys.executable, "-c", "import time; time.sleep(60)"],
            ROOT,
            exit_seconds=0.2,
        )
        with self.assertRaises(AssertionError):
            peer.close()
        self.assertIsNotNone(peer._process.returncode)

    def test_a_peer_that_exits_closes_quietly(self) -> None:
        peer = LinePeer(
            [sys.executable, "-c", "import sys; sys.stdin.read()"],
            ROOT,
            exit_seconds=10,
        )
        peer.close()
        self.assertEqual(peer._process.returncode, 0)


if __name__ == "__main__":
    unittest.main()
