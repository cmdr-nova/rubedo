"""Launch contract for python/albedo_photon.py under SSL_CERT_FILE variants.

Defects: crashing with KeyError when SSL_CERT_FILE is unset, exporting an empty
GRPC_DEFAULT_SSL_ROOTS_FILE_PATH when SSL_CERT_FILE is empty, or failing to
propagate a non-empty SSL_CERT_FILE into the exec'd albedo-photon process.
"""

from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
LAUNCHER = ROOT / "python" / "albedo_photon.py"


class PhotonLauncherTest(unittest.TestCase):
    def run_launcher(self, cert_file: str | None) -> str | None:
        """The gRPC roots path the launched helper sees, or None when unset."""
        with tempfile.TemporaryDirectory() as temporary:
            bin_dir = Path(temporary)
            stub = bin_dir / "albedo-photon"
            stub.write_text(
                f"#!{sys.executable}\n"
                "import json, os\n"
                "print(json.dumps(os.environ.get('GRPC_DEFAULT_SSL_ROOTS_FILE_PATH')))\n"
            )
            stub.chmod(0o755)
            env = {
                k: v
                for k, v in os.environ.items()
                if k not in ("SSL_CERT_FILE", "GRPC_DEFAULT_SSL_ROOTS_FILE_PATH")
            }
            env["PATH"] = os.pathsep.join([str(bin_dir), env.get("PATH", "")])
            if cert_file is not None:
                env["SSL_CERT_FILE"] = cert_file
            result = subprocess.run(
                [sys.executable, str(LAUNCHER)],
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)

    def test_ssl_cert_file_unset_does_not_crash_or_set_grpc_roots(self) -> None:
        self.assertIsNone(self.run_launcher(None))

    def test_ssl_cert_file_empty_does_not_set_grpc_roots(self) -> None:
        self.assertIsNone(self.run_launcher(""))

    def test_ssl_cert_file_set_populates_grpc_roots(self) -> None:
        ca_path = "/tmp/test-ca-bundle.pem"
        self.assertEqual(self.run_launcher(ca_path), ca_path)


if __name__ == "__main__":
    unittest.main()
