"""Lazy snapshots must behave like eagerly restored names,
without decoding cold values."""

import concurrent.futures
import io
import os
import pickle
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from typing import Any, Never
from unittest.mock import patch

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE.parent), str(HERE.parents[1] / "python")]
from hypothesis import given, settings  # noqa: E402
from hypothesis import strategies as st  # noqa: E402

import albedo_state as state  # noqa: E402
import hypothesis_profiles  # noqa: E402
from kernel_owner_support import Kernel  # noqa: E402

DEFINITIONS = {
    "earlier": "def earlier():\n    return a",
    "reflect": (
        "def reflect():\n"
        "    return sorted(k for k in globals() if k in ('a', 'b', 'c'))"
    ),
    "erase": "def erase():\n    global c\n    del c",
}


class LazyStateTest(unittest.TestCase):
    def setUp(self) -> None:
        self.directory = tempfile.TemporaryDirectory()
        self.addCleanup(self.directory.cleanup)
        self.path = str(Path(self.directory.name) / "session.state")

    def save(
        self, values: dict[str, Any], definitions: dict[str, str] | None = None
    ) -> dict[str, Any]:
        report = state.save_state(self.path, values, definitions or {}, set())
        self.assertNotIn("error", report)
        return report

    def load(self, lazy: bool = True) -> tuple[Any, dict[str, str], dict[str, Any]]:
        namespace: dict[str, object] = (
            state.LazyNamespace({"__name__": "__main__"})
            if lazy
            else {"__name__": "__main__"}
        )
        definitions: dict[str, str] = {}
        report = state.load_state(self.path, namespace, definitions)
        self.assertNotIn("error", report)
        self.assertEqual(report["failed"], [], report)
        return namespace, definitions, report

    @staticmethod
    def execute(namespace: dict[str, Any], source: str) -> tuple[str, Any]:
        code = compile(source, "<model-cell>", "exec")
        try:
            if isinstance(namespace, state.LazyNamespace):
                namespace.prepare(code)
            exec(code, namespace)
            return "ok", namespace.get("_result")
        except (NameError, KeyError) as error:
            return type(error).__name__, None
        finally:
            if isinstance(namespace, state.LazyNamespace):
                namespace.reconcile()

    @settings(max_examples=hypothesis_profiles.cases(50))
    @given(
        st.lists(
            st.tuples(
                st.sampled_from(
                    [
                        "read",
                        "write",
                        "delete",
                        "alias",
                        "reflect",
                        "earlier",
                        "erase",
                        "eval",
                        "exec",
                    ]
                ),
                st.sampled_from(["a", "b", "c"]),
                st.integers(-9, 9),
            ),
            min_size=1,
            max_size=20,
        )
    )
    def test_generated_cells_match_eager_restore(
        self, operations: list[tuple[str, str, int]]
    ) -> None:
        initial = {"__name__": "__main__", "a": 1, "b": [2], "c": 3}
        for source in DEFINITIONS.values():
            exec(source, initial)
        self.save(initial, DEFINITIONS)
        eager, _, _ = self.load(False)
        lazy, definitions, _ = self.load()
        for action, name, number in operations:
            code = {
                "read": f"_result = {name}",
                "write": f"{name} = {number}; _result = None",
                "delete": f"del {name}; _result = None",
                "alias": f"b = {name}; _result = b",
                "reflect": "_result = reflect()",
                "earlier": "_result = earlier()",
                "erase": "erase(); _result = None",
                "eval": f"_result = eval({name!r})",
                "exec": f"exec({(name + ' = ' + str(number))!r}); _result = None",
            }[action]
            self.assertEqual(
                self.execute(lazy, code), self.execute(eager, code), operations
            )
        # A store-only binding and a deletion must survive the next snapshot.
        self.save(lazy, definitions)
        again, _, _ = self.load()
        for name in ("a", "b", "c"):
            self.assertEqual(name in again, name in eager, operations)
            if name in eager:
                self.assertEqual(again[name], eager[name], operations)

    def test_untouched_bytes_survive_repeated_replacement_without_decoding(
        self,
    ) -> None:
        self.save({"cold": bytes(1024 * 1024), "small": 3})
        original = pickle.loads(Path(self.path).read_bytes())["names"]["cold"]
        namespace, _, report = self.load()
        self.assertEqual(report["lazy"], ["cold", "small"])
        self.assertNotIn("cold", dict.keys(namespace))
        with patch.object(
            state, "loads_shared", side_effect=AssertionError("decoded a cold value")
        ):
            for _ in range(3):
                self.save(namespace)
        self.assertEqual(
            pickle.loads(Path(self.path).read_bytes())["names"]["cold"], original
        )
        self.assertEqual(len(namespace["cold"]), 1024 * 1024)

    def test_saving_a_replayed_function_keeps_its_cold_global_lazy(self) -> None:
        definitions = {"read_cold": "def read_cold():\n    return cold"}
        initial = {"__name__": "__main__", "cold": bytes(100000)}
        exec(definitions["read_cold"], initial)
        self.save(initial, definitions)
        namespace, definitions, _ = self.load()
        with patch.object(
            state, "loads_shared", side_effect=AssertionError("decoded a cold global")
        ):
            self.save(namespace, definitions)
        self.assertIn("cold", namespace.pending)
        restored, _, _ = self.load(False)
        self.assertEqual(restored["read_cold"](), bytes(100000))

    def test_index_failure_keeps_every_name_lazy_via_standard_pickle(self) -> None:
        values = {"cold": bytes(100000), "small": [1, 2], "module": os}
        self.save(values)
        notices = []

        def broken_load(loader: Any) -> Never:
            loader.file.read(128)
            loader.file.close()
            raise AttributeError("changed pickle frame internals")

        namespace = state.LazyNamespace()
        with patch.object(state._IndexedUnpickler, "load", broken_load):
            report = state.load_state(self.path, namespace, {}, log=notices.append)
        self.assertNotIn("error", report)
        self.assertEqual(report["restored"], sorted(values))
        self.assertEqual(report["lazy"], sorted(values))
        self.assertIsInstance(namespace.pending["cold"], bytes)
        self.assertEqual(len(notices), 1)
        self.assertIn("indexed restore", notices[0])
        self.assertIn("changed pickle frame internals", notices[0])
        for name, value in values.items():
            self.assertEqual(namespace[name], value)
        self.assertEqual(self.save(namespace)["saved"], sorted(values))

    def test_stream_failure_saves_every_name_with_standard_pickle(self) -> None:
        values = {"cold": bytes(100000), "small": [1, 2], "module": os}
        self.save(values)
        namespace, _, _ = self.load()
        notices = []

        def broken_dump(writer: Any, snapshot: Any) -> Never:
            writer.framer.file_write(b"stale partial streamed file" * 8192)
            raise AttributeError("changed pickle writer internals")

        with (
            patch.object(state._StreamingPickler, "dump", broken_dump),
            patch.object(
                state,
                "loads_shared",
                side_effect=AssertionError("unpickled a cold value"),
            ),
        ):
            report = state.save_state(
                self.path, namespace, {}, set(), log=notices.append
            )
        self.assertNotIn("error", report)
        self.assertEqual(report["saved"], sorted(values))
        self.assertEqual(len(notices), 1)
        self.assertIn("streamed save", notices[0])
        self.assertIn("changed pickle writer internals", notices[0])
        self.assertIsInstance(namespace.pending["cold"], state._Slice)
        with Path(self.path).open("rb") as file:
            pickle.load(file)
            self.assertEqual(file.read(), b"")
        # The old descriptor still works, and a new kernel reads the replacement.
        for name, value in values.items():
            self.assertEqual(namespace[name], value)
        restored, _, _ = self.load()
        for name, value in values.items():
            self.assertEqual(restored[name], value)

    def test_cpython_private_pickle_contract(self) -> None:
        self.assertIs(state._IndexBase, pickle._Unpickler)
        self.assertIs(state._StreamBase, pickle._Pickler)
        self.assertIsInstance(getattr(state._IndexBase, "dispatch", None), dict)
        self.assertIsInstance(getattr(state._StreamBase, "dispatch", None), dict)
        self.save({"small": 3, "large": bytes(100000)})
        with Path(self.path).open("rb") as file:
            reader = state._IndexedUnpickler(file)
            indexed = reader.load()
        assert isinstance(indexed, dict)
        for attr in ("metastack", "stack", "read", "append", "_unframer"):
            self.assertTrue(hasattr(reader, attr), attr)
        self.assertTrue(hasattr(reader._unframer, "current_frame"))
        self.assertTrue(callable(reader.load_empty_dictionary))
        self.assertIsInstance(indexed["names"]["small"], state._Slice)
        self.assertIsInstance(indexed["names"]["large"], state._Slice)
        frame = reader._unframer.current_frame
        if frame is not None:
            for attr in ("tell", "getbuffer", "seek"):
                self.assertTrue(callable(getattr(frame, attr)), attr)
        output = io.BytesIO()
        writer = state._StreamingPickler(output)
        for attr in ("commit_frame", "file_write"):
            self.assertTrue(callable(getattr(writer.framer, attr)), attr)
        self.assertTrue(callable(writer.memoize))
        writer.dump(indexed)
        standard = pickle.loads(output.getvalue())
        self.assertEqual(standard, pickle.loads(Path(self.path).read_bytes()))

    def test_a_user_reducer_can_read_a_still_pending_global(self) -> None:
        self.save({"cold": [1, 2, 3]})
        namespace, _, _ = self.load()
        exec(
            "class Reader:\n"
            "    def __getstate__(self):\n"
            "        return {'size': len(cold)}\n"
            "reader = Reader()",
            namespace,
        )
        self.assertIn("cold", namespace.pending)
        report = self.save(namespace)
        self.assertEqual(report["skipped"], [])
        self.assertNotIn("cold", namespace.pending)
        restored, _, _ = self.load()
        self.assertEqual(restored["reader"].size, 3)

    def test_a_failed_value_is_named_once_and_skipped_by_the_next_snapshot(
        self,
    ) -> None:
        self.save({"broken": 4})
        saved = pickle.loads(Path(self.path).read_bytes())
        saved["names"]["broken"] = b"invalid pickle"
        Path(self.path).write_bytes(pickle.dumps(saved))
        namespace, _, _ = self.load()
        with self.assertRaisesRegex(state.RestoreError, "broken.*UnpicklingError"):
            namespace["broken"]
        with self.assertRaises(KeyError):
            namespace["broken"]
        report = self.save(namespace)
        self.assertEqual([item["name"] for item in report["skipped"]], ["broken"])

    def test_concurrent_first_read_decodes_one_object(self) -> None:
        self.save({"value": [1, 2, 3]})
        namespace, _, _ = self.load()
        barrier = threading.Barrier(8)
        original = state.loads_shared

        def slow_load(*args: Any) -> Any:
            time.sleep(0.02)
            return original(*args)

        def read(_: int) -> Any:
            barrier.wait(timeout=5)
            return namespace["value"]

        with (
            patch.object(state, "loads_shared", side_effect=slow_load) as loader,
            concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool,
        ):
            values = list(pool.map(read, range(8)))
        self.assertEqual(loader.call_count, 1)
        self.assertTrue(all(value is values[0] for value in values))

    def test_namespace_views_include_cold_names_and_keys_stay_live(self) -> None:
        self.save({"cold": 1})
        namespace, _, _ = self.load()
        keys = namespace.keys()
        self.assertIn("cold", namespace)
        self.assertIn("cold", keys)
        self.assertEqual(len(namespace), 2)  # cold and __name__
        self.assertIn("cold", namespace.pending)
        namespace["extra"] = 2
        self.assertIn("extra", keys)
        self.assertEqual(namespace.get("cold"), 1)
        self.assertNotIn("cold", namespace.pending)

    def test_foreign_restore_is_eager_then_saves_a_current_lazy_snapshot(self) -> None:
        self.save({"data": [1, 2], "module": os})
        saved = pickle.loads(Path(self.path).read_bytes())
        saved["writer_python"] = "cpython-foreign"
        original = pickle.dumps(saved)
        Path(self.path).write_bytes(original)
        namespace, _, report = self.load()
        self.assertFalse(namespace.pending)
        self.assertNotIn("lazy", report)
        self.assertIs(namespace["module"], os)
        self.save(namespace)
        self.assertEqual(
            pickle.loads(Path(self.path).read_bytes())["writer_python"],
            sys.implementation.cache_tag,
        )
        _, _, report = self.load()
        self.assertEqual(report["lazy"], ["data", "module"])
        (copy,) = Path(self.path + ".originals").glob("*.state")
        self.assertEqual(copy.read_bytes(), original)

    def test_saved_modules_import_once_at_first_use(self) -> None:
        self.save({"module": os}, {"module": "import os as module"})
        with patch.object(
            state.importlib, "import_module", wraps=state.importlib.import_module
        ) as importer:
            namespace, _, report = self.load()
            self.assertEqual(report["lazy"], ["module"])
            importer.assert_not_called()
            self.assertIs(namespace["module"], os)
            self.assertIs(namespace["module"], os)
            importer.assert_called_once_with("os")

    def test_kernel_dynamic_reads_and_static_global_deletes_match_live_names(
        self,
    ) -> None:
        kernel = Kernel()
        try:
            self.assertEqual(
                kernel.execute(
                    "cold = 4\na = 3\n"
                    "def read():\n    return eval('cold')\n"
                    "def erase():\n    global a\n    del a"
                )["status"],
                "ok",
            )
            kernel.send({"type": "snapshot", "id": "snap", "path": self.path})
            self.assertEqual(
                kernel.wait_for(lambda f: f.get("id") == "snap")["status"], "ok"
            )
        finally:
            kernel.close()
        kernel = Kernel()
        try:
            kernel.send({"type": "restore", "id": "r", "path": self.path})
            self.assertEqual(
                kernel.wait_for(lambda f: f.get("id") == "r")["status"], "ok"
            )
            result = kernel.execute(
                "import __main__\n"
                "from concurrent.futures import ThreadPoolExecutor\n"
                "with ThreadPoolExecutor(2) as pool:\n"
                "    print(list(pool.map(lambda _: read(), range(2))))\n"
                "print(__main__.cold)\n"
                "erase()\n"
                "print('a' in globals())"
            )
            self.assertEqual(result["status"], "ok", result)
            self.assertEqual(result["output"].strip(), "[4, 4]\n4\nFalse")
        finally:
            kernel.close()

    def test_unchanged_kernel_snapshot_after_restore_writes_nothing(self) -> None:
        self.save({"cold": bytes(100000)})
        kernel = Kernel()
        try:
            kernel.send({"type": "restore", "id": "restore", "path": self.path})
            self.assertEqual(
                kernel.wait_for(lambda f: f.get("id") == "restore")["status"], "ok"
            )
            before = os.stat(self.path)
            kernel.send({"type": "snapshot", "id": "snap", "path": self.path})
            snapshot = kernel.wait_for(lambda f: f.get("id") == "snap")
            self.assertEqual(snapshot["status"], "ok")
            self.assertEqual(snapshot["state"]["saved"], ["cold"])
            self.assertNotIn("restored", snapshot["state"])
            after = os.stat(self.path)
            self.assertEqual(
                (before.st_ino, before.st_mtime_ns, before.st_size),
                (after.st_ino, after.st_mtime_ns, after.st_size),
            )
        finally:
            kernel.close()

    def test_an_unread_snapshot_is_the_kernels_own_descriptor(self) -> None:
        # The daemon releases only a quiescent kernel, and a descriptor the
        # kernel does not name as its own counts as work it holds. A restored
        # kernel with one unread value was never released again.
        self.save({"cold": bytes(100000), "warm": 1})
        held = (
            "import albedo_cells, albedo_quiescence, os\n"
            f"_snapshot = os.stat({self.path!r})\n"
            "_held = {\n"
            "    fd for fd, device, inode, _ in albedo_quiescence.descriptors() or ()\n"
            "    if (device, inode) == (_snapshot.st_dev, _snapshot.st_ino)\n"
            "}\n"
            "print(bool(_held), _held <= albedo_cells.own_resources()[1])"
        )
        kernel = Kernel()
        try:
            kernel.send({"type": "restore", "id": "restore", "path": self.path})
            self.assertEqual(
                kernel.wait_for(lambda f: f.get("id") == "restore")["status"], "ok"
            )
            unread = kernel.execute("print(warm)\n" + held)
            self.assertEqual(unread["output"].split(), ["1", "True", "True"], unread)
            # Once every value is read, nothing keeps the snapshot open.
            read = kernel.execute("print(len(cold))\n" + held)
            self.assertEqual(read["output"].split(), ["100000", "False", "True"], read)
        finally:
            kernel.close()


if __name__ == "__main__":
    unittest.main()
