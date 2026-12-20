"""Spawn and pipe the subprocesses behind local run jobs."""

import asyncio
import contextlib
import functools
import os
import sys
from pathlib import Path
from typing import Literal, override
lazy import shutil

from albedo_api import RETAIN, OutputCapture

NICENESS = 10

# How a job is scheduled: "low" yields to the person at the machine; "normal"
# runs as the kernel does, for timing-sensitive work.
type Priority = Literal["low", "normal"]
PRIORITIES: tuple[Priority, ...] = ("low", "normal")


@functools.cache
def _taskpolicy() -> str | None:
    # macOS runs utility-QoS work below the interface, so a busy swarm yields,
    # but it also coarsens the work's timers: a 4 ms sleep takes about 15.
    return shutil.which("taskpolicy") if sys.platform == "darwin" else None


class Outlet:
    """A job's stdout on its way to other jobs' stdin, and the first RETAIN
    bytes kept for a pipe attached after they were written."""

    def __init__(self) -> None:
        self.feeds: list[Feed] = []
        self.closed = False  # stdout ended; feeds get EOF
        self.reading: asyncio.ReadTransport | None = None
        self.held: set[Feed] = set()  # readers whose stdin is full
        self.data = bytearray()  # the first RETAIN bytes of stdout
        self.seen = 0  # stdout bytes written so far

    def write(self, data: bytes) -> None:
        self.seen += len(data)
        room = RETAIN - len(self.data)
        if room > 0:
            self.data += data[:room]
        for feed in self.feeds:
            feed.write(data)

    def connect(self, transport: asyncio.SubprocessTransport) -> None:
        pipe = transport.get_pipe_transport(1)
        assert isinstance(pipe, asyncio.ReadTransport)
        self.reading = pipe

    def reader(self) -> Feed:
        feed = Feed(self, bytes(self.data))
        self.feeds.append(feed)
        if self.closed:
            feed.end()
        return feed

    def close(self) -> None:
        if not self.closed:
            self.closed = True
            for feed in self.feeds:
                feed.end()

    def cut(self) -> None:
        """Stop reading the program's output once nothing wants it, so its
        next write fails the way it would into a closed shell pipe."""
        if self.reading is not None and not self.reading.is_closing():
            self.reading.close()

    def hold(self, feed: Feed) -> None:
        self.held.add(feed)
        if self.reading is not None:
            self.reading.pause_reading()

    def release(self, feed: Feed) -> None:
        self.held.discard(feed)
        if not self.held and self.reading is not None and not self.reading.is_closing():
            self.reading.resume_reading()


class Feed:
    """One job's stdout into another's stdin, the way a shell pipe carries it:
    bytes wait until the reader starts, a full reader pauses the writer, and
    once every reader has stopped, the writer's next write fails (SIGPIPE)."""

    def __init__(self, outlet: Outlet, retained: bytes) -> None:
        self.outlet = outlet
        self.pending = bytearray(retained)
        self.pipe: asyncio.WriteTransport | None = None
        self.ended = False
        self.broken = False

    def write(self, data: bytes) -> None:
        if self.broken:
            return
        if self.pipe is None:
            self.pending.extend(data)
        else:
            self.pipe.write(data)

    def end(self) -> None:
        self.ended = True
        if self.pipe is not None and not self.pipe.is_closing():
            self.pipe.close()

    def connect(self, pipe: asyncio.WriteTransport) -> None:
        self.pipe = pipe
        pipe.write(self.pending.take_bytes())
        if self.ended:
            pipe.close()

    def pause(self) -> None:
        self.outlet.hold(self)

    def resume(self) -> None:
        self.outlet.release(self)

    def lost(self) -> None:
        """The reader's stdin closed before the writer's output ended."""
        self.resume()
        if self.ended or self.broken:
            return
        self.broken = True
        if all(feed.broken for feed in self.outlet.feeds):
            self.outlet.cut()


