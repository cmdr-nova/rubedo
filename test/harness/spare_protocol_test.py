"""Retiring an unadopted spare must not log an invalid-adoption traceback.

The daemon discards unused spares by closing their private adoption channel.
E2E teardown does not expose the launcher's inherited stderr or exit status.

A spare also preloads the modules default sessions declare. It must accept the
same spellings session loading accepts, bare or qualified in any order, or no
spare ever starts.
"""

import json
import os
import socket
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

PYTHON = Path(__file__).resolve().parents[2] / "python"

# Preload one bare and one qualified plugin name and report which of their
# modules were loaded before and after.
PRELOAD_PROBE = """
import json
import sys

sys.path.insert(0, sys.argv[1])
import albedo_spare

loaded = ["albedo_plugins.checklist", "albedo_plugins.memory"]
before = [name for name in loaded if name in sys.modules]
albedo_spare.preimport(["checklist", "albedo_plugins.memory"])
after = [name for name in loaded if name in sys.modules]
print(json.dumps({"before": before, "after": after, "loaded": loaded}))
"""


class SpareProtocolTest(unittest.TestCase):
    def test_unused_spare_exits_cleanly_on_eof(self) -> None:
        result = subprocess.run(
            [sys.executable, str(PYTHON / "albedo_spare.py")],
            input=b"",
            capture_output=True,
            timeout=30,
        )
        self.assertIn("ready", json.loads(result.stdout))
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.assertEqual(result.stderr, b"")

    def test_spare_preloads_bare_and_qualified_module_names(self) -> None:
        for modules in (
            ["albedo_plugins.checklist", "checklist"],
            ["checklist", "albedo_plugins.checklist"],
        ):
            with self.subTest(modules=modules):
                result = subprocess.run(
                    [
                        sys.executable,
                        str(PYTHON / "albedo_spare.py"),
                        "",
                        json.dumps(modules),
                    ],
                    input=b"",
                    capture_output=True,
                    timeout=30,
                )
                self.assertEqual(result.returncode, 0, result.stderr.decode())
                self.assertIn("ready", json.loads(result.stdout))

    def test_preimport_loads_bare_and_qualified_module_names(self) -> None:
        with tempfile.TemporaryDirectory() as workspace:
            result = subprocess.run(
                [sys.executable, "-I", "-c", PRELOAD_PROBE, str(PYTHON)],
                cwd=workspace,
                capture_output=True,
                text=True,
                timeout=30,
            )
        self.assertEqual(result.returncode, 0, result.stderr)
        report = json.loads(result.stdout)
        self.assertEqual(report["before"], [])
        self.assertEqual(report["after"], report["loaded"])

    def test_partial_adoption_is_still_an_error(self) -> None:
        result = subprocess.run(
            [sys.executable, str(PYTHON / "albedo_spare.py")],
            input=b"{",
            capture_output=True,
            timeout=30,
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"invalid spare adoption frame", result.stderr)

    @unittest.skipUnless(hasattr(os, "fork"), "requires fork")
    def test_unused_forked_spare_exits_cleanly_on_eof(self) -> None:
        with tempfile.TemporaryDirectory(prefix="spare-") as directory:
            path = str(Path(directory) / "zygote.sock")
            with subprocess.Popen(
                [sys.executable, str(PYTHON / "albedo_zygote.py"), path],
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            ) as zygote:
                try:
                    assert zygote.stdout is not None
                    self.assertIn("ready", json.loads(zygote.stdout.readline()))
                    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as channel:
                        channel.settimeout(30)
                        channel.connect(path)
                        with channel.makefile("rb") as reader:
                            self.assertIn("ready", json.loads(reader.readline()))
                            channel.shutdown(socket.SHUT_WR)
                            self.assertEqual(reader.read(), b"")
                    _, errors = zygote.communicate(timeout=30)
                    self.assertEqual(zygote.returncode, 0, errors.decode())
                    self.assertEqual(errors, b"")
                finally:
                    zygote.kill()
