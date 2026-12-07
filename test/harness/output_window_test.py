"""What a capture keeps of a stream, and the pages a viewer reads from it.

A capture keeps the first RETAIN bytes and the last PREVIEW bytes of what was
written, and `read_window` cuts pages of it on characters so a reader that
continues from a page's end loses nothing. Defects here lose or garble a
job's output where a pipe read split a character, where a write crossed a
cap, or where a page boundary fell inside a character, and a reader past the
gap must be refused rather than shown other bytes. E2E sees one job's whole
output; these replay generated streams against the whole byte string they
wrote. The saved form read by Gleam is checked across languages by
saved_job_window_test.py.
"""

import sys
import tempfile
import tracemalloc
import unittest
from pathlib import Path
from typing import cast

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[1] / "python"))
sys.path.insert(0, str(HERE.parent))

from hypothesis import given, settings  # noqa: E402
from hypothesis import strategies as st  # noqa: E402

import albedo_capture  # noqa: E402
import albedo_state  # noqa: E402
import hypothesis_profiles  # noqa: E402
from albedo_capture import PREVIEW, RETAIN, Capture  # noqa: E402
from albedo_output import read_window  # noqa: E402

# One-, two-, three- and four-byte characters, and stray bytes no encoder
# writes, which a pipe can still carry.
ALPHABET = [b"a", b"\n", "é".encode(), "漢".encode(), "🙂".encode(), b"\xff", b"\x80"]
# Sizes at and around both caps, where writes change path.
SIZES = [0, 1, 2, 3, 5, 100, PREVIEW - 1, PREVIEW, PREVIEW + 1, RETAIN - 1, RETAIN]
# RETAIN + PREVIEW leaves no gap between the head and the tail at all.
SIZES += [RETAIN + 1, RETAIN + PREVIEW, RETAIN + PREVIEW + 1]


