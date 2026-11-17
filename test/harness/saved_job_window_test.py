"""A released kernel's saved job output pages the same from disk as from a kernel.

The run routes answer from the saved job book while no kernel is attached
(robot-docs/kernel.md). Their Gleam paging must cut exactly where the kernel's
read_window cuts: a viewer switching between the two may neither lose nor
repeat a byte. E2E reads one job; this pages every boundary through both.
"""

import json
from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))
import albedo_capture  # noqa: E402
from albedo_capture import PREVIEW, RETAIN, Capture  # noqa: E402
from albedo_output import JobOutput, read_window  # noqa: E402

EBIN = ROOT / "apps/albedo/build/dev/erlang/albedo/ebin"


class Ended(JobOutput):
    def __init__(self, capture: Capture) -> None:
        self.capture, self.duration, self.exit_code, self._read = capture, 1.0, 0, False


def erlang_windows(cases: list[dict]) -> list[object]:
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as file:
        json.dump(cases, file)
    script = (
        f'{{ok, B}} = file:read_file("{file.name}"), '
        "Opt = fun(null) -> none; (V) -> {some, V} end, "
        "Out = [case 'albedo@harness@kernel@job_window':read("
        'Opt(maps:get(<<"spill">>, C)), maps:get(<<"spilled">>, C), maps:get(<<"seen">>, C), '
        'Opt(case maps:get(<<"tail">>, C) of null -> null; T -> base64:decode(T) end), '
        'Opt(maps:get(<<"offset">>, C)), maps:get(<<"limit">>, C)) of '
        '{ok, {S, E, Text}} -> [S, E, Text]; {error, _} -> <<"lost">> end '
        "|| C <- json:decode(B)], "
        "io:put_chars(json:encode(Out)), halt()."
    )
    result = subprocess.run(
        ["erl", "-noshell", "-pa", *map(str, EBIN.parent.parent.glob("*/ebin"))]
        + ["-eval", script],
        capture_output=True,
        text=True,
        check=True,
    )
    os.unlink(file.name)
    return json.loads(result.stdout)


def outcome(read, capture: Capture) -> object:
    try:
        return read(Ended(capture))
    except ValueError as error:
        return str(error)


class SavedJobWindowTest(unittest.TestCase):
    def setUp(self):
        if (
            shutil.which("erl") is None
            or not (EBIN / "albedo@harness@kernel@job_window.beam").exists()
        ):
            self.skipTest("needs erl and a built daemon")
        self.spills = tempfile.mkdtemp(prefix="saved-window-")
        self.addCleanup(shutil.rmtree, self.spills)
        previous = albedo_capture.SPILL_DIR
        albedo_capture.SPILL_DIR = self.spills
        self.addCleanup(setattr, albedo_capture, "SPILL_DIR", previous)

    def revived(
        self, data: bytes, spills: bool = True
    ) -> tuple[Capture, Capture, dict]:
        albedo_capture.SPILL_DIR = self.spills if spills else None
        capture = Capture("job-" + str(len(data)), "job")
        capture.write_bytes(data)
        capture.end_spill()
        albedo_capture.SPILL_DIR = self.spills
        saved = capture.persist()
        assert saved is not None
        return capture, Capture.revive(saved), saved

    def compare(self, data: bytes, spills: bool = True) -> None:
        live, revived, saved = self.revived(data, spills)
        seen = live.seen
        requests = []
        for offset in [
            None,
            0,
            1,
            2,
            3,
            5,
            RETAIN - 1,
            RETAIN + 2,
            seen - 7,
            seen - 1,
            seen,
            seen + 9,
        ]:
            if offset is not None and offset < 0:
                continue
            for limit in (4, 5, 7, 1000, PREVIEW):
                requests.append((offset, limit))
        expected = []
        for offset, limit in requests:
            try:
                start, end, text = read_window(revived, offset, limit, True)
                expected.append([start, end, text])
                # A capture that never left memory pages the same where it kept the bytes.
                try:
                    self.assertEqual(
                        read_window(live, offset, limit, True), (start, end, text)
                    )
                except LookupError:
                    pass
            except LookupError:
                expected.append("lost")
        tail = saved["tail"]
        cases = [
            {
                "spill": saved["spill"],
                "spilled": saved["spilled"],
                "seen": saved["seen"],
                "tail": None
                if tail is None
                else __import__("base64").b64encode(tail).decode(),
                "offset": offset,
                "limit": limit,
            }
            for offset, limit in requests
        ]
        self.assertEqual(erlang_windows(cases), expected)
        for n in (1, 3, 100):
            for read in (
                lambda job: job.tail(n),
                lambda job: job.tail(lines=n),
                lambda job: job.head(n),
                lambda job: job.head(lines=n),
            ):
                self.assertEqual(outcome(read, revived), outcome(read, live))

    def test_text_with_multibyte_characters(self):
        self.compare(("héllo wörld — ✓ 漢字 🙂\n" * 40).encode())

    def test_output_that_spilled_past_retention(self):
        self.compare(("é" * (RETAIN // 2 + 3 * PREVIEW) + "漢\n").encode())

    def test_output_whose_middle_was_lost(self):
        # Without a spill file only the first RETAIN bytes and the tail survive.
        self.compare(b"x" * RETAIN + "漢".encode() * (PREVIEW // 2), spills=False)

    def test_invalid_utf8_is_replaced_the_same_way(self):
        self.compare(
            b"ok \xff\xfe a\xe0\x80b \xed\xa0\x80 c\xf0\x90\x80d \xf4\x90 e\xc0\xafz\xe6\xbc"
        )

    def test_empty_output(self):
        self.compare(b"")


if __name__ == "__main__":
    unittest.main()
