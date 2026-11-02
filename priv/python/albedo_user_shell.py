"""One human command: no TTY, no kernel, bounded sanitized packet output.

The BEAM port owns our stdin. EOF ends the entire command group, including on
an unclean daemon death. One acknowledged frame at a time bounds pipe/mailboxes.
"""

from __future__ import annotations

import asyncio
import codecs
import json
import os
from pathlib import Path
import pwd
import re
import select
import struct
import subprocess
import sys
import threading

import albedo_proc

CAP = 16 * 1024 * 1024
# Each frame waits for the daemon to store it, so a frame takes everything
# the pipe holds, up to this much: in 16 KiB reads a 16 MiB capture was a
# thousand round trips, most of its time under load.
FRAME = 256 * 1024


def read_exact(size: int) -> bytes:
    parts = bytearray()
    while len(parts) < size:
        chunk = os.read(0, size - len(parts))
        if not chunk:
            break
        parts.extend(chunk)
    return bytes(parts)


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
        self.state = "text"

    def feed(self, data: bytes, final: bool = False) -> str:
        text = self.decoder.decode(data, final)
        kept = []
        at, end = 0, len(text)
        while at < end:
            if self.state == "text":
                plain = self.PLAIN.match(text, at)
                if plain:
                    kept.append(plain.group())
                    at = plain.end()
                    continue
                char = text[at]
                n = ord(char)
                if char == "\x1b":
                    self.state = "esc"
                elif n == 0x9B:
                    self.state = "csi"
                elif n in (0x90, 0x98, 0x9D, 0x9E, 0x9F):
                    self.state = "string"
            elif self.state == "esc":
                char = text[at]
                self.state = (
                    "csi" if char == "[" else "string" if char in "]PX^_" else "text"
                )
            elif self.state == "csi":
                found = self.CSI_END.search(text, at)
                if not found:
                    break
                at = found.start()
                self.state = "text"
            elif self.state == "string":
                found = self.STRING_END.search(text, at)
                if not found:
                    break
                at = found.start()
                self.state = "string_esc" if text[at] == "\x1b" else "text"
            else:
                self.state = "text" if text[at] == "\\" else "string"
            at += 1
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


def main() -> None:
    initial = packet()
    if initial is None:
        return
    config = json.loads(initial)
    ack = threading.Event()
    disconnected = threading.Event()
    cancelled = threading.Event()
    lock = threading.Lock()
    child: subprocess.Popen[bytes] | None = None
    group: albedo_proc.Group | None = None
    cleanup_error: str | None = None

    def end_group() -> None:
        nonlocal group, cleanup_error
        with lock:
            if group is not None:
                ending = asyncio.run(albedo_proc.terminate([group]))[0]
                if ending.gone:
                    group = None
                else:
                    cleanup_error = ending.report()

    def controls() -> None:
        try:
            while (data := packet()) is not None:
                if data == b"stop":
                    cancelled.set()
                    end_group()
                elif data == b"ack":
                    ack.set()
        except (OSError, EOFError, ValueError):
            pass
        disconnected.set()
        cancelled.set()
        ack.set()
        end_group()

    def emit(value: dict[str, object]) -> None:
        if disconnected.is_set():
            raise BrokenPipeError
        ack.clear()
        data = json.dumps(value, ensure_ascii=False).encode()
        sys.stdout.buffer.write(struct.pack(">I", len(data)) + data)
        sys.stdout.buffer.flush()
        ack.wait()
        if disconnected.is_set():
            raise BrokenPipeError

    # Start the child before the control reader so an immediate EOF cannot race
    # group publication and leave a just-started child without cleanup.
    try:
        args, executable = shell_args(config["command"])
        child = subprocess.Popen(
            args,
            executable=executable,
            cwd=config["cwd"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        group = albedo_proc.Group(child.pid, albedo_proc.leader_token(child.pid))
        threading.Thread(target=controls, daemon=True).start()
        assert child.stdout is not None
        fd = child.stdout.fileno()
        os.set_blocking(fd, False)
        sanitizer = Sanitizer()
        captured = 0
        truncated = False

        def drain() -> tuple[bytes, bool]:
            """What the pipe holds now, up to FRAME, and whether output ended."""
            data = bytearray()
            while len(data) < FRAME:
                try:
                    chunk = os.read(fd, FRAME - len(data))
                except BlockingIOError:
                    return bytes(data), False
                if not chunk:
                    return bytes(data), True
                data.extend(chunk)
            return bytes(data), False

        def capture(data: bytes, final: bool = False) -> None:
            nonlocal captured, truncated
            text = sanitizer.feed(data, final)
            encoded = text.encode()
            kept = (
                ""
                if truncated
                else encoded[: max(0, CAP - captured)].decode("utf-8", "ignore")
            )
            dropped = len(kept.encode()) < len(encoded)
            changed = dropped and not truncated
            truncated = truncated or dropped
            captured += len(kept.encode())
            if kept or changed:
                emit({"type": "output", "text": kept, "truncated": truncated})

        output_eof = False
        while True:
            if cleanup_error is not None:
                raise RuntimeError(cleanup_error)
            if child.poll() is not None:
                # A shell may exit while a background descendant holds stdout.
                # End all descendants before bounded final draining.
                end_group()
                if cleanup_error is not None:
                    raise RuntimeError(cleanup_error)
                while True:
                    data, ended = drain()
                    if data:
                        capture(data)
                    if ended or len(data) < FRAME:
                        break
                break
            if output_eof:
                select.select([], [], [], 0.1)
                continue
            ready, _, _ = select.select([fd], [], [], 0.1)
            if ready:
                data, ended = drain()
                if data:
                    capture(data)
                # EOF does not mean the process stopped: it can close both
                # output descriptors and keep running. Keep control alive.
                output_eof = ended
        capture(b"", final=True)
        end_group()
        if cleanup_error is not None:
            raise RuntimeError(cleanup_error)
        code = child.wait()
        emit(
            {
                "type": "ended",
                "status": "cancelled" if cancelled.is_set() else "completed",
                "exit_code": code,
                "error": None,
            }
        )
    except BrokenPipeError:
        pass
    except Exception as error:
        threading.Thread(
            target=controls, daemon=True
        ).start() if child is None else None
        try:
            emit(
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
        except BrokenPipeError:
            pass
    finally:
        end_group()
        if child is not None:
            try:
                child.wait(timeout=3)
            except subprocess.TimeoutExpired:
                # The checked cleanup failure is explicit in the terminal frame;
                # never keep a supervisor stuck forever on an unsignalable child.
                pass
            if child.stdout is not None:
                child.stdout.close()


if __name__ == "__main__":
    main()
