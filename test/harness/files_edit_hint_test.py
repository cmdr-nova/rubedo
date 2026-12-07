"""Compare numbered reads and hinted edits with a whole-file model."""

import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / "python"), str(ROOT / "test")]
from hypothesis import given, settings  # noqa: E402
from hypothesis import strategies as st  # noqa: E402

import hypothesis_profiles  # noqa: E402
from albedo_plugins import files  # noqa: E402

SEPARATORS = [
    "\n",
    "\r",
    "\r\n",
    "\v",
    "\f",
    "\x1c",
    "\x1d",
    "\x1e",
    "\x85",
    "\u2028",
    "\u2029",
]


class FileModelTests(unittest.TestCase):
    def setUp(self) -> None:
        self.path = Path(self.enterContext(tempfile.TemporaryDirectory())) / "note"
        self.files = files.Files()

    @given(
        st.lists(
            st.sampled_from(
                [s.encode() for s in SEPARATORS]
                + [b"x", "尾".encode(), b"\xff", b"\xe2\x82"]
            ),
            max_size=40,
        ),
        st.integers(1, 12),
    )
    @settings(max_examples=hypothesis_profiles.cases(100))
    def test_read_matches_whole_file_decoding(
        self, pieces: list[bytes], chunk: int
    ) -> None:
        data = b"".join(pieces)
        self.path.write_bytes(data)
        with patch.object(files, "READ_CHUNK_BYTES", chunk):
            actual = self.files.read(self.path)
        lines = data.decode(errors="replace").splitlines()
        if lines:
            self.assertEqual(
                actual, "\n".join(f"{i:>6} | {line}" for i, line in enumerate(lines, 1))
            )
        else:
            self.assertNotIn(" | ", actual)

    def test_unicode_separator_hint_from_read_selects_last_match(self) -> None:
        self.path.write_text("ax\u2028bx\u2029cx")
        self.files.edit(self.path, "x", "y", line_hint=3)
        self.assertEqual(self.path.read_text(), "ax\u2028bx\u2029cy")

    @given(
        st.lists(st.sampled_from(SEPARATORS), min_size=1, max_size=8),
        st.sampled_from(SEPARATORS),
        st.booleans(),
        st.data(),
    )
    @settings(max_examples=hypothesis_profiles.cases(60))
    def test_hint_selects_only_the_occurrence_containing_its_line(
        self, gaps: list[str], inner: str, multiline: bool, data: st.DataObject
    ) -> None:
        needle = "x" + inner + "y" if multiline else "x"
        parts = [needle + gap for gap in gaps] + [needle]
        selected = data.draw(st.integers(0, len(gaps)))
        height = 2 if multiline else 1
        hint = selected * height + data.draw(st.integers(1, height))
        original = "".join(parts).encode()
        self.path.write_bytes(original)
        with self.assertRaises(ValueError):
            self.files.edit(self.path, needle, "changed")
        self.assertEqual(self.path.read_bytes(), original)
        self.files.edit(self.path, needle, "changed", line_hint=hint)
        parts[selected] = parts[selected].replace(needle, "changed", 1)
        self.assertEqual(self.path.read_bytes(), "".join(parts).encode())

    def test_batch_edits_commit_together(self) -> None:
        self.path.write_text("alpha")
        self.files.edit(self.path, [("alpha", "beta"), ("beta", "gamma")])
        self.assertEqual(self.path.read_text(), "gamma")
        with self.assertRaises(ValueError):
            self.files.edit(self.path, [("gamma", "delta"), ("missing", "x")])
        self.assertEqual(self.path.read_text(), "gamma")

    def test_read_validates_ranges_before_opening(self) -> None:
        for options in (
            {"start_line": 0},
            {"start_line": 2, "end_line": 1},
            {"limit": 0},
            {"max_chars": 0},
            {"max_chars": 200001},
        ):
            with self.subTest(options=options), self.assertRaises(ValueError):
                self.files.read(self.path, **options)
        with self.assertRaises(FileNotFoundError):
            self.files.read(self.path)
        with self.assertRaises(IsADirectoryError):
            self.files.read(self.path.parent)
