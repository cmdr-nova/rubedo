"""Explicitly selected E2E files must keep all their scenarios.

A daemon scenario cannot detect that the local gate omitted it.
"""

from pathlib import Path
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "e2e"))
import e2e_select  # noqa: E402


class E2ESelectionTests(unittest.TestCase):
    def test_changed_file_supersedes_its_smoke_method_at_any_budget(self):
        module = "daemon_test.py"
        smoke = next(name for name in e2e_select.SMOKE if name.startswith(module + ":"))
        for duration in (1, 120):
            with (
                self.subTest(duration=duration),
                patch.object(e2e_select, "durations", return_value={module: duration}),
            ):
                selected, _ = e2e_select.select(["e2e/daemon_test.py"])
                self.assertIn(module, selected)
                self.assertNotIn(smoke, selected)
