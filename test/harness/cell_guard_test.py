"""The truncate-before-read guard sees a writer bound by a with statement.

`compile_cell` refuses `open(path, 'w').write(open(path).read())` because the
truncate happens before the write's arguments evaluate, so the cell silently
appends an empty read. The same shape bound by a with statement —
`with open(path, 'w') as handle: handle.write(open(path).read())` — hit the
same failure but compiled, because the guard only matched the inline call
form (found by property testing against the guard's own message). e2e can
show the refusal only through a real kernel; these tests call the guard
through `compile_cell` directly.
"""

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))

from albedo_cells import compile_cell  # noqa: E402

GUIDANCE = (
    "open(path, 'w') truncates the file before evaluating .write(...) arguments; "
    "read the file into a variable first, or use files.edit(path, old, new)"
)

REFUSED = [
    "with open('a.txt', 'w') as handle:\n    handle.write(open('a.txt').read())\nNone",
    "with open('a.txt', 'w') as handle:\n    handle.writelines(open('a.txt'))\nNone",
    (
        "with open('a.txt', mode='w') as handle:\n"
        "    handle.write(open('a.txt').read().strip())\nNone"
    ),
    (
        "with open('a.txt', 'wb') as handle:\n"
        "    handle.write(open('a.txt', 'rb').read())\nNone"
    ),
    (
        "async with open('a.txt', 'w') as handle:\n"
        "    handle.write(open('a.txt').read())\nNone"
    ),
    (
        "with open('a.txt', 'w') as handle:\n"
        "    handle.write([line for line in open('a.txt')][0])\nNone"
    ),
    "handle = open('a.txt', 'w')\nhandle.write(open('a.txt').read())\nNone",
    "(handle := open('a.txt', 'w')).write(open('a.txt').read())\nNone",
    (
        "with open('a.txt') as reader:\n"
        "    with open('a.txt', 'w') as handle:\n"
        "        handle.write(reader.read())\nNone"
    ),
    (
        "reader = open('a.txt')\nhandle = open('a.txt', 'w')\n"
        "handle.write(reader.read())\nNone"
    ),
    (
        "with open('a.txt', 'w') as handle:\n"
        "    handle.write(open('a.txt', 'r').read())\nNone"
    ),
]

ALLOWED = [
    (
        "text = open('a.txt').read()\n"
        "with open('a.txt', 'w') as handle:\n    handle.write(text)\nNone"
    ),
    "with open('a.txt', 'w') as handle:\n    handle.write('fresh')\nNone",
    "with open('b.txt', 'w') as handle:\n    handle.write(open('a.txt').read())\nNone",
    "with open('a.txt', 'a') as handle:\n    handle.write(open('a.txt').read())\nNone",
    "with open('a.txt', 'w') as handle:\n    handle.write(handle.name)\nNone",
    # The handle is rebound inside the block, so the pattern is not provable.
    "with open('a.txt', 'w') as handle:\n    handle = 'text'\nNone",
    (
        "with open('a.txt', 'w') as handle:\n"
        "    with open('b.txt', 'w') as handle:\n"
        "        handle.write(open('a.txt').read())\nNone"
    ),
    # The reader is rebound to a different file before the write.
    (
        "reader = open('a.txt')\nreader = open('b.txt')\n"
        "handle = open('a.txt', 'w')\nhandle.write(reader.read())\nNone"
    ),
    # A reader whose bytes were taken before the write is a plain variable.
    (
        "reader = open('a.txt')\nfirst = reader.read()\n"
        "handle = open('a.txt', 'w')\nhandle.write(first)\nNone"
    ),
    "handle = open('a.txt', 'w')\nhandle.write('fresh')\nNone",
    # A reader of another file, and a writer of another file, never match.
    (
        "reader = open('b.txt')\nhandle = open('a.txt', 'w')\n"
        "handle.write(reader.read())\nNone"
    ),
]


class TruncateGuardTest(unittest.TestCase):
    def test_writers_bound_by_with_statements_are_refused(self) -> None:
        for source in REFUSED:
            with self.subTest(source=source):
                with self.assertRaises(SyntaxError) as raised:
                    compile_cell(source, "<albedo:guard>")
                self.assertEqual(GUIDANCE, raised.exception.msg)

    def test_safe_with_statements_still_compile(self) -> None:
        for source in ALLOWED:
            with self.subTest(source=source):
                compile_cell(source, "<albedo:guard>")

    def test_the_inline_form_is_still_refused(self) -> None:
        source = "open('a.txt', 'w').write(open('a.txt').read())\nNone"
        with self.assertRaises(SyntaxError) as raised:
            compile_cell(source, "<albedo:guard>")
        self.assertEqual(GUIDANCE, raised.exception.msg)
