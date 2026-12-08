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
from pathlib import Path
from typing import Any, Never
from unittest.mock import patch

import pytest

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


class Snapshot:
    """One session.state file and the namespaces saved to and loaded from it."""

    def __init__(self, directory: Path) -> None:
        self.path = str(directory / "session.state")

    def save(
        self, values: dict[str, Any], definitions: dict[str, str] | None = None
    ) -> dict[str, Any]:
        report = state.save_state(self.path, values, definitions or {}, set())
        assert "error" not in report
        return report

    def load(self, lazy: bool = True) -> tuple[Any, dict[str, str], dict[str, Any]]:
        namespace: dict[str, object] = (
            state.LazyNamespace({"__name__": "__main__"})
            if lazy
            else {"__name__": "__main__"}
        )
        definitions: dict[str, str] = {}
        report = state.load_state(self.path, namespace, definitions)
        assert "error" not in report
        assert report["failed"] == [], report
        return namespace, definitions, report


def execute(namespace: dict[str, Any], source: str) -> tuple[str, Any]:
    code = compile(source, "<model-cell>", "exec")
    try:
        if isinstance(namespace, state.LazyNamespace):
            namespace.prepare(code)
        exec(code, namespace)  # noqa: S102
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
    operations: list[tuple[str, str, int]],
) -> None:
    with tempfile.TemporaryDirectory() as directory:
        snap = Snapshot(Path(directory))
        initial = {"__name__": "__main__", "a": 1, "b": [2], "c": 3}
        for source in DEFINITIONS.values():
            exec(source, initial)  # noqa: S102
        snap.save(initial, DEFINITIONS)
        eager, _, _ = snap.load(False)
        lazy, definitions, _ = snap.load()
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
            assert execute(lazy, code) == execute(eager, code), operations
        # A store-only binding and a deletion must survive the next snapshot.
        snap.save(lazy, definitions)
        again, _, _ = snap.load()
        for name in ("a", "b", "c"):
            assert (name in again) == (name in eager), operations
            if name in eager:
                assert again[name] == eager[name], operations


def test_untouched_bytes_survive_repeated_replacement_without_decoding(
    tmp_path: Path,
) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"cold": bytes(1024 * 1024), "small": 3})
    original = pickle.loads(Path(snap.path).read_bytes())["names"]["cold"]  # noqa: S301
    namespace, _, report = snap.load()
    assert report["lazy"] == ["cold", "small"]
    assert "cold" not in dict.keys(namespace)
    with patch.object(
        state, "loads_shared", side_effect=AssertionError("decoded a cold value")
    ):
        for _ in range(3):
            snap.save(namespace)
    reloaded = pickle.loads(Path(snap.path).read_bytes())  # noqa: S301
    assert reloaded["names"]["cold"] == original
    assert len(namespace["cold"]) == 1024 * 1024


