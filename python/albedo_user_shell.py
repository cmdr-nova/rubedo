"""One human command: no TTY, no kernel, bounded sanitized packet output.

The BEAM port owns our stdin. EOF ends the entire command group, including on
an unclean daemon death. One acknowledged frame at a time bounds pipe/mailboxes.
"""

import asyncio
import codecs
import contextlib
import json
import os
import pwd
import re
import select
import struct
import subprocess
import sys
import threading
from pathlib import Path
from typing import Literal

import albedo_layout
lazy import albedo_proc

albedo_layout.add_import_roots(albedo_layout.RUNTIME_ROOTS)

CAP = 16 * 1024 * 1024
# Each frame waits for the daemon to store it. Output read while one is
# stored waits for the next, up to this much; past it, reading stops until
# the stored frame is acknowledged.
FRAME = 1024 * 1024


def read_exact(size: int) -> bytes:
    parts = bytearray()
    while len(parts) < size:
        chunk = os.read(0, size - len(parts))
        if not chunk:
            break
        parts.extend(chunk)
    return parts.take_bytes()


def packet() -> bytes | None:
    header = read_exact(4)
    if not header:
        return None
    if len(header) != 4:
        raise EOFError("incomplete shell control frame")
    size = struct.unpack(">I", header)[0]
    if size > 262144:
        raise ValueError("oversized shell control frame")
    data = read_exact(size)
    if len(data) != size:
        raise EOFError("incomplete shell control frame")
    return data


class Sanitizer:
    """Incremental UTF-8 and ECMA-48 stripping, with constant parser state.

    Text between control characters is copied in one slice, and a sequence
    is skipped to its terminator by one search: a per-character loop cost
    about 2 s of CPU for a 16 MiB capture.
    """

    PLAIN = re.compile(r"[^\x00-\x08\x0b-\x1f\x7f-\x9f]+")
    CSI_END = re.compile(r"[\x40-\x7e]")
    STRING_END = re.compile(r"[\x07\x9c\x1b]")

    def __init__(self) -> None:
        self.decoder = codecs.getincrementaldecoder("utf-8")("replace")
        self.state: Literal[
            "text", "esc", "esc_intermediate", "csi", "string", "string_esc"
        ] = "text"

    def _step_text(self, text: str, at: int, kept: list[str]) -> int:
        plain = self.PLAIN.match(text, at)
        if plain:
            kept.append(plain.group())
            return plain.end()
        char = text[at]
        n = ord(char)
        if char == "\x1b":
            self.state = "esc"
        elif n == 0x9B:
            self.state = "csi"
        elif n in (0x90, 0x98, 0x9D, 0x9E, 0x9F):
            self.state = "string"
        return at + 1

    def _step_escape(self, char: str) -> None:
        if char == "[":
            self.state = "csi"
        elif char in "]PX^_":
            self.state = "string"
        elif " " <= char <= "/":
            self.state = "esc_intermediate"
        else:
            self.state = "text"

    def _step_esc_intermediate(self, char: str) -> bool:
        # ESC intermediates can repeat before an ASCII final byte.
        if " " <= char <= "/":
            return False
        self.state = "text"
        return not "0" <= char <= "~"

    def _step_delimited(self, text: str, at: int) -> int | None:
        if self.state == "csi":
            found = self.CSI_END.search(text, at)
            if not found:
                return None
            self.state = "text"
            return found.start()
        found = self.STRING_END.search(text, at)
        if not found:
            return None
        pos = found.start()
        self.state = "string_esc" if text[pos] == "\x1b" else "text"
        return pos

    def _step_non_text(self, text: str, at: int) -> int | None:
        if self.state == "esc":
            self._step_escape(text[at])
            return at + 1
        if self.state == "esc_intermediate":
            return at if self._step_esc_intermediate(text[at]) else at + 1
        if self.state in ("csi", "string"):
            pos = self._step_delimited(text, at)
            return None if pos is None else pos + 1
        self.state = "text" if text[at] == "\\" else "string"
        return at + 1

    def feed(self, data: bytes, *, final: bool = False) -> str:
        text = self.decoder.decode(data, final)
        kept: list[str] = []
        at, end = 0, len(text)
        while at < end:
            if self.state == "text":
                at = self._step_text(text, at, kept)
                continue
            next_at = self._step_non_text(text, at)
            if next_at is None:
                break
            at = next_at
        return "".join(kept)


