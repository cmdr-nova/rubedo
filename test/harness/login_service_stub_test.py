"""The Go e2e login-manager stub signals only the service it started.

It records each service's pid and signals it on stop. A service that exited
on its own leaves that pid free, and the system may hand it to any process of
another suite running in the same gate, which a stop would then kill. The
stub must check the recorded start before it signals.
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
STUB = ROOT / "cli/test/e2e/login_service_stub.py"


class LoginServiceStubTests(unittest.TestCase):
    def test_a_stop_leaves_a_process_that_reused_the_services_pid(self) -> None:
        with tempfile.TemporaryDirectory() as home:
            # A live process that is not the service: the record's start
            # belongs to an earlier process with the same pid.
            other = subprocess.Popen(
                [sys.executable, "-c", "import time; time.sleep(30)"]
            )
            self.addCleanup(other.wait)
            self.addCleanup(other.kill)
            state = Path(home) / "proxy-service-stub.json"
            state.write_text(json.dumps({"pid": other.pid, "started": "1", "path": ""}))
            subprocess.run(
                [sys.executable, str(STUB), "--user", "stop", "albedo-proxy.service"],
                env=os.environ | {"ALBEDO_HOME": home},
                check=True,
                timeout=30,
            )
            self.assertIsNone(other.poll(), "the stub signalled another process")
            self.assertFalse(state.exists())


if __name__ == "__main__":
    unittest.main()
