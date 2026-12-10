"""Own helper commands until their groups are stopped and their leaders reaped.

The control byte after the request, or stdin EOF, cancels the helper. Command
creation and cancellation share a lock. Leaders remain unreaped until group
cleanup so their process group IDs cannot be reused while we signal them.
"""

import os
import signal
import subprocess
import sys
import threading
import time
from typing import IO

import albedo_proc


def _exited_unreaped(pid: int) -> bool:
    try:
        return (
            os.waitid(os.P_PID, pid, os.WEXITED | os.WNOWAIT | os.WNOHANG) is not None
        )
    except ChildProcessError:
        return True


def read_request() -> bytes:
    """Read exactly one line without buffering the subsequent control byte."""
    data = bytearray()
    while byte := os.read(sys.stdin.fileno(), 1):
        if byte == b"\n":
            break
        data.extend(byte)
    return data.take_bytes()


class Commands:
    def __init__(self, control: int | None = None) -> None:
        self._lock = threading.Lock()
        self._processes: set[subprocess.Popen[bytes]] = set()
        self._cancelled = False
        control = sys.stdin.fileno() if control is None else control
        threading.Thread(target=self._watch, args=(control,), daemon=True).start()

    def _watch(self, control: int) -> None:
        os.read(control, 1)
        try:
            self.close()
        except OSError as error:
            print(f"helper cleanup failed: {error}", flush=True)
            os._exit(125)
        os._exit(124)

    def start(
        self,
        command: str | list[str],
        *,
        cwd: str | None,
        stdin: IO[bytes],
        stdout: IO[bytes],
        stderr: IO[bytes] | int,
    ) -> subprocess.Popen[bytes]:
        with self._lock:
            if self._cancelled:
                raise RuntimeError("helper cancelled")
            process = subprocess.Popen(  # noqa: S603  # runs caller-supplied helper command
                command,
                shell=isinstance(command, str),
                cwd=cwd,
                stdin=stdin,
                stdout=stdout,
                stderr=stderr,
                start_new_session=True,
            )
            self._processes.add(process)
            return process

    def wait(self, process: subprocess.Popen[bytes], timeout: float) -> None:
        deadline = time.monotonic() + timeout
        while True:
            # WNOWAIT pins the leader even after it exits, including while
            # descendants remain in its group. Popen.wait would reap it.
            if _exited_unreaped(process.pid):
                return
            if time.monotonic() >= deadline:
                raise subprocess.TimeoutExpired(process.args, timeout)
            time.sleep(0.01)

    def finish(self, process: subprocess.Popen[bytes]) -> None:
        with self._lock:
            if process not in self._processes:
                return
            stop(process.pid)
            self._settle(process)
            self._processes.remove(process)

    def close(self) -> None:
        with self._lock:
            self._cancelled = True
            for process in self._processes:
                stop(process.pid)
            for process in self._processes:
                self._settle(process)
            self._processes.clear()

    @staticmethod
    def _settle(process: subprocess.Popen[bytes]) -> None:
        await_stopped(process.pid)
        process.wait(timeout=2)


def stop(group: int) -> None:
    """Kill a command's group. A group that is already gone needs nothing."""
    try:
        os.killpg(group, signal.SIGKILL)
    except ProcessLookupError:
        pass
    except PermissionError:
        # Darwin returns EPERM when only the un-reaped zombie leader remains.
        if sys.platform != "darwin" or albedo_proc.live_members(group) != []:
            raise


def await_stopped(group: int) -> None:
    """Wait until a killed group has no live member.

    Where the process table cannot be read there is nothing to wait on, and
    the kill already sent is all this can do.
    """
    deadline = time.monotonic() + 2
    while albedo_proc.live_members(group):
        if time.monotonic() >= deadline:
            raise OSError(f"command group {group} did not stop")
        time.sleep(0.01)


def main(control: int, argv: list[str]) -> None:
    """Pass a protocol's stdio through while owning the child process group."""
    commands = Commands(control)
    process = commands.start(
        argv,
        cwd=None,
        stdin=sys.stdin.buffer,
        stdout=sys.stdout.buffer,
        stderr=sys.stderr.buffer,
    )
    try:
        os.waitid(os.P_PID, process.pid, os.WEXITED | os.WNOWAIT)
    except ChildProcessError:
        # The control thread closed the process after the host disappeared.
        return
    finally:
        commands.finish(process)


if __name__ == "__main__":
    main(int(sys.argv[1]), sys.argv[2:])
