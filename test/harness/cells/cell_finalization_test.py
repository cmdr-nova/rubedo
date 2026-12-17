"""Catch a fault in a cell's finalization ending the kernel or orphaning the cell.

After a cell's code returns, the kernel moves large values to disk, delivers the
file-change trace and builds the done frame. A raise in any of those once
escaped into the serving loop: a foreground cell killed the kernel and a
background cell never finished. E2E cannot make the kernel's own helpers raise,
so these checks patch them inside a real kernel driven through its owner channel.
"""

import contextlib
from typing import Any, Self, override

from kernel_owner_support import OwnerChannel

# Run as a cell: the cell's own finalization meets the patched helpers.
BREAK_FINALIZERS = """
import albedo_cells as kernel
def boom(*args, **kwargs):
    raise RuntimeError("forced finalizer fault")
kernel.albedo_spill.relieve = boom
kernel.deliver_trace = boom
kept = 41
"""
RESTORE = """
import albedo_cells as kernel, os
kernel.albedo_spill.relieve = relieve
kernel.deliver_trace = deliver_trace
print("pid", os.getpid(), "kept", kept + 1)
"""
SAVE = """
import albedo_cells as kernel
relieve, deliver_trace = kernel.albedo_spill.relieve, kernel.deliver_trace
"""


class Owner(contextlib.ExitStack):
    @override
    def __enter__(self) -> Self:
        super().__enter__()
        try:
            self.channel = OwnerChannel([])
            self.callback(self.channel.close)
            assert self.channel.recv()["type"] == "ready"
            assert self.done("save", SAVE)["status"] == "ok"
        except BaseException:
            self.close()
            raise
        return self

    def done(self, id: str, code: str, status: str | None = None) -> dict[str, Any]:
        self.channel.send({"type": "execute", "id": id, "code": code})
        return self.channel.wait_for(
            lambda frame: (
                frame["type"] == "done"
                and frame["id"] == id
                and (status is None or frame["status"] == status)
            )
        )

    def assert_kernel_continues(self) -> None:
        restored = self.done("restore", RESTORE)
        assert restored["status"] == "ok", restored
        assert f"pid {self.channel.process.pid} kept 42" in restored["output"]

    def assert_finalizer_faults_reported(self, done: dict[str, Any]) -> None:
        assert done["status"] == "ok", done
        assert "large values were not moved to disk" in done["output"]
        assert "file-change trace not delivered" in done["output"]
        assert "forced finalizer fault" in done["output"]


def test_foreground_cell_keeps_its_status_when_finalizers_raise() -> None:
    with Owner() as owner:
        owner.assert_finalizer_faults_reported(owner.done("broken", BREAK_FINALIZERS))
        owner.assert_kernel_continues()


def test_background_cell_finishes_and_wakes_when_finalizers_raise() -> None:
    with Owner() as owner:
        owner.done(
            "fast", "import albedo_cells as kernel\nkernel.BACKGROUND_SECONDS = 0.05\n"
        )
        owner.channel.send(
            {
                "type": "execute",
                "id": "broken",
                "code": BREAK_FINALIZERS + "import time\ntime.sleep(0.5)\n",
            }
        )
        owner.channel.wait_for(
            lambda frame: frame["type"] == "done" and frame["status"] == "backgrounded"
        )
        done = owner.channel.wait_for(
            lambda frame: frame["type"] == "done" and frame["id"] == "broken"
        )
        owner.assert_finalizer_faults_reported(done)
        owner.channel.wait_for(
            lambda frame: frame["type"] == "cells" and frame["live"] == 0
        )
        wake = owner.channel.wait_for(
            lambda frame: (
                frame["type"] == "call" and frame.get("method") == "cells.completed"
            )
        )
        assert "broken: status=ok" in wake["args"]["text"]
        owner.channel.send(
            {"type": "reply", "id": wake["id"], "value": {"ok": True, "value": None}}
        )
        owner.assert_kernel_continues()


def test_a_done_frame_that_cannot_be_built_ends_the_cell_as_an_error() -> None:
    with Owner() as owner:
        done = owner.done(
            "unbuildable",
            "import albedo_cells as kernel\n"
            "def boom(self, ship=None):\n"
            "    raise RuntimeError('forced result fault')\n"
            "kernel.Capture.encoded_images = boom\n"
            "kept = 41\n",
        )
        assert done["status"] == "error", done
        assert "forced result fault" in done["output"]
        owner.done(
            "repair",
            "kernel.Capture.encoded_images = lambda self, ship=None: []\n",
        )
        owner.assert_kernel_continues()


def test_unprintable_result_fault_and_system_exit_are_contained() -> None:
    with Owner() as owner:
        for expression in ("SystemExit('result fault')", "Bad()"):
            done = owner.done(
                "bad-" + expression,
                "class Bad(Exception):\n"
                "    def __repr__(self): raise RuntimeError('repr failed')\n"
                "def boom(self, ship=None):\n"
                f"    raise {expression}\n"
                "kernel.Capture.encoded_images = boom\nkept = 41\n",
            )
            assert done["status"] == "error", done
            owner.done(
                "repair-" + expression,
                "kernel.Capture.encoded_images = lambda self, ship=None: []",
            )
            owner.assert_kernel_continues()


def test_background_value_append_failure_still_retires_and_wakes() -> None:
    with Owner() as owner:
        owner.done(
            "append-setup",
            """
original_write = kernel.Capture.write
def fail_result(self, text):
    if text.startswith('\\n[result]'):
        raise MemoryError('result append failed')
    return original_write(self, text)
kernel.Capture.write = fail_result
kept = 41
""",
        )
        owner.channel.send(
            {
                "type": "execute",
                "id": "append",
                "code": "await kernel.host('test.gate', {})\n42",
            }
        )
        gate = owner.channel.wait_for(
            lambda f: f["type"] == "call" and f.get("method") == "test.gate"
        )
        owner.channel.send({"type": "cell_claim", "id": "claim", "cell": "append"})
        claim = owner.channel.wait_for(
            lambda f: f["type"] == "cell_claim" and f["id"] == "claim"
        )
        assert claim["done"]["status"] == "backgrounded"
        owner.channel.send(
            {"type": "reply", "id": gate["id"], "value": {"ok": True, "value": None}}
        )
        done = owner.channel.wait_for(
            lambda f: f["type"] == "done" and f["id"] == "append"
        )
        assert done["status"] == "ok", done
        assert "result append failed" in done["output"]
        owner.channel.wait_for(lambda f: f["type"] == "cells" and f["live"] == 0)
        wake = owner.channel.wait_for(
            lambda f: f["type"] == "call" and f.get("method") == "cells.completed"
        )
        owner.channel.send(
            {"type": "reply", "id": wake["id"], "value": {"ok": True, "value": None}}
        )
        owner.done("restore-write", "kernel.Capture.write = original_write")
        owner.assert_kernel_continues()
