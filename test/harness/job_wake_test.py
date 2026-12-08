"""A post the daemon broke off, a job finishing while a notice posts, and reading a
posted notice's result are races the daemon E2E wake test cannot reliably force."""

import json
import os
import select
import struct
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable, Generator, Mapping, Sequence
from contextlib import closing, contextmanager
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]
KERNEL = ROOT / "python" / "albedo_kernel.py"

sys.path.insert(0, str(ROOT / "test"))
import scratch  # noqa: E402

# Temporary workspaces and homes go under this run's scratch directory, which
# is removed at exit.
scratch.claim("harness")
MAX_FRAME = 8 * 1024 * 1024
RETRY_WINDOW = 3.2  # NOTICE_RETRY plus slack; must not mistake a retry for silence


class Owner:
    """A minimal owner that answers host calls and buffers every other frame."""

    def __init__(
        self, modules: Sequence[str], env: Mapping[str, str] | None = None
    ) -> None:
        self.workspace = tempfile.mkdtemp(prefix="albedo-wake-")
        environment = dict(os.environ)
        environment.update(env or {})
        self.process = subprocess.Popen(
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

    def expect_no_call(self, method: str, window: float = RETRY_WINDOW) -> None:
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


@contextmanager
def run_owner() -> Generator[Owner]:
    """A ready kernel with the run plugin."""
    with closing(Owner(["run"])) as owner:
        assert owner.wait_for(lambda f: f.get("type") == "ready")["type"] == "ready"
        yield owner


def start_job(owner: Owner, *argv: str) -> Any:
    reply = owner.invoke("j1", name="run", args=list(argv))
    assert reply["ok"]
    return reply["handle"]


def wait_job_done(owner: Owner) -> dict[str, Any]:
    """Wait on the raw completion frame; awaiting the job would retire the wake."""
    start = owner.wait_for(lambda f: f.get("type") == "job_start")
    done = owner.wait_for(
        lambda f: f.get("type") == "job" and f.get("id") == start["id"]
    )
    return done


def reply(owner: Owner, frame: dict[str, Any], value: Any) -> None:
    owner.send({"type": "reply", "id": frame["id"], "value": value})


def posted(owner: Owner, timeout: float = 10.0) -> dict[str, Any]:
    return owner.wait_for(
        lambda f: f.get("type") == "call" and f.get("method") == "jobs.completed",
        timeout=timeout,
    )


def test_a_post_cut_off_is_retried_under_its_key_and_a_refusal_gives_up() -> None:
    with run_owner() as owner:
        start_job(owner, "echo", "retry-echo")
        wait_job_done(owner)
        first = posted(owner)
        reply(
            owner,
            first,
            {
                "ok": False,
                "code": "unknown",
                "message": "albedo restarted while this call ran",
            },
        )
        # It may have been stored already: the retry posts under the same key.
        retry = posted(owner, timeout=RETRY_WINDOW)
        assert retry["args"]["key"] == first["args"]["key"]
        reply(
            owner, retry, {"ok": False, "code": "unavailable", "message": "no session"}
        )
        owner.expect_no_call("jobs.completed")


def test_a_job_finishing_while_a_notice_posts_gets_the_next_one() -> None:
    with run_owner() as owner:
        start_job(owner, "echo", "first-echo")
        wait_job_done(owner)
        first = posted(owner)
        assert len(first["args"]["jobs"]) == 1
        start_job(owner, "echo", "second-echo")
        wait_job_done(owner)
        reply(owner, first, {"ok": True, "value": None})
        second = posted(owner)
        assert len(second["args"]["jobs"]) == 1
        assert "second-echo" in second["args"]["display"]
        assert second["args"]["key"] != first["args"]["key"]
        reply(owner, second, {"ok": True, "value": None})
        owner.expect_no_call("jobs.completed")


def test_reading_the_result_withdraws_its_notice() -> None:
    with run_owner() as owner:
        handle = start_job(owner, "echo", "read-echo")
        wait_job_done(owner)
        notice = posted(owner)
        reply(owner, notice, {"ok": True, "value": None})
        tail = owner.invoke("t1", target={"handle": handle}, name="tail")
        assert "read-echo" in tail["value"]
        withdrawn = owner.wait_for(
            lambda f: f.get("type") == "call" and f.get("method") == "jobs.withdraw"
        )
        assert withdrawn["args"]["keys"] == [notice["args"]["key"]]
        reply(owner, withdrawn, {"ok": True, "value": None})
