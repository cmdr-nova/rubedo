"""File snapshots in a cell's trace (`albedo_trace.Trace.finish`).

ACP editors show a change from the trace's whole-file snapshots. A file whose
before or after is binary, not UTF-8, or over 128 KiB is reported
`unavailable` with a reason; a *new* file that cannot be snapshotted earns
no entry at all, like an unchanged file, since claiming its undumped lines as
a change would bury the edits around it. Every other change is a diff, and the changes
carry `old_text` and `new_text` in write order until the next pair would pass
the 256 KiB snapshot budget; from there on no change carries snapshots, so a
reader never sees a later file's snapshot without an earlier one's.

The defects are a snapshot past the budget, a later small file filling the
gap after a large one was skipped, a binary or oversized file read as text,
and an unchanged file reported. The end-to-end cases wrote files around these
limits through a real kernel.
"""

import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))
sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from hypothesis import given, settings
from hypothesis import strategies as st

import albedo_trace
import hypothesis_profiles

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

    def omitted(self) -> bool:
        if self.before is None and not readable(self.after):
            return True
        return self.before == self.after and readable(self.before)

    def unavailable(self) -> bool:
        return not (readable(self.before) and readable(self.after))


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


type ChangeRecord = tuple[str, str, tuple[str | None, str] | None]


def _apply_file_writes(
    root_path: Path, files: list[File]
) -> tuple[list[str], list[dict[str, object]]]:
    # A checkout, so writes under the temporary directory are edits.
    (root_path / ".git").mkdir()
    trace = albedo_trace.Trace(snapshots=True)
    paths: list[str] = []
    for index, file in enumerate(files):
        path_obj = root_path / f"f{index}"
        path = str(path_obj)
        paths.append(path)
        if file.before is not None:
            path_obj.write_bytes(file.before)
        trace.writing(path)
        if file.after is None:
            path_obj.unlink(missing_ok=True)
        else:
            path_obj.write_bytes(file.after)
    changes = trace.finish()["changes"]
    assert isinstance(changes, list)
    return paths, changes


def _expected_changes(paths: list[str], files: list[File]) -> list[ChangeRecord]:
    expected: list[ChangeRecord] = []
    spent = False
    used = 0
    for path, file in zip(paths, files, strict=True):
        if file.omitted():
            continue
        if file.unavailable():
            expected.append((path, "unavailable", None))
            continue
        old = None if file.before is None else file.before.decode()
        new = "" if file.after is None else file.after.decode()
        size = len((old or "").encode()) + len(new.encode())
        snapshot: tuple[str | None, str] | None = None
        if not spent and used + size <= BUDGET:
            snapshot = (old, new)
            used += size
        else:
            spent = True
        expected.append((path, "diff", snapshot))
    return expected


def _actual_changes(changes: list[dict[str, object]]) -> list[ChangeRecord]:
    actual: list[ChangeRecord] = []
    for change in changes:
        path = str(change["path"])
        kind = str(change["kind"])
        if kind == "unavailable":
            assert change["reason"]
            actual.append((path, "unavailable", None))
            continue
        assert ("old_text" in change) == ("new_text" in change)
        snapshot: tuple[str | None, str] | None = None
        if "new_text" in change:
            old_text = change["old_text"]
            new_text = change["new_text"]
            assert old_text is None or isinstance(old_text, str)
            assert isinstance(new_text, str)
            snapshot = (old_text, new_text)
        actual.append((path, kind, snapshot))
    return actual


@settings(max_examples=hypothesis_profiles.cases(60))
@given(st.lists(st.builds(File, CONTENT, CONTENT), min_size=2, max_size=5))
def test_snapshots_follow_write_order_within_the_budget(files: list[File]) -> None:
    with tempfile.TemporaryDirectory() as root:
        paths, changes = _apply_file_writes(Path(root), files)
    assert _actual_changes(changes) == _expected_changes(paths, files)
