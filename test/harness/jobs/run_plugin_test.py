"""Binary pipe boundaries and early reader closure are race-prone kernel behavior.

The daemon E2E suite cannot drive these reliably.
"""

import contextlib
import sys
from pathlib import Path
from typing import Any, Self

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))
from job_owner_support import Owner


class RunKernel:
    """A kernel with the run plugin, ready for cells."""

    def __enter__(self) -> Self:
        self.stack = contextlib.ExitStack()
        try:
            self.owner = Owner(["run"])
            self.stack.callback(self.owner.close)
            self.owner.wait_for(lambda f: f.get("type") == "ready")
            self.cells = 0
        except BaseException:
            self.stack.close()
            raise
        return self

    def __exit__(self, *_exc: object) -> None:
        self.stack.close()

    def cell(self, code: str) -> dict[str, Any]:
        self.cells += 1
        id = f"c{self.cells}"
        self.owner.send({"type": "execute", "id": id, "code": code})
        return self.owner.wait_for(
            lambda f: f.get("type") == "done" and f.get("id") == id
        )


def test_a_pipe_carries_bytes_exactly_and_past_the_retention_cap() -> None:
    with RunKernel() as case:
        done = case.cell(
            "import hashlib, sys\n"
            "blob = bytes(range(256)) * 20000\n"
            "writer = run(sys.executable, '-c', "
            "'import sys; sys.stdout.buffer.write(bytes(range(256)) * 20000)')\n"
            "reader = await writer.pipe(sys.executable, '-c', 'import hashlib, sys; "
            "print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())')\n"
            "reader.tail().strip() == hashlib.sha256(blob).hexdigest()"
        )
        assert done["value"] == "True"


def test_late_pipe_preserves_non_utf8_bytes() -> None:
    with RunKernel() as case:
        done = case.cell(
            "import sys\n"
            "writer = run(sys.executable, '-c', "
            "'import sys; sys.stdout.buffer.write(bytes([0, 255, 254, 10]))')\n"
            "await writer\n"
            "reader = await run(sys.executable, '-c', "
            "'import sys; print(list(sys.stdin.buffer.read()))', stdin=writer)\n"
            "reader.tail().strip()"
        )
        assert done["value"] == "'[0, 255, 254, 10]'"


def test_a_reader_that_stops_ends_the_writer() -> None:
    with RunKernel() as case:
        done = case.cell(
            "import asyncio\n"
            "writer = run('yes')\n"
            "reader = await writer.pipe('head', '-2')\n"
            "await asyncio.wait_for(asyncio.shield(writer.task), 5)\n"
            "(reader.tail(), writer.exit_code != 0)"
        )
        assert done["value"] == "('y\\ny\\n', True)"


def test_only_a_low_priority_job_yields_and_a_pipe_stage_keeps_its_priority() -> None:
    with RunKernel() as case:
        done = case.cell(
            "import os, sys\n"
            "probe = 'import os, sys; sys.stdin.read(); "
            "print(os.getpriority(os.PRIO_PROCESS, 0))'\n"
            "kernel = os.getpriority(os.PRIO_PROCESS, 0)\n"
            "low = await run(sys.executable, '-c', probe, stdin='').text()\n"
            "normal = await run(sys.executable, '-c', probe, stdin='', "
            "priority='normal').text()\n"
            "piped = await run(sys.executable, '-c', 'print()', priority='normal')"
            ".pipe(sys.executable, '-c', probe).text()\n"
            "try:\n"
            "    run(sys.executable, '-c', '', priority='high')\n"
            "    refused = False\n"
            "except ValueError:\n"
            "    refused = True\n"
            "(int(low) > kernel, int(normal) == kernel, int(piped) == kernel, refused)"
        )
        assert done["value"] == "(True, True, True, True)"


def test_a_pipe_stage_keeps_the_deadline_of_the_job_it_reads() -> None:
    with RunKernel() as case:
        done = case.cell(
            "reader = await run('true', timeout=1).pipe('sleep', '5')\n"
            "(reader.timed_out, reader.duration < 4)"
        )
        assert done["value"] == "(True, True)"


def test_a_finished_job_feeds_what_it_retained() -> None:
    with RunKernel() as case:
        done = case.cell(
            "out = await run('printf', 'x\\ny\\n')\n"
            "(await run('wc', '-l', stdin=out)).tail().strip()"
        )
        assert done["value"] == "'2'"
        done = case.cell(
            "import sys\n"
            "big = await run(sys.executable, '-c', 'print(\"x\" * 2000000)')\n"
            "run('wc', '-c', stdin=big)"
        )
        assert done["status"] == "error"
        assert "pipe replay limit" in done["output"]


def test_a_pipe_carries_stdout_only_while_the_job_keeps_stderr() -> None:
    with RunKernel() as case:
        done = case.cell(
            "import sys\n"
            "writer = run(sys.executable, '-c', "
            '\'import sys; print("out"); print("err", file=sys.stderr)\')\n'
            "reader = await writer.pipe(sys.executable, '-c', "
            "'import sys; sys.stdout.write(sys.stdin.read())')\n"
            "await writer\n"
            "(reader.tail(), 'err' in writer.tail(), 'out' in writer.tail())"
        )
        assert done["value"] == "('out\\n', True, True)"


def test_a_late_pipe_replays_stdout_only() -> None:
    with RunKernel() as case:
        done = case.cell(
            "import sys\n"
            "writer = run(sys.executable, '-c', "
            '\'import sys; print("out"); print("err", file=sys.stderr)\')\n'
            "await writer\n"
            "reader = await writer.pipe('cat')\n"
            "reader.tail()"
        )
        assert done["value"] == "'out\\n'"


def test_stderr_alone_is_captured_and_drained() -> None:
    with RunKernel() as case:
        done = case.cell(
            "import sys\n"
            "job = await run(sys.executable, '-c', "
            "'import sys; print(\"only err\", file=sys.stderr)')\n"
            "(job.exit_code, job.tail().strip())"
        )
        assert done["value"] == "(0, 'only err')"


def test_large_stderr_neither_blocks_nor_enters_the_pipe() -> None:
    with RunKernel() as case:
        done = case.cell(
            "import sys\n"
            "writer = run(sys.executable, '-c', "
            '\'import sys; sys.stderr.write("e" * 2000000); print("done")\')\n'
            "reader = await writer.pipe('cat')\n"
            "await writer\n"
            "(reader.tail(), writer.exit_code, len(writer.tail()))"
        )
        assert done["value"] == "('done\\n', 0, 4000)"