class Command(asyncio.SubprocessProtocol):
    """Separate command exit from pipe EOF, without a timer per running job."""

    def __init__(
        self,
        loop: asyncio.AbstractEventLoop,
        capture: OutputCapture,
        outlet: Outlet,
        feed: Feed | None,
    ) -> None:
        self.capture = capture
        self.outlet = outlet
        self.feed = feed  # what fills this program's stdin, if a job does
        self.exited: asyncio.Future[int] = loop.create_future()
        self.drained: asyncio.Future[None] = loop.create_future()
        self.open_output = {1, 2}  # stdout and stderr pipes still open
        self.transport: asyncio.SubprocessTransport
        self.pid: int

    @override
    def connection_made(self, transport: asyncio.BaseTransport) -> None:
        assert isinstance(transport, asyncio.SubprocessTransport)
        self.transport = transport
        self.pid = self.transport.get_pid()
        self.outlet.connect(transport)

    @property
    def returncode(self) -> int | None:
        return self.transport.get_returncode()

    def close(self) -> None:
        self.transport.close()

    @override
    def pipe_data_received(self, fd: int, data: bytes) -> None:
        # Capture is bounded and synchronous; no unbounded reader queue.
        self.capture.write_bytes(data)
        if fd == 1:
            self.outlet.write(data)

    @override
    def pipe_connection_lost(self, fd: int, exc: Exception | None) -> None:
        if fd == 0:
            if self.feed is not None:
                self.feed.lost()
            return  # stdin written and closed; output is still coming
        self.open_output.discard(fd)
        if fd == 1:
            self.outlet.close()
        if not self.open_output:
            if not self.drained.done():
                self.drained.set_result(None)
            if self.exited.done():
                self.close()

    @override
    def pause_writing(self) -> None:
        if self.feed is not None:
            self.feed.pause()

    @override
    def resume_writing(self) -> None:
        if self.feed is not None:
            self.feed.resume()

    @override
    def process_exited(self) -> None:
        code = self.returncode
        assert code is not None
        self.exited.set_result(code)
        if self.drained.done():
            self.close()


Data = str | bytes | os.PathLike[str]


async def spawn(
    loop: asyncio.AbstractEventLoop,
    argv: list[str],
    capture: OutputCapture,
    *,
    cwd: str | None,
    env: dict[str, str] | None,
    stdin: Data | None,
    outlet: Outlet,
    feed: Feed | None,
    priority: Priority = "low",
) -> Command:
    """Start argv, at a lower priority than the person at the machine unless
    `priority` is "normal", with stdin fed from text, bytes, a file, or
    another job. stdout and stderr are captured together; only stdout is
    piped to readers."""
    low = priority == "low"
    if low and (policy := _taskpolicy()) is not None:
        argv = [policy, "-c", "utility", *argv]
    with contextlib.ExitStack() as stack:
        file = (
            stack.enter_context(await asyncio.to_thread(Path(stdin).open, "rb"))
            if isinstance(stdin, os.PathLike)
            else None
        )
        piped = stdin is not None or feed is not None
        source = file or (
            asyncio.subprocess.PIPE if piped else asyncio.subprocess.DEVNULL
        )
        _, process = await loop.subprocess_exec(
            lambda: Command(loop, capture, outlet, feed),
            *argv,
            stdin=source,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
            cwd=cwd,
            env=env,
            start_new_session=True,
            preexec_fn=_lower_priority if low else None,
        )
    pipe = process.transport.get_pipe_transport(0)
    if isinstance(pipe, asyncio.WriteTransport):
        if feed is not None:
            feed.connect(pipe)
        elif isinstance(stdin, (str, bytes)):
            pipe.write(stdin.encode() if isinstance(stdin, str) else stdin)
            pipe.close()
    return process


def _lower_priority() -> None:
    with contextlib.suppress(OSError):
        os.nice(NICENESS)
