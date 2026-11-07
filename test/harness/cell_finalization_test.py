"""Catch a fault in a cell's finalization ending the kernel or orphaning the cell.

After a cell's code returns, the kernel moves large values to disk, delivers the
file-change trace and builds the done frame. A raise in any of those once
escaped into the serving loop: a foreground cell killed the kernel and a
background cell never finished. E2E cannot make the kernel's own helpers raise,
so these checks patch them inside a real kernel driven through its owner channel.
"""

import unittest

from remote_kernel_test import OwnerChannel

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


class CellFinalizationTest(unittest.TestCase):
    def setUp(self):
        self.channel = OwnerChannel([])
        self.addCleanup(self.channel.close)
        self.assertEqual(self.channel.recv()["type"], "ready")
        self.assertEqual(self.done("save", SAVE)["status"], "ok")

    def done(self, id, code, status=None):
        self.channel.send({"type": "execute", "id": id, "code": code})
        return self.channel.wait_for(
            lambda frame: (
                frame["type"] == "done"
                and frame["id"] == id
                and (status is None or frame["status"] == status)
            )
        )

    def assert_kernel_continues(self):
        restored = self.done("restore", RESTORE)
        self.assertEqual(restored["status"], "ok", restored)
        self.assertIn(f"pid {self.channel.process.pid} kept 42", restored["output"])

    def assert_finalizer_faults_reported(self, done):
        self.assertEqual(done["status"], "ok", done)
        self.assertIn("large values were not moved to disk", done["output"])
        self.assertIn("file-change trace not delivered", done["output"])
        self.assertIn("forced finalizer fault", done["output"])

    def test_foreground_cell_keeps_its_status_when_finalizers_raise(self):
        self.assert_finalizer_faults_reported(self.done("broken", BREAK_FINALIZERS))
        self.assert_kernel_continues()

    def test_background_cell_finishes_and_wakes_when_finalizers_raise(self):
        self.done(
            "fast", "import albedo_cells as kernel\nkernel.BACKGROUND_SECONDS = 0.05\n"
        )
        self.channel.send(
            {
                "type": "execute",
                "id": "broken",
                "code": BREAK_FINALIZERS + "import time\ntime.sleep(0.5)\n",
            }
        )
        self.channel.wait_for(
            lambda frame: frame["type"] == "done" and frame["status"] == "backgrounded"
        )
        done = self.channel.wait_for(
            lambda frame: frame["type"] == "done" and frame["id"] == "broken"
        )
        self.assert_finalizer_faults_reported(done)
        self.channel.wait_for(
            lambda frame: frame["type"] == "cells" and frame["live"] == 0
        )
        wake = self.channel.wait_for(
            lambda frame: (
                frame["type"] == "call" and frame.get("method") == "cells.completed"
            )
        )
        self.assertIn("broken: status=ok", wake["args"]["text"])
        self.channel.send(
            {"type": "reply", "id": wake["id"], "value": {"ok": True, "value": None}}
        )
        self.assert_kernel_continues()

    def test_a_done_frame_that_cannot_be_built_ends_the_cell_as_an_error(self):
        done = self.done(
            "unbuildable",
            "import albedo_cells as kernel\n"
            "def boom(self):\n"
            "    raise RuntimeError('forced result fault')\n"
            "kernel.Capture.encoded_images = boom\n"
            "kept = 41\n",
        )
        self.assertEqual(done["status"], "error", done)
        self.assertIn("forced result fault", done["output"])
        self.done(
            "repair",
            "kernel.Capture.encoded_images = lambda self: []\n",
        )
        self.assert_kernel_continues()


if __name__ == "__main__":
    unittest.main()
