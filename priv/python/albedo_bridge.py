"""Copy a detached kernel's frames between this process's stdio and its socket.

    albedo_bridge.py start <run_dir> <modules-json>
    albedo_bridge.py attach <run_dir>
    albedo_bridge.py launch <run_dir> <modules-json>
    albedo_bridge.py --frame

`--frame` takes the same arguments from its first stdin frame instead,
`{"bridge": {"argv": [...], "cwd": dir}}`, and starts in `cwd` (exit status 4
when it is no directory): the remote form, so the daemon's ssh command line
never carries a path or the module list.

The daemon talks to this process as it once talked to the kernel itself, over
4-byte-length-framed stdio, and writes the attach frame first. `start` reads
that frame to learn the kernel's token, starts the albedo_kernel.py beside this
file in its own session (the token travels over the kernel's stdin, never
argv), and waits for its socket; `attach` connects to a kernel that is already running. Either way this
process announces the bundle it runs from, then copies bytes both ways until
one side closes. Killing it never touches the kernel.

`launch` only starts the kernel, its token read as one stdin line, and exits 0
once the socket answers: a local daemon connects to that socket itself, so no
bridge stays running beside a local kernel.

Exit status 3 means no kernel is there to attach to, so the daemon can tell a
kernel that is gone from a connection that merely dropped.
"""

from __future__ import annotations

import contextlib
import errno
import json
import os
import socket
import subprocess
import sys
import threading
import time
from collections.abc import Callable

import albedo_bundle
import albedo_link

GONE = 3
NO_FOLDER = 4
# A kernel that is still alive gets this long to bind its socket: local startup
# takes ~70 ms, but a remote host's scheduler or disk can be far slower, and a
# kernel that exits fails at once instead.
START_TIMEOUT = 120.0


def connect(run_dir: str) -> socket.socket | None:
    """The kernel's socket, or None when nothing listens there."""
    connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        os.chdir(run_dir)
        connection.connect(albedo_link.SOCKET)
        return connection
    except OSError as error:
        connection.close()
        if error.errno in (errno.ENOENT, errno.ECONNREFUSED, errno.ENOTDIR):
            return None
        raise


KERNEL = os.path.join(os.path.dirname(os.path.abspath(__file__)), "albedo_kernel.py")


def start(run_dir: str, modules: str, token: str) -> socket.socket:
    os.makedirs(run_dir, mode=0o700, exist_ok=True)
    with open(os.path.join(run_dir, "kernel.log"), "ab") as log:
        kernel = subprocess.Popen(
            [sys.executable, "-u", KERNEL, "--run", run_dir, modules],
            stdin=subprocess.PIPE,
            stdout=subprocess.DEVNULL,
            stderr=log,
            start_new_session=True,
            close_fds=True,
        )
    assert kernel.stdin is not None
    # A kernel that already exited closed this pipe; the loop below reports it.
    with contextlib.suppress(BrokenPipeError), kernel.stdin:
        kernel.stdin.write(token.encode() + b"\n")
    deadline = time.monotonic() + START_TIMEOUT
    while time.monotonic() < deadline:
        connection = connect(run_dir)
        if connection is not None:
            return connection
        status = kernel.poll()
        if status is not None:
            try:
                detail = (
                    open(os.path.join(run_dir, "kernel.log"), encoding="utf-8")
                    .read()
                    .strip()
                )
            except OSError:
                detail = "no kernel log"
            sys.stderr.write(
                f"albedo_bridge: kernel exited with status {status}: {detail}\n"
            )
            sys.exit(GONE)
        time.sleep(0.02)
    sys.stderr.write(
        f"albedo_bridge: kernel did not start within {START_TIMEOUT:.0f}s "
        f"(see {run_dir}/kernel.log)\n"
    )
    sys.exit(GONE)


def stdin(size: int) -> bytes:
    return os.read(0, size)


def stdout(data: bytes) -> int:
    return os.write(1, data)


def pump(source: Callable[[int], bytes], sink: Callable[[bytes], int | None]) -> None:
    try:
        while data := source(65536):
            albedo_link.write_all(sink, data)
    except OSError:
        pass
    os._exit(0)


def framed() -> list[str]:
    """The arguments a remote daemon sent as the first frame."""
    first = albedo_link.read_frame(stdin)
    spec = first.get("bridge") if isinstance(first, dict) else None
    argv = spec.get("argv") if isinstance(spec, dict) else None
    if not isinstance(argv, list) or not all(isinstance(a, str) for a in argv):
        sys.exit(2)
    cwd = spec.get("cwd") if isinstance(spec, dict) else None
    if isinstance(cwd, str):
        try:
            os.chdir(cwd)
        except OSError:
            sys.exit(NO_FOLDER)
    return [sys.argv[0], *argv]


def spare() -> None:
    """Keep a detached fresh interpreter until one adoption or owner EOF."""
    script = os.path.join(os.path.dirname(KERNEL), "albedo_spare.py")
    child = subprocess.Popen(
        [sys.executable, "-u", script, os.environ.get("ALBEDO_HOME", "")],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=sys.stderr,
        start_new_session=True,
        close_fds=True,
    )
    adopted = False
    try:
        assert child.stdout is not None and child.stdin is not None
        ready = child.stdout.readline(65536)
        if not ready or not isinstance(json.loads(ready).get("ready"), str):
            raise RuntimeError("spare exited before imports completed")
        sys.stdout.buffer.write(ready)
        sys.stdout.buffer.flush()
        line = sys.stdin.buffer.readline(1024 * 1024 + 1)
        if not line:
            return
        spec = json.loads(line)
        os.makedirs(spec["run_dir"], mode=0o700, exist_ok=True)
        spec["environment"] = dict(os.environ)
        child.stdin.write((json.dumps(spec) + "\n").encode())
        child.stdin.close()
        deadline = time.monotonic() + START_TIMEOUT
        while time.monotonic() < deadline:
            connection = connect(spec["run_dir"])
            if connection is not None:
                connection.close()
                adopted = True
                print(json.dumps({"adopted": True}), flush=True)
                return
            if child.poll() is not None:
                raise RuntimeError("spare exited during adoption")
            time.sleep(0.001)
        raise RuntimeError("spare adoption timed out")
    finally:
        if not adopted:
            with contextlib.suppress(ProcessLookupError):
                child.kill()
            child.wait()


def main(argv: list[str]) -> None:
    if argv[1:2] == ["spare"]:
        spare()
        return
    if argv[1:] == ["--frame"]:
        argv = framed()
    mode, run_dir = argv[1], argv[2]
    if mode == "launch":
        start(run_dir, argv[3], sys.stdin.readline().strip()).close()
        return
    if mode == "start":
        attach = albedo_link.read_frame(stdin)
        if not isinstance(attach, dict) or not isinstance(attach.get("attach"), dict):
            sys.exit(2)
        token = attach["attach"].get("token")
        if not isinstance(token, str):
            sys.exit(2)
        connection = start(run_dir, argv[3], token)
        first = albedo_link.encode(attach)
    else:
        found = connect(run_dir)
        if found is None:
            sys.exit(GONE)
        connection, first = found, None
    albedo_link.write_frame(
        stdout, albedo_link.encode({"bridge": {"bundle": albedo_bundle.digest()}})
    )
    if first is not None:
        albedo_link.write_frame(connection.send, first)
    threading.Thread(target=pump, args=(stdin, connection.send), daemon=True).start()
    pump(connection.recv, stdout)


if __name__ == "__main__":
    main(sys.argv)
