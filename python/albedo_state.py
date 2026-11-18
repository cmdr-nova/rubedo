"""Bounded, atomic snapshots of the kernel-owned namespace and definitions."""

from __future__ import annotations

import importlib
import os

# Every resting kernel checkpoints its namespace, so every kernel needs pickle.
# Imported here, it loads in the zygote and forked kernels share its pages;
# imported at the first save, each kernel paid ~200 KB of private memory.
import pickle
import sys
import tempfile
import types
from collections.abc import Callable
from typing import BinaryIO, Literal, Protocol, cast

# Saved state is the session's own namespace, written by this kernel into the
# daemon's home. Loading pickle and replaying definitions share the transcript's trust domain.
STATE_MAX = 64 * 1024 * 1024
STATE_MAX_VALUE = 8 * 1024 * 1024
DEFINITION_MAX = 256 * 1024
DEFINITION_MAX_VALUE = 32 * 1024
# What the kernel started with; entries a cell adds (a sys.path.insert before
# an import) are saved so replayed imports find their modules again.
START_PATH = list(sys.path)


class _WriteSink(Protocol):
    def write(self, data: bytes, /) -> int: ...


class _Serialiser(Protocol):
    def dump(self, value: object, file: _WriteSink, /) -> None: ...
    def load(self, file: BinaryIO, /) -> object: ...
    def loads(self, data: bytes, /) -> object: ...


def engine() -> tuple[_Serialiser, Literal["dill", "pickle"]]:
    """Use optional dill for legacy snapshots and richer values when installed."""
    try:
        import dill

        dill.settings["recurse"] = True
        return cast(_Serialiser, dill), "dill"
    except ImportError:
        return pickle, "pickle"


class TooLarge(Exception):
    """The value's serialisation passed the per-variable cap."""


class _Bounded:
    """A write sink that stops a serialiser once it has produced more than
    `limit` bytes, so an oversized value costs the cap, not its full size."""

    def __init__(self, limit: int) -> None:
        self.limit = limit
        self.chunks: list[bytes] = []
        self.size = 0

    def write(self, data: bytes) -> int:
        self.size += len(data)
        if self.size > self.limit:
            raise TooLarge
        self.chunks.append(bytes(data))
        return len(data)

    def getvalue(self) -> bytes:
        return b"".join(self.chunks)


def dumps_within(serialiser: _Serialiser, value: object, limit: int) -> bytes:
    """`serialiser.dumps(value)`, or TooLarge once it passes `limit` bytes."""
    sink = _Bounded(limit)
    serialiser.dump(value, sink)
    return sink.getvalue()


def save_state(
    path: str,
    namespace: dict[str, object],
    definitions: dict[str, str],
    injected: set[str],
    kernel: object = None,
) -> dict[str, object]:
    """Serialise values and readable top-level definitions within fixed caps.
    `kernel` is the kernel's own state (retained output, the job book), saved
    as it is and handed back to load_state's `restore_kernel`."""
    serialiser, kind = engine()
    payload: dict[str, bytes] = {}
    modules: dict[str, str] = {}
    skipped: list[dict[str, str]] = []
    total = 0
    largest: list[tuple[str, int]] = []
    for name in list(namespace.keys()):
        if name.startswith("_") or name in injected:
            continue
        value = namespace.get(name, injected)
        if value is injected:
            continue
        if isinstance(value, types.ModuleType):
            # A module cannot be pickled; its import name is enough to bind it again.
            modules[name] = value.__name__
            continue
        replayed = name in definitions and isinstance(value, (types.FunctionType, type))
        if replayed and kind == "pickle":
            continue
        try:
            blob = dumps_within(serialiser, value, STATE_MAX_VALUE)
        except BaseException as error:
            reason = (
                f"over the {STATE_MAX_VALUE}-byte per-variable cap"
                if isinstance(error, TooLarge)
                else f"{type(error).__name__}: {error}"[:200]
            )
            if not replayed:
                skipped.append({"name": name, "reason": reason})
            continue
        if total + len(blob) > STATE_MAX:
            skipped.append({"name": name, "reason": "saved state is full"})
        else:
            payload[name] = blob
            total += len(blob)
            if len(blob) >= 64 * 1024:
                largest.append((name, len(blob)))
    saved_definitions: list[dict[str, str]] = []
    definition_bytes = 0
    for name, source in definitions.items():
        size = len(source.encode("utf-8"))
        if size > DEFINITION_MAX_VALUE:
            skipped.append(
                {
                    "name": name,
                    "reason": f"definition is {size} bytes; per-definition cap is {DEFINITION_MAX_VALUE}",
                }
            )
        elif definition_bytes + size > DEFINITION_MAX:
            skipped.append(
                {"name": name, "reason": "definitions are over the total source cap"}
            )
        else:
            saved_definitions.append({"name": name, "source": source})
            definition_bytes += size
    try:
        cwd = os.getcwd()
    except FileNotFoundError:
        # The workspace was removed under the kernel; a restore keeps its own.
        cwd = None
    directory = os.path.dirname(path) or "."
    try:
        os.makedirs(directory, exist_ok=True)
        handle, temporary = tempfile.mkstemp(
            dir=directory, prefix=os.path.basename(path) + "."
        )
        try:
            with os.fdopen(handle, "wb") as file:
                pickle.dump(
                    {
                        "writer_python": sys.implementation.cache_tag,
                        "cwd": cwd,
                        "path": [
                            entry
                            for entry in sys.path
                            if isinstance(entry, str) and entry not in START_PATH
                        ],
                        "modules": modules,
                        "names": payload,
                        "definitions": saved_definitions,
                        "kernel": kernel,
                        "skipped": skipped,
                    },
                    file,
                )
            os.replace(temporary, path)
        except BaseException:
            os.unlink(temporary)
            raise
    except OSError as error:
        return {"error": f"could not write saved state: {error}"}
    largest.sort(key=lambda item: item[1], reverse=True)
    return {
        "saved": sorted(
            set(payload) | set(modules) | {item["name"] for item in saved_definitions}
        ),
        "defs": [item["name"] for item in saved_definitions],
        "skipped": skipped,
        "largest": [{"name": name, "bytes": size} for name, size in largest[:5]],
        "bytes": total,
        "engine": kind,
    }


