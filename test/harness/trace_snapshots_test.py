"""File snapshots in a cell's trace (`albedo_trace.Trace.finish`).

ACP editors show a change from the trace's whole-file snapshots. A file whose
before or after is binary, not UTF-8, or over 128 KiB is reported
`unavailable` with a reason. Every other change is a diff, and the changes
carry `old_text` and `new_text` in write order until the next pair would pass
the 256 KiB snapshot budget; from there on no change carries snapshots, so a
reader never sees a later file's snapshot without an earlier one's.

The defects are a snapshot past the budget, a later small file filling the
gap after a large one was skipped, a binary or oversized file read as text,
and an unchanged file reported. The end-to-end cases wrote files around these
limits through a real kernel.
"""

from __future__ import annotations

from dataclasses import dataclass
import os
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import hypothesis_profiles  # noqa: E402
from hypothesis import given, settings, strategies as st  # noqa: E402
import albedo_trace  # noqa: E402

LIMIT = 128 * 1024
BUDGET = 256 * 1024

# Sizes in UTF-8 bytes around the per-file limit and the budget.
SIZES = [7, 60_000, 100_000, LIMIT, LIMIT + 1]
TEXT = st.builds(
    lambda unit, size: (unit * (size // len(unit.encode()))).encode(),
    st.sampled_from(["a", "\u00e9", "\U0001f600"]),
    st.sampled_from(SIZES),
)
# Mostly text, so several files compete for the budget.
CONTENT = st.one_of(
    st.sampled_from([None, b"\x00binary", b"\xff\xfe"]),  # missing, binary, not UTF-8
    TEXT,
    TEXT,
    TEXT,
)


@dataclass(frozen=True)
class File:
    before: bytes | None
    after: bytes | None


def readable(content: bytes | None) -> bool:
    if content is None:
        return True
    if len(content) > LIMIT or b"\0" in content:
        return False
    try:
        content.decode("utf-8")
    except UnicodeDecodeError:
        return False
    return True


class TraceSnapshotsTest(unittest.TestCase):
    @settings(max_examples=hypothesis_profiles.cases(60))
    @given(st.lists(st.builds(File, CONTENT, CONTENT), min_size=2, max_size=5))
    def test_snapshots_follow_write_order_within_the_budget(self, files):
        with tempfile.TemporaryDirectory() as root:
            # A checkout, so writes under the temporary directory are edits.
            os.mkdir(os.path.join(root, ".git"))
            trace = albedo_trace.Trace(snapshots=True)
            paths = []
            for index, file in enumerate(files):
                path = os.path.join(root, f"f{index}")
                paths.append(path)
                if file.before is not None:
                    Path(path).write_bytes(file.before)
                trace.writing(path)
                if file.after is None:
                    if os.path.exists(path):
                        os.remove(path)
                else:
                    Path(path).write_bytes(file.after)
            changes = trace.finish()["changes"]
            assert isinstance(changes, list)

        expected = []
        spent = False
        used = 0
        for path, file in zip(paths, files):
            if not (readable(file.before) and readable(file.after)):
                expected.append((path, "unavailable", None))
                continue
            if file.before == file.after:
                continue
            old = None if file.before is None else file.before.decode()
            new = "" if file.after is None else file.after.decode()
            size = len((old or "").encode()) + len(new.encode())
            snapshot = None
            if not spent and used + size <= BUDGET:
                snapshot = (old, new)
                used += size
            else:
                spent = True
            expected.append((path, "diff", snapshot))

        actual = []
        for change in changes:
            if change["kind"] == "unavailable":
                self.assertTrue(change["reason"])
                actual.append((change["path"], "unavailable", None))
                continue
            self.assertEqual("old_text" in change, "new_text" in change)
            snapshot = (
                (change["old_text"], change["new_text"])
                if "new_text" in change
                else None
            )
            actual.append((change["path"], change["kind"], snapshot))
        self.assertEqual(actual, expected)


if __name__ == "__main__":
    unittest.main()
