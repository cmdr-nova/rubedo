"""`record` reads a port, not anything `int` accepts.

The docstring says the answer is "the port and token of this home's daemon,
or why there are none". `daemon.json` is JSON, whose booleans are not
numbers, but `isinstance(True, int)` holds, so `{"port": true}` was accepted
as port `True` and handed to `http.client` as a host. e2e always writes a
real port, so the boolean slipped through.
"""

from __future__ import annotations

import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))

from albedo_transfer_relay import record  # noqa: E402


class RecordTest(unittest.TestCase):
    def write(self, value: object) -> str:
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        home = scratch.name
        Path(home, "daemon.json").write_text(json.dumps(value))
        return home

    def test_a_saved_daemon_record_answers_its_port_and_token(self) -> None:
        self.assertEqual(record(self.write({"port": 4123, "token": "t"})), (4123, "t"))

    def test_a_boolean_port_names_no_daemon(self) -> None:
        home = self.write({"port": True, "token": "t"})
        self.assertEqual(
            record(home),
            f"{Path(home) / 'daemon.json'} names no daemon port and token",
        )

    def test_missing_fields_name_no_daemon(self) -> None:
        self.assertIn(
            "names no daemon port and token", record(self.write({"port": 4123}))
        )
        self.assertIn(
            "names no daemon port and token", record(self.write({"token": "t"}))
        )


if __name__ == "__main__":
    unittest.main()
