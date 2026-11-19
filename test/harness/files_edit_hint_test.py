"""`edit(line_hint=)` takes the line numbers `read` printed.

`read` numbers its rows with the documented separator set (`\r\n` as one
boundary, lone `\r`, `\v`, `\f`, file/group/record separators, U+0085,
U+2028, U+2029), while the edit core counted lines by `\n` alone, so the
hint taken from read's own output was refused for a file separated any other
way. U+2028 arrives in real text (JavaScript JSON dumps escape with it), so
this is reachable without exotic editors. e2e writes `\n`-separated files,
which is why it never saw the mismatch.
"""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))

from albedo_plugins.files import _occurrences, _replace_one  # noqa: E402


class LineHintTest(unittest.TestCase):
    def test_lone_carriage_returns_number_like_read(self) -> None:
        content = "xfoo\rbarx\rqux"
        occurrences = _occurrences(content, "x")
        self.assertEqual(
            [(o.start_line, o.end_line) for o in occurrences],
            [(1, 1), (2, 2), (3, 3)],
        )
        # The hint read printed for the last occurrence replaces it.
        self.assertEqual(
            _replace_one(content, "x", "y", 3, "f.txt"),
            "xfoo\rbarx\rquy",
        )

    def test_u2028_separators_number_like_read(self) -> None:
        content = "ax bx cx"
        occurrences = _occurrences(content, "x")
        self.assertEqual(
            [
                (occurrence.start_line, occurrence.end_line)
                for occurrence in occurrences
            ],
            [(1, 1), (2, 2), (3, 3)],
        )
        self.assertEqual(
            _replace_one(content, "x", "y", 3, "f.txt"),
            "ax bx cy",
        )

    def test_newline_files_keep_their_numbers(self) -> None:
        content = "one\ntwo\nthree"
        occurrences = _occurrences(content, "t")
        self.assertEqual(
            [
                (occurrence.start_line, occurrence.end_line)
                for occurrence in occurrences
            ],
            [(2, 2), (3, 3)],
        )

    def test_a_needle_spanning_a_carriage_return_covers_both_lines(self) -> None:
        content = "aa\r\nbb"
        (occurrence,) = _occurrences(content, "a\r\nb")
        self.assertEqual((occurrence.start_line, occurrence.end_line), (1, 2))
        self.assertEqual(
            _replace_one(content, "a\r\nb", "y", 1, "f.txt"),
            "ayb",
        )


if __name__ == "__main__":
    unittest.main()
