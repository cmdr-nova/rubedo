"""Buffered kernel owner for job tests that wait through silent windows."""

import json
import os
import select
import struct
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable, Mapping, Sequence
from pathlib import Path
from typing import Any

import scratch

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / "python" / "albedo_kernel.py"


# Temporary workspaces and homes go under this run's scratch directory, which
# is removed at exit.
scratch.claim("harness")
MAX_FRAME = 8 * 1024 * 1024


class Owner:
    """A minimal owner that answers host calls and buffers every other frame."""

    def __init__(
        self, modules: Sequence[str], env: Mapping[str, str] | None = None
    ) -> None:
        self.workspace = tempfile.mkdtemp(prefix="albedo-wake-")
        environment = dict(os.environ)
        environment.update(env or {})
        self.process = subprocess.Popen(  # noqa: S603
            [sys.executable, "-u", str(KERNEL), json.dumps(modules)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=self.workspace,
            env=environment,
            bufsize=0,
        )
        self.buffered: list[dict[str, Any]] = []

    def close(self) -> None:
        self.send({"type": "shutdown"})
        self.process.wait(timeout=10)
        for stream in (self.process.stdin, self.process.stdout, self.process.stderr):
            assert stream is not None
            stream.close()
        self.buffered.clear()

    def send(self, message: dict[str, Any]) -> None:
        data = json.dumps(message).encode()
        assert self.process.stdin is not None
        self.process.stdin.write(struct.pack(">I", len(data)) + data)
        self.process.stdin.flush()

    def recv(self, timeout: float = 0.05) -> dict[str, Any] | None:
        """One frame, or None when the kernel stays quiet for the window.
        stdout is unbuffered: a frame read ahead into a buffer is invisible to
        select(), and would stall until the next one arrives."""
        assert self.process.stdout is not None
        ready, _, _ = select.select([self.process.stdout], [], [], timeout)
        if not ready:
            return None
        size = struct.unpack(">I", self.read_exactly(4))[0]
        assert size <= MAX_FRAME, "control frame exceeds the ceiling"
        return json.loads(self.read_exactly(size))

    def read_exactly(self, size: int) -> bytes:
        assert self.process.stdout is not None
        data = b""
        while len(data) < size:
            chunk = self.process.stdout.read(size - len(data))
            assert chunk, "kernel closed its control stream"
            data += chunk
        return data

    def wait_for(
        self, predicate: Callable[[dict[str, Any]], Any], timeout: float = 10.0
    ) -> dict[str, Any]:
        deadline = time.monotonic() + timeout
        while True:
            for index, frame in enumerate(self.buffered):
                if predicate(frame):
                    return self.buffered.pop(index)
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            frame = self.recv(timeout=remaining)
            if frame is not None:
                self.buffered.append(frame)
        raise AssertionError(
            f"no matching frame; buffered: {[f.get('type') for f in self.buffered]}"
        )

    def expect_no_call(self, method: str, window: float) -> None:
        deadline = time.monotonic() + window
        while time.monotonic() < deadline:
            try:
                frame = self.wait_for(
                    lambda f: f.get("type") == "call" and f.get("method") == method,
                    timeout=max(0.05, deadline - time.monotonic()),
                )
            except AssertionError:
                return
            raise AssertionError(f"unexpected {method} call: {frame}")

    def invoke(self, call_id: str, **frame: Any) -> dict[str, Any]:
        self.send({"type": "invoke", "id": call_id, **frame})
        while True:
            reply = self.wait_for(
                lambda f: f.get("id") == call_id and f["type"] == "invoked"
            )
            if reply.get("ok") is True or "error" in reply:
                return reply
