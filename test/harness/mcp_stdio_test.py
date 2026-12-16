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
from pathlib import Path

import pytest

import albedo_proc

ROOT = Path(__file__).resolve().parents[2]
PYTHON = ROOT / "python"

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


def test_a_deaf_server_and_its_children_end_after_eof() -> None:
    with contextlib.ExitStack() as stack:
        members = run_deaf_server(stack)
    if members is None:
        pytest.skip("the process table is unreadable here")
    assert members == []


def run_deaf_server(stack: contextlib.ExitStack) -> list[int] | None:
    """The server's process group members left once the launcher exits."""
    launcher = subprocess.Popen(  # noqa: S603
        [sys.executable, "-c", LAUNCH, "", sys.executable, "-c", DEAF_SERVER],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        env={**os.environ, "PYTHONPATH": str(PYTHON)},
    )
    stack.callback(launcher.kill)
    assert launcher.stdin is not None and launcher.stdout is not None
    server, child = map(int, launcher.stdout.readline().split())
    stack.callback(kill_group, server)
    assert os.getpgid(server) == server
    assert os.getpgid(child) == server

    launcher.stdin.close()
    launcher.wait(timeout=20)

    deadline = time.monotonic() + 10
    while (members := albedo_proc.live_members(server)) and (
        time.monotonic() < deadline
    ):
        time.sleep(0.05)  # noqa: AL030 -- poll interval waiting for process group exit
    return members


def kill_group(pgid: int) -> None:
    with contextlib.suppress(ProcessLookupError, PermissionError):
        os.killpg(pgid, signal.SIGKILL)
