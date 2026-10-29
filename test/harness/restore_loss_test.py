"""A restore reports which retained output it could not bring back.

The daemon says nothing to the model after a lossless restore and names what
was lost otherwise (robot-docs/kernel.md), so `output_lost` must be empty only
when every retained channel came back. E2E restores real kernels; this
removes a spill file between save and restore, which E2E cannot time.
"""

from pathlib import Path
import os
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "priv" / "python"))
import albedo_capture  # noqa: E402
import albedo_cells  # noqa: E402
import albedo_state  # noqa: E402


class RestoreLossTest(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        previous = albedo_capture.SPILL_DIR
        albedo_capture.SPILL_DIR = self.directory.name
        self.addCleanup(setattr, albedo_capture, "SPILL_DIR", previous)
        albedo_cells.ARCHIVES.clear()
        self.addCleanup(albedo_cells.ARCHIVES.clear)
        self.path = os.path.join(self.directory.name, "session.state")
        capture = albedo_capture.Capture("cell-1", "cell")
        capture.write("kept output\n")
        albedo_cells.remember(capture)
        albedo_state.save_state(
            self.path, {}, {}, set(), albedo_cells.save_kernel(self.path)
        )
        saved = capture.persist()
        assert saved is not None and isinstance(saved["spill"], str)
        self.spill: str = saved["spill"]
        albedo_cells.ARCHIVES.clear()

    def restore(self) -> dict[str, object]:
        return albedo_state.load_state(self.path, {}, {}, albedo_cells.restore_kernel)

    def test_a_complete_restore_reports_nothing_lost(self):
        self.assertEqual(self.restore()["output_lost"], [])
        self.assertEqual(albedo_cells.retained("cell-1").read(0, 100), "kept output\n")

    def test_a_vanished_spill_file_is_named(self):
        os.unlink(self.spill)
        self.assertEqual(self.restore()["output_lost"], ["cell-1"])


if __name__ == "__main__":
    unittest.main()