def test_saving_a_replayed_function_keeps_its_cold_global_lazy(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    definitions = {"read_cold": "def read_cold():\n    return cold"}
    initial = {"__name__": "__main__", "cold": bytes(100000)}
    exec(definitions["read_cold"], initial)  # noqa: S102
    snap.save(initial, definitions)
    namespace, definitions, _ = snap.load()
    with patch.object(
        state, "loads_shared", side_effect=AssertionError("decoded a cold global")
    ):
        snap.save(namespace, definitions)
    assert "cold" in namespace.pending
    restored, _, _ = snap.load(False)
    assert restored["read_cold"]() == bytes(100000)


def test_index_failure_keeps_every_name_lazy_via_standard_pickle(
    tmp_path: Path,
) -> None:
    snap = Snapshot(tmp_path)
    values = {"cold": bytes(100000), "small": [1, 2], "module": os}
    snap.save(values)
    notices = []

    def broken_load(loader: Any) -> Never:
        loader.file.read(128)
        loader.file.close()
        raise AttributeError("changed pickle frame internals")

    namespace = state.LazyNamespace()
    with patch.object(state._IndexedUnpickler, "load", broken_load):
        report = state.load_state(snap.path, namespace, {}, log=notices.append)
    assert "error" not in report
    assert report["restored"] == sorted(values)
    assert report["lazy"] == sorted(values)
    assert isinstance(namespace.pending["cold"], bytes)
    assert len(notices) == 1
    assert "indexed restore" in notices[0]
    assert "changed pickle frame internals" in notices[0]
    for name, value in values.items():
        assert namespace[name] == value
    assert snap.save(namespace)["saved"] == sorted(values)


def test_stream_failure_saves_every_name_with_standard_pickle(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    values = {"cold": bytes(100000), "small": [1, 2], "module": os}
    snap.save(values)
    namespace, _, _ = snap.load()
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
        report = state.save_state(snap.path, namespace, {}, set(), log=notices.append)
    assert "error" not in report
    assert report["saved"] == sorted(values)
    assert len(notices) == 1
    assert "streamed save" in notices[0]
    assert "changed pickle writer internals" in notices[0]
    assert isinstance(namespace.pending["cold"], state._Slice)
    with Path(snap.path).open("rb") as file:
        pickle.load(file)  # noqa: S301
        assert file.read() == b""
    # The old descriptor still works, and a new kernel reads the replacement.
    for name, value in values.items():
        assert namespace[name] == value
    restored, _, _ = snap.load()
    for name, value in values.items():
        assert restored[name] == value


def test_cpython_private_pickle_contract(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    assert state._IndexBase is pickle._Unpickler
    assert state._StreamBase is pickle._Pickler
    assert isinstance(getattr(state._IndexBase, "dispatch", None), dict)
    assert isinstance(getattr(state._StreamBase, "dispatch", None), dict)
    snap.save({"small": 3, "large": bytes(100000)})
    with Path(snap.path).open("rb") as file:
        reader = state._IndexedUnpickler(file)
        indexed = reader.load()
    assert isinstance(indexed, dict)
    for attr in ("metastack", "stack", "read", "append", "_unframer"):
        assert hasattr(reader, attr), attr
    assert hasattr(reader._unframer, "current_frame")
    assert callable(reader.load_empty_dictionary)
    assert isinstance(indexed["names"]["small"], state._Slice)
    assert isinstance(indexed["names"]["large"], state._Slice)
    frame = reader._unframer.current_frame
    if frame is not None:
        for attr in ("tell", "getbuffer", "seek"):
            assert callable(getattr(frame, attr)), attr
    output = io.BytesIO()
    writer = state._StreamingPickler(output)
    for attr in ("commit_frame", "file_write"):
        assert callable(getattr(writer.framer, attr)), attr
    assert callable(writer.memoize)
    writer.dump(indexed)
    standard = pickle.loads(output.getvalue())  # noqa: S301
    assert standard == pickle.loads(Path(snap.path).read_bytes())  # noqa: S301


def test_a_user_reducer_can_read_a_still_pending_global(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"cold": [1, 2, 3]})
    namespace, _, _ = snap.load()
    exec(  # noqa: S102
        "class Reader:\n"
        "    def __getstate__(self):\n"
        "        return {'size': len(cold)}\n"
        "reader = Reader()",
        namespace,
    )
    assert "cold" in namespace.pending
    report = snap.save(namespace)
    assert report["skipped"] == []
    assert "cold" not in namespace.pending
    restored, _, _ = snap.load()
    assert restored["reader"].size == 3


def test_a_failed_value_is_named_once_and_skipped_by_the_next_snapshot(
    tmp_path: Path,
) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"broken": 4})
    saved = pickle.loads(Path(snap.path).read_bytes())  # noqa: S301
    saved["names"]["broken"] = b"invalid pickle"
    Path(snap.path).write_bytes(pickle.dumps(saved))
    namespace, _, _ = snap.load()
    with pytest.raises(state.RestoreError, match="broken.*UnpicklingError"):
        namespace["broken"]
    with pytest.raises(KeyError):
        namespace["broken"]
    report = snap.save(namespace)
    assert [item["name"] for item in report["skipped"]] == ["broken"]


def test_concurrent_first_read_decodes_one_object(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"value": [1, 2, 3]})
    namespace, _, _ = snap.load()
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
    assert loader.call_count == 1
    assert all(value is values[0] for value in values)


def test_namespace_views_include_cold_names_and_keys_stay_live(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"cold": 1})
    namespace, _, _ = snap.load()
    keys = namespace.keys()
    assert "cold" in namespace
    assert "cold" in keys
    assert len(namespace) == 2  # cold and __name__
    assert "cold" in namespace.pending
    namespace["extra"] = 2
    assert "extra" in keys
    assert namespace.get("cold") == 1
    assert "cold" not in namespace.pending