def shell_args(command: str) -> tuple[list[str], str]:
    shell = os.environ.get("SHELL")
    if not shell:
        try:
            shell = pwd.getpwuid(os.getuid()).pw_shell
        except KeyError:
            shell = None
    shell = shell or "/bin/sh"
    name = Path(shell).name
    if name in ("csh", "tcsh"):
        return ["-" + name, "-c", command], shell
    if name in ("nu", "nushell"):
        return [shell, "--login", "-c", command], shell
    return [shell, "-l", "-c", command], shell


class _ShellRunner:
    def __init__(self, config: dict[str, str]) -> None:
        self.config = config
        self.ack = threading.Event()
        self.disconnected = threading.Event()
        self.cancelled = threading.Event()
        self.lock = threading.Lock()
        self.child: subprocess.Popen[bytes] | None = None
        self.group: albedo_proc.Group | None = None
        self.cleanup_error: str | None = None
        # No frame is in flight until the first one is sent. The wake pipe lets
        # the read loop send waiting output as soon as the previous frame is acked.
        self.ack.set()
        self.wake_read, self.wake_write = os.pipe()
        os.set_blocking(self.wake_read, False)
        os.set_blocking(self.wake_write, False)
        self.sanitizer = Sanitizer()
        self.captured = 0
        self.truncated = False
        self.pending: list[str] = []
        self.pending_bytes = 0
        self.dirty = False

    def end_group(self) -> None:
        with self.lock:
            if self.group is not None:
                ending = asyncio.run(albedo_proc.terminate([self.group]))[0]
                if ending.gone:
                    self.group = None
                else:
                    self.cleanup_error = ending.report()

    def acknowledged(self) -> None:
        self.ack.set()
        with contextlib.suppress(BlockingIOError):
            os.write(self.wake_write, b"\0")

    def _handle_control(self, data: bytes) -> None:
        if data == b"stop":
            self.cancelled.set()
            self.end_group()
        elif data == b"ack":
            self.acknowledged()

    def controls(self) -> None:
        try:
            while (data := packet()) is not None:
                self._handle_control(data)
        except OSError, EOFError, ValueError:
            pass
        self.disconnected.set()
        self.cancelled.set()
        self.acknowledged()
        self.end_group()

    def send(self, value: dict[str, object]) -> None:
        self.ack.wait()
        if self.disconnected.is_set():
            raise BrokenPipeError
        self.ack.clear()
        data = json.dumps(value, ensure_ascii=False).encode()
        sys.stdout.buffer.write(struct.pack(">I", len(data)) + data)
        sys.stdout.buffer.flush()

    def emit(self, value: dict[str, object]) -> None:
        self.send(value)
        self.ack.wait()
        if self.disconnected.is_set():
            raise BrokenPipeError

    def drain(self, fd: int) -> tuple[bytes, bool]:
        """What the pipe holds now, up to the room left in the next frame,
        and whether output ended."""
        data = bytearray()
        room = max(1, FRAME - self.pending_bytes)
        while len(data) < room:
            try:
                chunk = os.read(fd, room - len(data))
            except BlockingIOError:
                return data.take_bytes(), False
            if not chunk:
                return data.take_bytes(), True
            data.extend(chunk)
        return data.take_bytes(), False

    def capture(self, data: bytes, *, final: bool = False) -> None:
        text = self.sanitizer.feed(data, final=final)
        encoded = text.encode()
        kept = (
            ""
            if self.truncated
            else encoded[: max(0, CAP - self.captured)].decode("utf-8", "ignore")
        )
        size = len(kept.encode())
        dropped = size < len(encoded)
        self.dirty = self.dirty or bool(kept) or (dropped and not self.truncated)
        self.truncated = self.truncated or dropped
        self.captured += size
        if kept:
            self.pending.append(kept)
            self.pending_bytes += size

    def flush(self, *, wait: bool) -> None:
        """Send waiting output when no frame is in flight, or once it is
        acknowledged if waiting."""
        if self.dirty and (wait or self.ack.is_set()):
            self.send(
                {
                    "type": "output",
                    "text": "".join(self.pending),
                    "truncated": self.truncated,
                }
            )
            self.pending.clear()
            self.pending_bytes = 0
            self.dirty = False

    def _drain_after_exit(self, fd: int) -> None:
        # A shell may exit while a background descendant holds stdout.
        # End all descendants before bounded final draining.
        self.end_group()
        if self.cleanup_error is not None:
            raise RuntimeError(self.cleanup_error)
        while True:
            data, ended = self.drain(fd)
            if data:
                self.capture(data)
            self.flush(wait=self.pending_bytes >= FRAME)
            if ended or not data:
                break

    def _pump_output(self, child: subprocess.Popen[bytes], fd: int) -> None:
        output_eof = False
        while True:
            if self.cleanup_error is not None:
                raise RuntimeError(self.cleanup_error)
            self.flush(wait=self.pending_bytes >= FRAME)
            if child.poll() is not None:
                self._drain_after_exit(fd)
                return
            watched = [self.wake_read] if output_eof else [fd, self.wake_read]
            ready, _, _ = select.select(watched, [], [], 0.1)
            if self.wake_read in ready:
                os.read(self.wake_read, 4096)
            if fd in ready:
                data, ended = self.drain(fd)
                if data:
                    self.capture(data)
                # EOF does not mean the process stopped: it can close both
                # output descriptors and keep running. Keep control alive.
                output_eof = ended

    def _execute(self) -> None:
        args, executable = shell_args(self.config["command"])
        self.child = subprocess.Popen(  # noqa: S603 -- runs user shell command via explicit argv
            args,
            executable=executable,
            cwd=self.config["cwd"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        self.group = albedo_proc.Group(
            self.child.pid, albedo_proc.leader_token(self.child.pid)
        )
        threading.Thread(target=self.controls, daemon=True).start()
        assert self.child.stdout is not None
        fd = self.child.stdout.fileno()
        os.set_blocking(fd, False)
        self._pump_output(self.child, fd)
        self.capture(b"", final=True)
        self.flush(wait=True)
        self.end_group()
        if self.cleanup_error is not None:
            raise RuntimeError(self.cleanup_error)
        code = self.child.wait()
        self.emit(
            {
                "type": "ended",
                "status": "cancelled" if self.cancelled.is_set() else "completed",
                "exit_code": code,
                "error": None,
            }
        )

    def run(self) -> None:
        # Start the child before the control reader so an immediate EOF cannot race
        # group publication and leave a just-started child without cleanup.
        try:
            self._execute()
        except BrokenPipeError:
            pass
        except Exception as error:  # noqa: BLE001 -- report child execution error as ended protocol frame
            if self.child is None:
                threading.Thread(target=self.controls, daemon=True).start()
            with contextlib.suppress(BrokenPipeError):
                self.emit(
                    {
                        "type": "ended",
                        "status": "failed",
                        "exit_code": None,
                        "error": Sanitizer()
                        .feed(str(error).encode(), final=True)
                        .encode()[:4096]
                        .decode("utf-8", "ignore"),
                    }
                )
        finally:
            self.end_group()
            if self.child is not None:
                # The checked cleanup failure is explicit in the terminal frame;
                # never keep a supervisor stuck forever on an unsignalable child.
                with contextlib.suppress(subprocess.TimeoutExpired):
                    self.child.wait(timeout=3)
                if self.child.stdout is not None:
                    self.child.stdout.close()


def main() -> None:
    initial = packet()
    if initial is None:
        return
    _ShellRunner(json.loads(initial)).run()


if __name__ == "__main__":
    main()
