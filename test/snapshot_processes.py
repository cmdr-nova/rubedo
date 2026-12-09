"""Identify processes that execute code from a test daemon snapshot."""

import ctypes
import os
import struct
import sys
from collections.abc import Sequence
from pathlib import Path


def darwin_argv(pid: int) -> list[bytes]:
    # KERN_PROCARGS2 returns argc, the executable path, NUL padding, argv,
    # then the environment. Stop at argc even when an argument is empty.
    mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2, pid
    buffer = ctypes.create_string_buffer(os.sysconf("SC_ARG_MAX"))
    size = ctypes.c_size_t(len(buffer))
    libc = ctypes.CDLL(None)
    if libc.sysctl(mib, 3, buffer, ctypes.byref(size), None, 0) != 0:
        return []
    return unpack_darwin_argv(buffer.raw[: size.value])


def unpack_darwin_argv(data: bytes) -> list[bytes]:
    if len(data) < struct.calcsize("i"):
        return []
    (argc,) = struct.unpack_from("i", data)
    if argc <= 0:
        return []
    _, _, arguments = data[struct.calcsize("i") :].partition(b"\0")
    entries = arguments.lstrip(b"\0").split(b"\0", argc)
    return entries[:argc] if len(entries) > argc else []


def process_argv(pid: int) -> list[bytes]:
    if sys.platform == "darwin":
        return darwin_argv(pid)
    try:
        return (
            Path(f"/proc/{pid}/cmdline").read_bytes().removesuffix(b"\0").split(b"\0")
        )
    except FileNotFoundError, ProcessLookupError, PermissionError:
        # Processes can exit after pgrep, or belong to a different user.
        return []


def _from_snapshot(path: bytes, roots: tuple[bytes, ...]) -> bool:
    return path.startswith(b"/") and os.path.normpath(path).startswith(roots)


def _beam_uses_snapshot(arguments: list[bytes], roots: tuple[bytes, ...]) -> bool:
    # The snapshot launcher supplies the package ebin directories to -pa.
    for index, argument in enumerate(arguments[:-1]):
        if argument == b"-extra":
            return False
        if argument == b"-pa" and _from_snapshot(arguments[index + 1], roots):
            return True
    return False


def _python_uses_snapshot(arguments: list[bytes], roots: tuple[bytes, ...]) -> bool:
    # Named Python interpreters use an albedo-<role> symlink. The script
    # immediately follows -u, or is the first argument.
    if arguments and arguments[0] == b"-u":
        arguments = arguments[1:]
    return bool(arguments and _from_snapshot(arguments[0], roots))


def uses_snapshot(argv: Sequence[bytes], roots: tuple[bytes, ...]) -> bool:
    if not argv:
        return False
    command, *arguments = argv
    if _from_snapshot(command, roots):
        return True

    executable = command.rsplit(b"/", 1)[-1]
    if executable == b"beam.smp":
        return _beam_uses_snapshot(arguments, roots)
    if executable in (b"sh", b"bash", b"dash", b"zsh"):
        return bool(arguments and _from_snapshot(arguments[0], roots))
    if executable.lower().startswith(b"python") or executable.startswith(b"albedo-"):
        return _python_uses_snapshot(arguments, roots)
    return False


def main() -> None:
    root = os.path.normpath(Path(sys.argv[1]).absolute())
    roots = tuple(
        os.fsencode(path.rstrip("/") + "/")
        for path in (root, str(Path(root).resolve()))
    )
    for value in sys.argv[2:]:
        pid = int(value)
        if uses_snapshot(process_argv(pid), roots):
            print(pid)


if __name__ == "__main__":
    main()