def test_foreign_restore_is_eager_then_saves_a_current_lazy_snapshot(
    tmp_path: Path,
) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"data": [1, 2], "module": os})
    saved = pickle.loads(Path(snap.path).read_bytes())  # noqa: S301
    saved["writer_python"] = "cpython-foreign"
    original = pickle.dumps(saved)
    Path(snap.path).write_bytes(original)
    namespace, _, report = snap.load()
    assert not namespace.pending
    assert "lazy" not in report
    assert namespace["module"] is os
    snap.save(namespace)
    assert (
        pickle.loads(Path(snap.path).read_bytes())["writer_python"]  # noqa: S301
        == sys.implementation.cache_tag
    )
    _, _, report = snap.load()
    assert report["lazy"] == ["data", "module"]
    (copy,) = Path(snap.path + ".originals").glob("*.state")
    assert copy.read_bytes() == original


def test_saved_modules_import_once_at_first_use(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"module": os}, {"module": "import os as module"})
    with patch.object(
        state.importlib, "import_module", wraps=state.importlib.import_module
    ) as importer:
        namespace, _, report = snap.load()
        assert report["lazy"] == ["module"]
        importer.assert_not_called()
        assert namespace["module"] is os
        assert namespace["module"] is os
        importer.assert_called_once_with("os")


def test_kernel_dynamic_reads_and_static_global_deletes_match_live_names(
    tmp_path: Path,
) -> None:
    snap = Snapshot(tmp_path)
    kernel = Kernel()
    try:
        done = kernel.execute(
            "cold = 4\na = 3\n"
            "def read():\n    return eval('cold')\n"
            "def erase():\n    global a\n    del a"
        )
        assert done["status"] == "ok"
        kernel.send({"type": "snapshot", "id": "snap", "path": snap.path})
        assert kernel.wait_for(lambda f: f.get("id") == "snap")["status"] == "ok"
    finally:
        kernel.close()
    kernel = Kernel()
    try:
        kernel.send({"type": "restore", "id": "r", "path": snap.path})
        assert kernel.wait_for(lambda f: f.get("id") == "r")["status"] == "ok"
        result = kernel.execute(
            "import __main__\n"
            "from concurrent.futures import ThreadPoolExecutor\n"
            "with ThreadPoolExecutor(2) as pool:\n"
            "    print(list(pool.map(lambda _: read(), range(2))))\n"
            "print(__main__.cold)\n"
            "erase()\n"
            "print('a' in globals())"
        )
        assert result["status"] == "ok", result
        assert result["output"].strip() == "[4, 4]\n4\nFalse"
    finally:
        kernel.close()


def test_unchanged_kernel_snapshot_after_restore_writes_nothing(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    snap.save({"cold": bytes(100000)})
    kernel = Kernel()
    try:
        kernel.send({"type": "restore", "id": "restore", "path": snap.path})
        assert kernel.wait_for(lambda f: f.get("id") == "restore")["status"] == "ok"
        before = Path(snap.path).stat()
        kernel.send({"type": "snapshot", "id": "snap", "path": snap.path})
        snapshot = kernel.wait_for(lambda f: f.get("id") == "snap")
        assert snapshot["status"] == "ok"
        assert snapshot["state"]["saved"] == ["cold"]
        assert "restored" not in snapshot["state"]
        after = Path(snap.path).stat()
        assert (before.st_ino, before.st_mtime_ns, before.st_size) == (
            after.st_ino,
            after.st_mtime_ns,
            after.st_size,
        )
    finally:
        kernel.close()


def test_an_unread_snapshot_is_the_kernels_own_descriptor(tmp_path: Path) -> None:
    snap = Snapshot(tmp_path)
    # The daemon releases only a quiescent kernel, and a descriptor the
    # kernel does not name as its own counts as work it holds. A restored
    # kernel with one unread value was never released again.
    snap.save({"cold": bytes(100000), "warm": 1})
    held = (
        "import albedo_cells, albedo_quiescence, os\n"
        f"_snapshot = os.stat({snap.path!r})\n"
        "_held = {\n"
        "    fd for fd, device, inode, _ in albedo_quiescence.descriptors() or ()\n"
        "    if (device, inode) == (_snapshot.st_dev, _snapshot.st_ino)\n"
        "}\n"
        "print(bool(_held), _held <= albedo_cells.own_resources()[1])"
    )
    kernel = Kernel()
    try:
        kernel.send({"type": "restore", "id": "restore", "path": snap.path})
        assert kernel.wait_for(lambda f: f.get("id") == "restore")["status"] == "ok"
        unread = kernel.execute("print(warm)\n" + held)
        assert unread["output"].split() == ["1", "True", "True"], unread
        # Once every value is read, nothing keeps the snapshot open.
        read = kernel.execute("print(len(cold))\n" + held)
        assert read["output"].split() == ["100000", "False", "True"], read
    finally:
        kernel.close()
