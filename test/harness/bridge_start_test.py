"""Bridge startup reports a dead kernel at once, with its status and log.

E2E only sees a remote session degrade to ssh command mode; it cannot tell a
kernel that died from one the bridge gave up on, which is the bug that made a
slow but live remote host fail at a fixed 10 s. Nor can it order a kernel's
exit before the bridge hands it the token, which once crashed the bridge with
a broken pipe instead of the kernel's reason.
"""

import contextlib
import io
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any
from unittest import mock

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
import albedo_bridge


def start_dying_kernel() -> None:
    with tempfile.TemporaryDirectory() as directory:
        kernel = Path(directory) / "kernel.py"
        kernel.write_text("raise SystemExit(17)\n")
        run_dir = Path(directory) / "run"
        old_kernel, old_timeout = albedo_bridge.KERNEL, albedo_bridge.START_TIMEOUT
        albedo_bridge.KERNEL = str(kernel)
        albedo_bridge.START_TIMEOUT = 120.0
        error = io.StringIO()
        began = time.monotonic()
        try:
            with (
                contextlib.redirect_stderr(error),
                pytest.raises(SystemExit) as raised,
            ):
                albedo_bridge.start(str(run_dir), "[]", "token")
        finally:
            albedo_bridge.KERNEL, albedo_bridge.START_TIMEOUT = (
                old_kernel,
                old_timeout,
            )
        assert raised.value.code == albedo_bridge.GONE
        assert time.monotonic() - began < 2.0
        assert "status 17" in error.getvalue()


def test_kernel_exits_before_binding_fails_with_its_reason() -> None:
    start_dying_kernel()


def test_kernel_gone_before_its_token_fails_with_its_reason() -> None:
    popen = subprocess.Popen

    def exited(*args: Any, **kwargs: Any) -> subprocess.Popen[Any]:
        kernel = popen(*args, **kwargs)
        kernel.wait()
        return kernel

    with mock.patch.object(albedo_bridge.subprocess, "Popen", exited):
        start_dying_kernel()
