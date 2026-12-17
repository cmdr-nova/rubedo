"""Shared RFC 6455 stdlib WebSocket test client for daemon end-to-end suites,
and a client of the daemon's ``GET /events`` socket built on it."""

import base64
import contextlib
import hashlib
import json
import secrets
import socket
import struct
import urllib.parse
from collections.abc import Mapping
from types import TracebackType
from typing import Any, Self

from wait import Deadline

_WEBSOCKET_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
DEFAULT_MAX_BYTES = 1048576


class SocketClosed(AssertionError):
    """The WebSocket closed: a close frame, or the connection's end."""


def accept_key(key: str) -> str:
    """The Sec-WebSocket-Accept a server must answer for ``key`` (RFC 6455 4.2.2)."""
    return base64.b64encode(
        hashlib.sha1((key + _WEBSOCKET_GUID).encode(), usedforsecurity=False).digest()
    ).decode()


class WebSocketClient:
    """A masked stdlib RFC 6455 client for authenticated daemon WebSockets."""

    def __init__(
        self,
        app: Any,
        path: str,
        *,
        timeout: float = 20,
        params: Mapping[str, object] | None = None,
        receive_buffer: int | None = None,
    ) -> None:
        address = urllib.parse.urlsplit(app.base)
        assert address.hostname is not None and address.port is not None, (
            f"missing host or port in base URL: {app.base!r}"
        )
        self._closed = False
        self.socket = socket.socket()
        if receive_buffer is not None:
            # Set before connecting, so the window the peer sees is small.
            self.socket.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, receive_buffer)
        self.socket.settimeout(timeout)
        try:
            self.socket.connect((address.hostname, address.port))
        except BaseException:
            self.socket.close()
            raise
        self.reader = self.socket.makefile("rb")
        target = path
        if params:
            query = urllib.parse.urlencode(params)
            if query:
                separator = "&" if "?" in target else "?"
                target = f"{target}{separator}{query}"
        key = base64.b64encode(secrets.token_bytes(16)).decode()
        try:
            self.socket.sendall(
                (
                    f"GET {target} HTTP/1.1\r\nHost: {address.netloc}\r\n"
                    "Connection: Upgrade\r\nUpgrade: websocket\r\n"
                    f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
                    f"Authorization: Bearer {app.connection['token']}\r\n\r\n"
                ).encode()
            )
            status = self.reader.readline()
            if b" 101 " not in status:
                raise AssertionError(f"WebSocket upgrade failed: {status!r}")
            headers: dict[str, str] = {}
            while (line := self.reader.readline()) not in (b"\r\n", b""):
                name, value = line.decode().split(":", 1)
                headers[name.lower()] = value.strip()
            expected = base64.b64encode(
                hashlib.sha1(
                    (key + _WEBSOCKET_GUID).encode(), usedforsecurity=False
                ).digest()
            ).decode()
            if headers.get("sec-websocket-accept") != expected:
                raise AssertionError(f"bad WebSocket accept: {headers}")
        except BaseException:
            self.close()
            raise

    @classmethod
    def adopt(cls, connection: socket.socket, reader: Any) -> WebSocketClient:
        """A client on a socket whose upgrade the caller already completed."""
        client = cls.__new__(cls)
        client._closed = False
        client.socket = connection
        client.reader = reader
        return client

    def __enter__(self) -> Self:
        return self

    def __exit__(
        self,
        _exc_type: type[BaseException] | None,
        _exc: BaseException | None,
        _traceback: TracebackType | None,
    ) -> None:
        self.close()

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        for resource in (self.reader, self.socket):
            with contextlib.suppress(OSError):
                resource.close()

    def frame(self, opcode: int, payload: bytes) -> None:
        mask = secrets.token_bytes(4)
        size = len(payload)
        header = bytes([0x80 | opcode])
        if size < 126:
            header += bytes([0x80 | size])
        elif size < 65536:
            header += bytes([0x80 | 126]) + struct.pack("!H", size)
        else:
            header += bytes([0x80 | 127]) + struct.pack("!Q", size)
        self.socket.sendall(
            header
            + mask
            + bytes(value ^ mask[i % 4] for i, value in enumerate(payload))
        )

    def send_json(self, **message: object) -> None:
        self.frame(1, json.dumps(message).encode("utf-8"))

    def send_text(self, text: str | None = None, /, **message: object) -> None:
        if text is not None:
            if message:
                raise TypeError(
                    "send_text accepts either a text string or JSON keyword fields"
                )
            self.frame(1, text.encode("utf-8"))
            return
        self.send_json(**message)

    def send_bytes(self, data: bytes) -> None:
        self.frame(2, data)

    def read_exact(self, size: int, deadline: Deadline | None) -> bytes:
        data = bytearray()
        try:
            while len(data) < size:
                if deadline is not None:
                    remaining = deadline.remaining()
                    if not remaining:
                        raise TimeoutError("WebSocket read deadline exceeded")
                    self.socket.settimeout(remaining)
                chunk = self.reader.read1(size - len(data))
                if not chunk:
                    raise SocketClosed("WebSocket closed before a complete frame")
                data.extend(chunk)
        except ConnectionResetError as reset:
            raise SocketClosed("WebSocket reset") from reset
        return bytes(data)

    def _read_frame(
        self,
        deadline: Deadline | None,
        max_frame_bytes: int | None = None,
    ) -> tuple[bool, int, bytes]:
        while True:
            flags, length = self.read_exact(2, deadline)
            opcode = flags & 15
            if length & 128:
                raise AssertionError("server sent a masked frame")
            if length == 126:
                length = struct.unpack("!H", self.read_exact(2, deadline))[0]
            elif length == 127:
                length = struct.unpack("!Q", self.read_exact(8, deadline))[0]
            if max_frame_bytes is not None and length > max_frame_bytes:
                raise AssertionError(
                    f"WebSocket frame exceeded {max_frame_bytes} bytes"
                )
            payload = self.read_exact(length, deadline)
            if opcode == 9:
                self.frame(10, payload)
                continue
            if opcode == 10:
                continue
            return bool(flags & 128), opcode, payload

    def receive_frame(
        self,
        timeout: float | Deadline | None = None,
        max_frame_bytes: int | None = None,
    ) -> tuple[int, bytes]:
        deadline = Deadline(timeout) if isinstance(timeout, int | float) else timeout
        previous = self.socket.gettimeout()
        try:
            _, opcode, payload = self._read_frame(deadline, max_frame_bytes)
            return opcode, payload
        finally:
            if deadline is not None:
                self.socket.settimeout(previous)

    def receive_json(
        self,
        max_message_bytes: int = DEFAULT_MAX_BYTES,
        timeout: float | Deadline | None = None,
    ) -> Any:
        deadline = Deadline(timeout) if isinstance(timeout, int | float) else timeout
        previous = self.socket.gettimeout()
        try:
            return self._receive_json(max_message_bytes, deadline)
        finally:
            if deadline is not None:
                self.socket.settimeout(previous)

    def _receive_json(self, max_message_bytes: int, deadline: Deadline | None) -> Any:
        message = bytearray()
        started = False
        while True:
            fin, opcode, payload = self._read_frame(
                deadline, max_frame_bytes=max_message_bytes
            )
            if opcode == 8:
                raise SocketClosed(f"WebSocket closed: {payload!r}")
            if (
                opcode not in (0, 1)
                or (started and opcode != 0)
                or (not started and opcode != 1)
            ):
                raise AssertionError(f"unexpected opcode {opcode}")
            message.extend(payload)
            if len(message) > max_message_bytes:
                raise AssertionError(
                    f"WebSocket message exceeded {max_message_bytes} bytes"
                )
            if fin:
                return json.loads(message)
            started = True


