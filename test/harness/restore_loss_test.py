"""A restore reports which retained output it could not bring back.

The daemon says nothing to the model after a lossless restore and names what
was lost otherwise (robot-docs/kernel.md), so `output_lost` must be empty only
when every retained channel came back. E2E restores real kernels; this
removes a spill file between save and restore, which E2E cannot time.
"""

import os
import pickle
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
import albedo_api
import albedo_capture
import albedo_cells
import albedo_state


class RestoreLossTest(unittest.TestCase):
    def setUp(self) -> None:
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

    def test_snapshot_identifies_the_writer_and_legacy_snapshots_restore(self) -> None:
        path = Path(self.path)
        albedo_state.save_state(self.path, {"value": complex(3, 4)}, {}, set())
        saved = pickle.loads(path.read_bytes())
        self.assertEqual(saved.pop("writer_python"), sys.implementation.cache_tag)
        path.write_bytes(pickle.dumps(saved))
        namespace = {}
        report = albedo_state.load_state(self.path, namespace, {})
        self.assertEqual(report["failed"], [])
        self.assertEqual(namespace["value"], complex(3, 4))

    def test_custom_plugin_value_requires_a_matching_writer(self) -> None:
        # Plugin hooks can return objects directly in the outer pickle.
        path = Path(self.path)
        value = Path("plugin-state")
        albedo_state.save_state(self.path, {}, {}, set(), value)
        seen = []

        def restore_kernel(state: object) -> list[str]:
            seen.append(state)
            return []

        self.assertEqual(
            albedo_state.load_state(self.path, {}, {}, restore_kernel)["failed"], []
        )
        self.assertEqual(seen, [value])
        saved = pickle.loads(path.read_bytes())
        saved["writer_python"] = "cpython-foreign"
        path.write_bytes(pickle.dumps(saved))
        self.assertIn(
            "error", albedo_state.load_state(self.path, {}, {}, restore_kernel)
        )
        self.assertEqual(seen, [value])

    def test_checkpoint_waits_for_a_failed_original_copy(self) -> None:
        path = Path(self.path)
        saved = pickle.loads(path.read_bytes())
        del saved["writer_python"]
        original = pickle.dumps(saved)
        path.write_bytes(original)
        archive = path.with_suffix(".state.originals")
        archive.touch()
        self.assertIn("error", self.restore())
        self.assertIn("error", albedo_state.save_state(self.path, {}, {}, set()))
        self.assertEqual(path.read_bytes(), original)

        archive.unlink()
        self.assertNotIn("error", albedo_state.save_state(self.path, {}, {}, set()))
        (copy,) = archive.glob("*.state")
        self.assertEqual(copy.read_bytes(), original)
        self.assertEqual(
            pickle.loads(path.read_bytes())["writer_python"],
            sys.implementation.cache_tag,
        )

    def test_a_complete_restore_reports_nothing_lost(self) -> None:
        self.assertEqual(self.restore()["output_lost"], [])
        self.assertEqual(albedo_cells.retained("cell-1").read(0, 100), "kept output\n")

    def test_long_provider_ids_keep_output_across_repeated_restores(self) -> None:
        id = "cell/" + "🦊provider/state" * 300
        capture = albedo_capture.Capture(id, "cell")
        capture.write("long-id output\n")
        albedo_cells.remember(capture)
        for _ in range(2):
            kernel = albedo_cells.save_kernel(self.path)
            self.assertEqual(kernel["lost"], [])
            albedo_state.save_state(self.path, {}, {}, set(), kernel)
            albedo_cells.ARCHIVES.clear()
            self.assertEqual(self.restore()["output_lost"], [])
            revived = albedo_cells.retained(id)
            self.assertEqual(revived.read(0, 100), "long-id output\n")
            assert revived.spill is not None
            self.assertLess(len(os.path.basename(revived.spill).encode()), 100)

    def test_native_output_survives_and_accepts_later_writes(self) -> None:
        previous = albedo_cells.NATIVE
        self.addCleanup(setattr, albedo_cells, "NATIVE", previous)
        capture = albedo_capture.Capture("native", "native")
        capture.write("before\n")
        albedo_cells.remember(capture)
        albedo_state.save_state(
            self.path, {}, {}, set(), albedo_cells.save_kernel(self.path)
        )
        albedo_cells.ARCHIVES.clear()
        self.assertEqual(self.restore()["output_lost"], [])
        albedo_cells.NATIVE.write("after\n")
        self.assertEqual(albedo_cells.retained("native").read(), "before\nafter\n")

    def test_a_vanished_spill_file_is_named(self) -> None:
        os.unlink(self.spill)
        self.assertEqual(self.restore()["output_lost"], ["cell-1"])

    def test_a_partial_plugin_save_keeps_the_rest_and_names_the_loss(self) -> None:
        restored: list[object] = []

        def save(path: str) -> object:
            raise albedo_api.PartialSave(["job a"], ["job b"])

        albedo_cells.STATE_HOOKS["book"] = (
            save,
            lambda state, _: restored.append(state),
        )
        self.addCleanup(albedo_cells.STATE_HOOKS.pop, "book")
        albedo_state.save_state(
            self.path, {}, {}, set(), albedo_cells.save_kernel(self.path)
        )
        self.assertEqual(self.restore()["output_lost"], ["book: job b"])
        self.assertEqual(restored, [["job a"]])


if __name__ == "__main__":
    unittest.main()
