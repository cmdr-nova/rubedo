"""What the daemon does with a kernel's memory: restart one whose stuck
threads hold memory past the cap with its variables carried over, recycle one
still over its cap when its session rests, and keep spills under its home.

The cap, spills and paged values themselves are the kernel's own and are
checked in a kernel with no daemon (test/harness/kernel_memory_test.py).
These need the driver that replaces a kernel and the session that rests it.
"""

import os
import unittest
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    alive,
    cell_result,
    exclusive_class,
    is_note,
    latest_user,
    prompt_text,
    python,
    text,
    wait_until,
)

CAP = 96 * 1024 * 1024

# A chain of rows grows until the cap stops the cell and is dropped; the few
# rows `keep` holds pin every allocator arena, so the process stays above the
# cap with nothing left to move to disk. The chain is a function's local, freed
# with its frame: a `finally` that unbinds a global is not enough, because
# CPython 3.13 and later can raise the interrupt at the loop's back-edge
# outside the try and skip it. A chain left bound fails the namespace save, and
# the session keeps a kernel whose variables it could not save. The pause every
# 20,000 rows (about 2 MiB) keeps growth well below what one sample interval
# allows, so the sampled cap stops the cell before the allocation limit does.
BLOAT = """
import os, time
print("pid", os.getpid())
keep = []
def grow():
    chain = None
    for i in range(3_000_000):
        row = "row %d" % i
        chain = (row, chain)
        if i % 500 == 0:
            keep.append(row)
        if i % 20_000 == 0:
            time.sleep(0.02)
grow()
"""

# A worker blocked in a C call (a lock nobody releases, which the kernel cannot
# end as it ends a socket read) holds memory past the cap: the stop raised into
# it never lands, so the kernel must restart rather than stay past its cap. It blocks
# before the memory is touched, so no
# interrupt can reach it first; the namespace holds none of it. The memory is
# a private anonymous mapping, not a bytearray: bytearray(n) zero-fills, so the
# cap could interrupt the cell before any thread held it, and a shared mapping
# swapped out would no longer count. Allocate only the cap itself: the
# existing kernel footprint takes it over the cap. Start the worker before
# allocating, as the kernel documentation directs for allocation-heavy work:
# after the mapping, the room below the allocation limit no longer fits a
# new thread stack (the first frame's imports alone can take it). `kept` is
# bound by this cell alone, so only a save made before the restart carries it.
STUCK_THREAD = f"""
import asyncio, mmap, os, threading, time
print("pid", os.getpid())
kept = "from the stuck cell"
gate = threading.Lock()
gate.acquire()
held = []
def hold(box):
    gate.acquire()
threading.Thread(target=hold, args=(held,), daemon=True).start()
chunk = mmap.mmap(-1, {CAP}, flags=mmap.MAP_PRIVATE)  # counts once touched, below
held.append(chunk)
time.sleep(0.2)
chunk[::4096] = b"\\1" * len(chunk[::4096])
del chunk
await asyncio.sleep(60)
"""

PID = 'import os\nprint("pid", os.getpid(), "keep" in globals(), globals().get("kept"))'
SPILL = "for i in range(3000):\n    print(f'line {i:05d} ' + 'x' * 60)\n"


# exclusive: the memory cap is daemon environment
@exclusive_class
class CellLimitsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.results = []
        self.notes = []

        def script(request: dict[str, Any]) -> Reply:
            last = request["messages"][-1]
            if last.get("role") == "tool":
                self.results.append(cell_result(last["content"]))
                return text("noted")
            user = latest_user(request)
            if is_note(last):
                # A fresh kernel's notice comes after the prompt that picks the cell.
                self.notes.append(user)
                user = prompt_text(request)
            if "spill" in user:
                return python(SPILL)
            if "bloatkernel" in user:
                return python(BLOAT)
            if "stuckthread" in user:
                return python(STUCK_THREAD)
            if "pidnow" in user:
                return python(PID)
            return text("done")

        def prepare(app: Albedo) -> None:
            app.env["ALBEDO_KERNEL_MEMORY_BYTES"] = str(CAP)
            # No spares: the pool is never healthy, so only a bloated kernel is
            # released.
            app.env["ALBEDO_KERNEL_SPARES"] = "0"

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def cell(self, prompt: str) -> dict[str, Any]:
        self.app.prompt(self.session, prompt).close()
        self.app.idle(self.session)
        result = self.results[-1]
        # A kernel that died answers with an error and no output.
        self.assertIn("output", result, result)
        return result

    def pid(self, prompt: str) -> tuple[int, str]:
        out = self.cell(prompt)["output"]
        self.assertIn("pid ", out, f"{prompt}: {out}")
        return int(out.split("pid ", 1)[1].split()[0]), out

    def test_a_cell_whose_threads_cannot_be_stopped_restarts_the_kernel(self) -> None:
        stuck = self.cell("stuckthread")
        self.assertEqual(stuck["status"], "interrupted", stuck)
        before = int(stuck["output"].split("pid ", 1)[1].split()[0])
        fresh = self.cell("pidnow")
        self.assertEqual(fresh["status"], "ok", fresh)
        after = int(fresh["output"].split("pid ", 1)[1].split()[0])
        self.assertNotEqual(before, after)
        self.assertFalse(alive(before))
        self.assertTrue(self.notes)
        # The kernel saved its namespace before asking to be replaced.
        self.assertIn("from the stuck cell", fresh["output"])

    def test_a_kernel_still_over_the_cap_is_recycled_when_its_session_rests(
        self,
    ) -> None:
        # A detached kernel spills beside its run directory, under the
        # daemon's home: never a shared /tmp another user could own.
        spill = self.cell("spill")["output"].rsplit("[output was", 1)[1]
        path = spill.split(" in ", 1)[1].split(":")[0]
        self.assertEqual(os.path.dirname(path), str(self.app.home / "output"), path)
        before, _ = self.pid("bloatkernel")
        wait_until(lambda: not alive(before), 20, "the bloated kernel was not released")
        after, out = self.pid("pidnow")
        self.assertNotEqual(before, after)
        self.assertIn("True", out)  # the namespace came back in the new process