@st.composite
def pieces(draw: st.DrawFn, pad: float = 0.3) -> list[str | bytes]:
    """Writes to a capture: bytes as a pipe reads them, or text as a print.
    With chance `pad`, the stream ends on a total at a cap."""
    result: list[str | bytes] = []
    for _ in range(draw(st.integers(0, 5))):
        size = draw(st.sampled_from(SIZES))
        pattern = b"".join(draw(st.lists(st.sampled_from(ALPHABET), min_size=1)))
        chunk = (pattern * (size // len(pattern) + 1))[:size]
        if draw(st.booleans()):
            text = chunk.decode("utf-8", errors="ignore")
            # ASCII text past the caps takes the shortcut that never encodes
            # the middle of the string.
            result.append("x" * size if draw(st.booleans()) else text)
        else:
            result.append(chunk)
    # Often end on a total at a cap, where the head and the tail meet.
    target = (
        draw(
            st.sampled_from(
                [RETAIN, RETAIN + PREVIEW - 1, RETAIN + PREVIEW, RETAIN + PREVIEW + 1]
            )
        )
        if draw(st.floats(0, 1)) < pad
        else None
    )
    total = sum(len(p.encode() if isinstance(p, str) else p) for p in result)
    if target is not None and target > total:
        result.append(b"a" * (target - total))
    return result


def written(writes: list[str | bytes], kind: str = "job") -> tuple[Capture, bytes]:
    capture = Capture("job", kind)
    whole = bytearray()
    for piece in writes:
        if isinstance(piece, str):
            capture.write(piece)
            whole += piece.encode()
        else:
            capture.write_bytes(piece)
            whole += piece
    return capture, bytes(whole)


def is_continuation(byte: int) -> bool:
    return byte & 0xC0 == 0x80


def inside_a_character(data: bytes, at: int) -> bool:
    """Whether offset `at` falls strictly inside a valid UTF-8 character of
    `data`, where a page must not start or end. Stray bytes are characters of
    their own."""
    for back in range(1, 4):
        lead = at - back
        if lead < 0:
            return False
        byte = data[lead]
        if not is_continuation(byte):
            size = (
                4 if byte >= 0xF0 else 3 if byte >= 0xE0 else 2 if byte >= 0xC0 else 1
            )
            rest = data[lead + 1 : lead + size]
            return (
                size > back
                and len(rest) == size - 1
                and all(map(is_continuation, rest))
            )
    return False


class CaptureModelTest(unittest.TestCase):
    @settings(max_examples=hypothesis_profiles.cases(60))
    @given(pieces())
    def test_a_capture_keeps_the_head_and_the_true_tail_of_its_stream(
        self, writes: list[str | bytes]
    ) -> None:
        capture, whole = written(writes)
        self.assertEqual(capture.seen, len(whole))
        self.assertEqual(bytes(capture.data), whole[:RETAIN])
        for size in (0, 1, 16, PREVIEW, PREVIEW + 1):
            # At most PREVIEW bytes, whatever is asked for.
            kept = min(size, PREVIEW)
            self.assertEqual(capture.tail(size), whole[-kept:] if kept else b"")
        self.assertLessEqual(len(capture.data), RETAIN)

    def test_a_huge_ascii_print_is_not_encoded_whole(self) -> None:
        # A memory property: one print past both caps must not cost its size.
        capture = Capture("c")
        text = "z" * (64 * 1024 * 1024)
        tracemalloc.start()
        try:
            capture.write(text)
            _, peak = tracemalloc.get_traced_memory()
        finally:
            tracemalloc.stop()
        self.assertEqual(capture.seen, len(text))
        self.assertLess(peak, 4 * RETAIN)


class ReadWindowModelTest(unittest.TestCase):
    def setUp(self) -> None:
        self.spill_dir = albedo_capture.SPILL_DIR
        self.addCleanup(setattr, albedo_capture, "SPILL_DIR", self.spill_dir)

    @settings(max_examples=hypothesis_profiles.cases(120))
    @given(
        pieces(pad=0.6),
        st.booleans(),
        st.booleans(),
        st.sampled_from([4, 5, 7, 64, 4096, PREVIEW]),
        st.sampled_from(["start", "retain", "kept", "kept", "end", "none"]),
        st.sampled_from([-5, -3, -1, 0, 1, 3]),
    )
    def test_pages_from_any_offset_follow_the_stream_or_are_refused(
        self,
        writes: list[str | bytes],
        spills: bool,
        finished: bool,
        limit: int,
        anchor: str,
        nudge: int,
    ) -> None:
        with tempfile.TemporaryDirectory() as spill_dir:
            albedo_capture.SPILL_DIR = spill_dir if spills else None
            capture, whole = written(writes)
            seen = len(whole)
            kept = seen - len(capture.tail())
            # What the capture can still serve: the head, the tail, and with a
            # spill file the whole stream.
            readable_to = seen if capture.spill is not None else min(RETAIN, seen)
            offset: int | None = {
                "start": 0,
                "retain": RETAIN,
                "kept": kept,
                "end": seen,
                "none": None,
            }[anchor]
            if offset is not None:
                offset = max(0, offset + nudge)
            for _ in range(12):
                start = max(0, seen - limit) if offset is None else min(offset, seen)
                stop = min(start + limit, seen)
                lost = start < kept and stop > readable_to and readable_to < kept
                try:
                    begin, end, text = read_window(
                        capture, offset, limit, finished=finished
                    )
                except LookupError:
                    self.assertTrue(lost, (offset, limit, seen, kept))
                    return
                self.assertFalse(lost, (offset, limit, seen, kept))
                page = whole[begin:end]
                self.assertLessEqual(end - begin, limit)
                self.assertEqual(text, page.decode("utf-8", errors="replace"))
                if offset is None:
                    # The end of the output starts on a character, skipping
                    # at most the rest of one the page's start cut.
                    self.assertLessEqual(begin - start, 3)
                    self.assertFalse(inside_a_character(whole, begin))
                else:
                    self.assertEqual(begin, min(offset, seen))
                if finished and stop == seen:
                    # Nothing more is coming: the page reaches the end.
                    self.assertEqual(end, seen)
                else:
                    # A page never ends inside a character, and holds back at
                    # most the start of one.
                    self.assertFalse(inside_a_character(whole, end))
                self.assertGreaterEqual(end, stop - 3, (begin, end, stop))
                if end == begin or offset is None:
                    return
                offset = end

    def test_a_stream_that_fills_both_caps_exactly_has_no_gap(self) -> None:
        # The head ends where the tail begins: a page across that point reads
        # both, and is not refused as lost.
        albedo_capture.SPILL_DIR = None
        capture, whole = written([b"h" * RETAIN, b"t" * PREVIEW])
        self.assertEqual(
            read_window(capture, RETAIN - 2, 4, finished=False),
            (RETAIN - 2, RETAIN + 2, "hhtt"),
        )

    def test_a_page_that_cannot_hold_a_character_is_refused(self) -> None:
        capture, _ = written([b"abc"])
        for offset, limit in ((-1, 10), (0, 3), (0, PREVIEW + 1)):
            with self.assertRaises(ValueError):
                read_window(capture, offset, limit, finished=False)


class SnapshotBoundTest(unittest.TestCase):
    def test_an_oversized_value_costs_the_cap_not_its_size(self) -> None:
        namespace: dict[str, object] = {"big": list(range(4_000_000)), "small": [1]}
        target = Path(self.enterContext(tempfile.TemporaryDirectory()))
        tracemalloc.start()
        try:
            state = albedo_state.save_state(str(target / "state"), namespace, {}, set())
            _, peak = tracemalloc.get_traced_memory()
        finally:
            tracemalloc.stop()
        skipped = cast("list[dict[str, str]]", state["skipped"])
        self.assertEqual(state["saved"], ["small"])
        self.assertEqual([item["name"] for item in skipped], ["big"])
        self.assertIn("per-variable cap", skipped[0]["reason"])
        self.assertLess(peak, 3 * albedo_state.STATE_MAX_VALUE)


if __name__ == "__main__":
    unittest.main()
