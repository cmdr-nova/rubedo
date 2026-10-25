"""Bridge startup reports a dead kernel at once, with its status and log.

E2E only sees a remote session degrade to ssh command mode; it cannot tell a
kernel that died from one the bridge gave up on, which is the bug that made a
slow but live remote host fail at a fixed 10 s.
"""

import contextlib
import io
import tempfile
import time
import unittest
from pathlib import Path

import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "priv" / "python"))
import albedo_bridge  # noqa: E402


class BridgeStartupTest(unittest.TestCase):
    def test_kernel_exits_before_binding_fails_with_its_reason(self):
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
                with contextlib.redirect_stderr(error):
                    with self.assertRaises(SystemExit) as raised:
                        albedo_bridge.start(str(run_dir), "[]", "token")
            finally:
                albedo_bridge.KERNEL, albedo_bridge.START_TIMEOUT = (
                    old_kernel,
                    old_timeout,
                )
            self.assertEqual(raised.exception.code, albedo_bridge.GONE)
            self.assertLess(time.monotonic() - began, 2.0)
            self.assertIn("status 17", error.getvalue())


if __name__ == "__main__":
    unittest.main()