class EventSocket(WebSocketClient):
    """The daemon's multiplexed ``GET /events`` socket (docs/openapi.yaml
    ``getEvents``): keyed session and session-list follows."""

    def __init__(
        self, app: Any, *, timeout: float = 20, receive_buffer: int | None = None
    ) -> None:
        super().__init__(app, "/events", timeout=timeout, receive_buffer=receive_buffer)

    def follow_session(
        self,
        key: str,
        session_id: str,
        *,
        after: tuple[str, int] | None = None,
        tail: int | None = None,
    ) -> None:
        """Follow one session, resuming after ``(generation, sequence)``."""
        command: dict[str, object] = {
            "key": key,
            "type": "session",
            "session_id": session_id,
        }
        if after is not None:
            command["after_generation"], command["after_seq"] = after
        if tail is not None:
            command["tail"] = tail
        self.send_json(**command)

    def follow_sessions(self, key: str, scope: str = "all") -> None:
        """Follow the session list."""
        self.send_json(key=key, type="sessions", scope=scope)

    def next_batch(self, key: str, timeout: float | None = None) -> Any:
        """The next batch for ``key``, or None once its follow ends or the
        socket closes. A refused follow raises; frames for other keys and
        keepalives are skipped."""
        while True:
            try:
                reply = self.receive_json(timeout=timeout)
            except SocketClosed:
                return None
            if reply.get("key") != key:
                continue
            if "failure" in reply:
                raise AssertionError(f"follow {key} refused: {reply['failure']}")
            if reply.get("end"):
                return None
            return reply["batch"]

    def batch(self, key: str, timeout: float | None = None) -> Any:
        """The next batch for ``key``; the follow must still be open."""
        batch = self.next_batch(key, timeout)
        if batch is None:
            raise AssertionError(f"follow {key} ended while the client waited")
        return batch


def session_batch(
    app: Any,
    session_id: str,
    *,
    after: tuple[str, int] | None = None,
    tail: int | None = None,
) -> Any:
    """The first batch of a new follow of one session."""
    with EventSocket(app) as events:
        events.follow_session("session", session_id, after=after, tail=tail)
        return events.batch("session")