def load_state(
    path: str,
    namespace: dict[str, object],
    definitions: dict[str, str],
    restore_kernel: Callable[[object], list[str]] | None = None,
) -> dict[str, object]:
    """Restore the added sys.path entries and modules, the kernel's own state,
    then pickled values (which may refer to it), then replay definitions in
    their saved order."""
    try:
        with open(path, "rb") as file:
            saved = cast(dict[str, object], pickle.load(file))
    except FileNotFoundError:
        return {"restored": [], "defs": [], "failed": [], "error": "no saved state"}
    except BaseException as error:
        return {
            "restored": [],
            "defs": [],
            "failed": [],
            "error": f"unreadable saved state: {type(error).__name__}",
        }
    serialiser, kind = engine()
    restored: list[str] = []
    failed: list[dict[str, str]] = []
    for entry in reversed(cast(list[object], saved.get("path", []))):
        if isinstance(entry, str) and entry not in sys.path:
            sys.path.insert(0, entry)
    for name, module in cast(dict[str, str], saved.get("modules", {})).items():
        try:
            namespace[name] = importlib.import_module(module)
        except BaseException as error:
            failed.append(
                {"name": name, "reason": f"{type(error).__name__}: {error}"[:200]}
            )
        else:
            restored.append(name)
    # Retained output and job book channels that did not come back; absent
    # when the state predates saving them.
    output_lost: list[str] | None = None
    if restore_kernel is not None and saved.get("kernel") is not None:
        try:
            output_lost = restore_kernel(saved["kernel"])
        except BaseException as error:
            output_lost = [f"<kernel> {type(error).__name__}: {error}"[:200]]
    deferred: list[tuple[str, bytes]] = []
    for name, blob in cast(dict[str, bytes], saved.get("names", {})).items():
        try:
            namespace[name] = serialiser.loads(blob)
        except AttributeError:
            deferred.append((name, blob))
        except BaseException as error:
            failed.append(
                {"name": name, "reason": f"{type(error).__name__}: {error}"[:200]}
            )
        else:
            restored.append(name)
    defs: list[str] = []
    for item in cast(list[object], saved.get("definitions", [])):
        if (
            not isinstance(item, dict)
            or not isinstance(item.get("name"), str)
            or not isinstance(item.get("source"), str)
        ):
            continue
        name, source = item["name"], item["source"]
        try:
            exec(compile(source, "<albedo:state>", "exec"), namespace)
        except BaseException as error:
            failed.append(
                {"name": name, "reason": f"{type(error).__name__}: {error}"[:200]}
            )
        else:
            if source not in definitions.values():
                key = name
                while key in definitions:
                    key += "#2"
                definitions[key] = source
            if name not in restored:
                restored.append(name)
            defs.append(name)
    for name, blob in deferred:
        try:
            namespace[name] = serialiser.loads(blob)
        except BaseException as error:
            failed.append(
                {"name": name, "reason": f"{type(error).__name__}: {error}"[:200]}
            )
        else:
            restored.append(name)
    directory = saved.get("cwd")
    if isinstance(directory, str) and os.path.isdir(directory):
        os.chdir(directory)
    result: dict[str, object] = {
        "restored": sorted(set(restored)),
        "defs": defs,
        "failed": failed,
        # What the save could not keep is as lost as what fails to load.
        "skipped": saved.get("skipped", []),
        "engine": kind,
    }
    if output_lost is not None:
        result["output_lost"] = output_lost
    return result
