"""Catch publication injection and secret writes outside the daemon's E2E path."""

import json
from pathlib import Path
import tempfile
import unittest

from render import page, table, write_file


class ReportTest(unittest.TestCase):
    def test_chart_json_cannot_close_its_script_element(self):
        attack = "</script><script>alert(1)</script>"
        output = page(
            attack, table(("name",), [(attack,)]), chart_data={"chart": attack}
        )
        self.assertNotIn(attack, output)
        payload = output.split('id="trends">', 1)[1].split("</script>", 1)[0]
        self.assertEqual(json.loads(payload), {"chart": attack})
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


if __name__ == "__main__":
    unittest.main()
