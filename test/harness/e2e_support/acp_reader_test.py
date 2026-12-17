"""A matching ACP notification must not hide an earlier stdout violation.

A scripted peer makes the invalid line and the valid notification available
before the predicate runs, independently of daemon or adapter scheduling.
"""

import os
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "e2e"))
from scenario_support.acp_support import AcpClient


def test_wait_for_rejects_malformed_stdout_before_matching_notification(
    tmp_path: Path,
) -> None:
    executable = tmp_path / "peer"
    executable.write_text(
        f"#!{sys.executable}\n"
        "print('diagnostic on stdout')\n"
        """print('{"jsonrpc":"2.0","method":"session/update","params":{}}')\n"""
    )
    executable.chmod(0o700)
    client = AcpClient(dict(os.environ, ALBEDO_TEST_CLI=str(executable)))
    try:
        assert client.wait_exit() == 0
        client.kill()  # Drain the stdout reader before inspecting its messages.
        assert len(client.notifications("session/update")) == 1
        with pytest.raises(AssertionError, match="diagnostic on stdout"):
            client.wait_for(client.notifications)
    finally:
        client.kill()
