"""The MCP stdio launcher stops a server that will not stop by itself.

The daemon runs every configured stdio server under python/mcp_stdio.py and
closes the launcher's stdin to stop it. A server may ignore that EOF and
SIGTERM, and may have started children of its own. A defect that skips the
SIGKILL escalation, signals only the server's pid instead of its process
group, or leaves the launcher waiting forever leaves those processes running
after the daemon let go of the server. The launcher is a plain process, so it
is driven here directly, with a short grace period, instead of through a
daemon.
"""

import contextlib
import os
import signal
import subprocess
import sys
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PYTHON = ROOT / "python"
sys.path.insert(0, str(PYTHON))

import albedo_proc  # noqa: E402

# Ignores EOF and SIGTERM, starts a child in its own process group, and
# reports both pids before reading nothing more.
DEAF_SERVER = """
import os, signal, subprocess, sys, time
signal.signal(signal.SIGTERM, signal.SIG_IGN)
child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"])
print(os.getpid(), child.pid, flush=True)
sys.stdin.read()
time.sleep(120)
"""

LAUNCH = """
import sys
import mcp_stdio
mcp_stdio.GRACE = 0.2
mcp_stdio.main(sys.argv)
"""


class LauncherTests(unittest.TestCase):
    def test_a_deaf_server_and_its_children_end_after_eof(self) -> None:
        launcher = subprocess.Popen(
            [sys.executable, "-c", LAUNCH, "", sys.executable, "-c", DEAF_SERVER],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            env={**os.environ, "PYTHONPATH": str(PYTHON)},
        )
        self.addCleanup(launcher.kill)
        assert launcher.stdin is not None and launcher.stdout is not None
        server, child = map(int, launcher.stdout.readline().split())
        self.addCleanup(self.kill_group, server)
        self.assertEqual(os.getpgid(server), server)
        self.assertEqual(os.getpgid(child), server)

        launcher.stdin.close()
        launcher.wait(timeout=20)

        deadline = time.monotonic() + 10
        while (members := albedo_proc.live_members(server)) and (
            time.monotonic() < deadline
        ):
            time.sleep(0.05)
        if members is None:
            self.skipTest("the process table is unreadable here")
        self.assertEqual(members, [])

    @staticmethod
    def kill_group(pgid: int) -> None:
        with contextlib.suppress(ProcessLookupError, PermissionError):
            os.killpg(pgid, signal.SIGKILL)


if __name__ == "__main__":
    unittest.main()
