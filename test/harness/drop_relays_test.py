"""A move test that drops its relays leaves every other relay running.

The gate runs move scenarios beside each other, and other gates may share the
machine. A drop that matched every relay ended another test's preflight
mid-call ("ssh was stopped by SIGTERM (status 143)"). Real relays need two
daemons, so this runs stand-ins whose command lines name a relay under two
loopback hosts' homes.
"""

import shutil
import signal
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "e2e"))
from _transfer_support import drop_relays  # noqa: E402


class DropRelaysTest(unittest.TestCase):
    def relay(self, home: Path) -> subprocess.Popen[bytes]:
        """A stand-in relay under `home`, started and ready."""
        script = home / ".albedo-remote" / "albedo_transfer_relay.py"
        script.parent.mkdir(parents=True)
        script.write_text("import sys, time\nprint(flush=True)\ntime.sleep(60)\n")
        process = subprocess.Popen(
            [sys.executable, str(script)], stdout=subprocess.PIPE
        )
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        assert process.stdout is not None
        process.stdout.readline()
        process.stdout.close()
        return process

    def test_only_the_named_host_s_relays_end(self) -> None:
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root)
        mine = self.relay(root / "mine" / "remote-home")
        # A prefix of another host's home must not match it either.
        other = self.relay(root / "mine" / "remote-home-2")

        drop_relays(root / "mine" / "remote-home")

        self.assertEqual(mine.wait(10), -signal.SIGTERM)
        self.assertIsNone(other.poll())


if __name__ == "__main__":
    unittest.main()
