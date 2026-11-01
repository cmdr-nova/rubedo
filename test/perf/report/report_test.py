"""Catch publication injection and secret writes outside the daemon's E2E path."""

import json
from pathlib import Path
import tempfile
import unittest

from render import page, page_data, table, write_file


class ReportTest(unittest.TestCase):
    def test_chart_json_cannot_close_its_script_element(self):
        attack = "</script><script>alert(1)</script>"
        output = page(attack, table(("name",), [(attack,)]), own={"commit": attack})
        self.assertNotIn(attack, output)
        payload = output.split('id="run">', 1)[1].split("</script>", 1)[0]
        self.assertEqual(json.loads(payload), {"commit": attack})
        self.assertIn("&lt;/script&gt;", output)

    def test_secret_shaped_content_is_rejected_before_file_creation(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "index.html"
            with self.assertRaisesRegex(ValueError, "secret scan rejected"):
                write_file(path, "sk-proj-" + "x" * 30)
            self.assertFalse(path.exists())

    def test_rejected_write_leaves_existing_page_unchanged(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "index.html"
            write_file(path, "existing page")
            with self.assertRaisesRegex(ValueError, "secret scan rejected"):
                write_file(path, b"sk-or-v1-" + b"x" * 30)
            self.assertEqual(path.read_text(), "existing page")

    def test_sparse_checkpoints_and_turns_without_peaks_render(self):
        # The harness samples some turns only; CI broke on a missing peak field.
        scenario = {
            "runs": 5,
            "wall_ms": {"median": 1000},
            "memory": {"retained_tree_uss": {"median": 2}},
            "wire": {},
            "requests": [{"sent": 10, "received": 5}],
            "observations": [
                {
                    "checkpoints": [
                        {"label": "empty", "count": 0, "tree_uss": 100},
                        {"label": "turn", "count": 3, "tree_uss": 130},
                    ],
                    "turns": [{"turn": 1}, {"turn": 3, "peak_tree_uss": 9}],
                }
            ],
        }
        result = {
            "commit": "a" * 40,
            "base_commit": None,
            "ref": "main",
            "event": "push",
            "verdict": "pass",
            "gated": {},
            "scenarios": {"long": scenario},
        }
        drawn = page_data(result)["scenarios"]["long"]
        self.assertEqual([c["memory"] for c in drawn["checkpoints"]], [100, 130])
        self.assertEqual(drawn["peaks"], {"3": 9})


if __name__ == "__main__":
    unittest.main()
