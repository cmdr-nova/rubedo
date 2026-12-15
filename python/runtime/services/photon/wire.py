"""The Photon protobuf wire types used by the helper and one TLS stream per RPC."""

import asyncio
import ssl
from collections.abc import AsyncGenerator, Awaitable, Callable
from contextlib import aclosing
from urllib.parse import urlsplit

import h2.config
import h2.connection
import h2.events

MAX_MESSAGE = 100 * 1024 * 1024


def varint(value: int) -> bytes:
    value &= (1 << 64) - 1
    out = bytearray()
    while value >= 128:
        out.append(128 | (value & 127))
        value >>= 7
    out.append(value)
    return out.take_bytes()


def field(tag: int, value: int | str | bytes) -> bytes:
    if isinstance(value, int):
        return varint(tag << 3) + varint(value)
    raw = value.encode() if isinstance(value, str) else value
    return varint(tag << 3 | 2) + varint(len(raw)) + raw


def read_int(raw: bytes, pos: int) -> tuple[int, int]:
    result = 0
    for shift in range(0, 70, 7):
        if pos >= len(raw):
            break
        byte = raw[pos]
        pos += 1
        if shift == 63 and byte > 1:
            break
        result |= (byte & 127) << shift
        if byte < 128:
            return result, pos
    raise ValueError("invalid protobuf integer")


def _read_field_value(raw: bytes, pos: int, kind: int) -> tuple[int | bytes, int]:
    if kind == 0:
        return read_int(raw, pos)
    if kind == 2:
        size, pos = read_int(raw, pos)
    elif kind in (1, 5):
        size = 8 if kind == 1 else 4
    else:
        raise ValueError("invalid wire type")
    if pos + size > len(raw):
        raise ValueError("truncated protobuf field")
    return raw[pos : pos + size], pos + size


class Message:
    def __init__(self, raw: bytes = b"") -> None:
        self.fields: dict[int, list[int | bytes]] = {}
        pos = 0
        while pos < len(raw):
            key, pos = read_int(raw, pos)
            tag, kind = divmod(key, 8)
            if not tag:
                raise ValueError("invalid field")
            value, pos = _read_field_value(raw, pos, kind)
            self.fields.setdefault(tag, []).append(value)

    def number(self, tag: int, default: int = 0) -> int:
        value = self.fields.get(tag, [default])[-1]
        if not isinstance(value, int):
            raise TypeError("expected integer")
        return value

    def binary(self, tag: int) -> bytes:
        value = self.fields.get(tag, [b""])[-1]
        if not isinstance(value, bytes):
            raise TypeError("expected bytes")
        return value

    def text(self, tag: int) -> str:
        return self.binary(tag).decode()

    def nested(self, tag: int) -> Message:
        return Message(self.binary(tag))


class RpcError(Exception):
    def __init__(self, trailers: dict[str, str]) -> None:
        self.status = trailers.get("grpc-status")
        self.code = trailers.get("error-code", "internalError")
        self.retryable = trailers.get("x-retryable") == "true"
        self.context = {
            k: v for k, v in trailers.items() if k.startswith("error-context-")
        }
        super().__init__("Photon RPC failed")

    def refused(self) -> bool:
        return (self.status in ("3", "9") and self.code == "invalidArgument") or (
            self.status in ("7", "16")
            and self.code
            in {"unauthenticated", "tokenExpired", "tokenBlocked", "unauthorized"}
        )


def _send_body_chunks(conn: h2.connection.H2Connection, body: memoryview) -> memoryview:
    while body:
        size = min(
            len(body),
            conn.local_flow_control_window(1),
            conn.max_outbound_frame_size,
        )
        if size <= 0:
            break
        conn.send_data(1, body[:size].tobytes(), end_stream=size == len(body))
        body = body[size:]
    return body


def _drain_frames(pending: bytearray) -> list[Message]:
    messages: list[Message] = []
    while len(pending) >= 5:
        length = int.from_bytes(pending[1:5])
        if pending[0] or length > MAX_MESSAGE:
            raise ValueError("unsupported Photon frame")
        if len(pending) < 5 + length:
            break
        messages.append(Message(bytes(pending[5 : 5 + length])))
        del pending[: 5 + length]
    return messages


class _StreamState:
    def __init__(self) -> None:
        self.pending = bytearray()
        self.status = ""
        self.trailers: dict[str, str] = {}

    def handle_event(
        self, conn: h2.connection.H2Connection, event: h2.events.Event
    ) -> tuple[list[Message], bool]:
        messages: list[Message] = []
        ended = False
        if isinstance(event, h2.events.ResponseReceived):
            metadata = {str(k): str(v) for k, v in event.headers}
            self.status = metadata.get(":status", "")
            # gRPC permits a single trailers-only HEADERS frame.
            if event.stream_ended is not None:
                self.trailers = metadata
        elif isinstance(event, h2.events.TrailersReceived):
            self.trailers = {str(k): str(v) for k, v in event.headers}
        elif isinstance(event, h2.events.DataReceived):
            conn.acknowledge_received_data(
                event.flow_controlled_length, event.stream_id
            )
            self.pending.extend(event.data)
            messages = _drain_frames(self.pending)
        elif isinstance(event, h2.events.StreamEnded):
            if self.status != "200" or self.pending:
                raise ConnectionError("incomplete Photon response")
            if self.trailers.get("grpc-status") != "0":
                raise RpcError(self.trailers)
            ended = True
        elif isinstance(event, (h2.events.StreamReset, h2.events.ConnectionTerminated)):
            raise ConnectionError("Photon stream closed")
        return messages, ended


class Client:
    def __init__(self, address: str, token: str | Callable[[], Awaitable[str]]) -> None:
        self.endpoint = urlsplit("//" + address)
        self.token = token
        self.tls = ssl.create_default_context()
        self.tls.set_alpn_protocols(["h2"])

    def _open_h2_stream(
        self, method: str, token: str, request: bytes
    ) -> tuple[h2.connection.H2Connection, memoryview]:
        if len(request) > MAX_MESSAGE:
            raise ValueError("Photon request too large")
        conn = h2.connection.H2Connection(
            config=h2.config.H2Configuration(header_encoding="utf-8")
        )
        conn.initiate_connection()
        conn.send_headers(
            1,
            [
                (":method", "POST"),
                (":scheme", "https"),
                (":authority", self.endpoint.netloc),
                (":path", "/photon.imessage.v1." + method),
                ("content-type", "application/grpc"),
                ("te", "trailers"),
                ("authorization", "Bearer " + token),
            ],
        )
        return conn, memoryview(b"\0" + len(request).to_bytes(4) + request)

    async def _resolve_token(self) -> str:
        if isinstance(self.token, str):
            return self.token
        return await self.token()

    async def stream(
        self, method: str, request: bytes, *, read_timeout: float = 15
    ) -> AsyncGenerator[Message]:
        token = await self._resolve_token()
        async with asyncio.timeout(10):
            reader, writer = await asyncio.open_connection(
                self.endpoint.hostname, self.endpoint.port or 443, ssl=self.tls
            )
        try:
            if writer.get_extra_info("ssl_object").selected_alpn_protocol() != "h2":
                raise ValueError("Photon endpoint requires HTTP/2")
            conn, body = self._open_h2_stream(method, token, request)
            state = _StreamState()
            last_ping = asyncio.get_running_loop().time()
            while True:
                body = _send_body_chunks(conn, body)
                now = asyncio.get_running_loop().time()
                if now - last_ping >= 30:
                    conn.ping(b"albedo01")
                    last_ping = now
                writer.write(conn.data_to_send())
                async with asyncio.timeout(read_timeout):
                    await writer.drain()
                    raw = await reader.read(65536)
                if not raw:
                    raise ConnectionError("Photon connection closed")
                for event in conn.receive_data(raw):
                    messages, ended = state.handle_event(conn, event)
                    for message in messages:
                        yield message
                    if ended:
                        return
        finally:
            writer.close()

    async def unary(
        self, method: str, request: bytes, *, seconds: float = 10
    ) -> Message:
        response = None
        read_timeout = max(15.0, min(seconds, 60.0))
        async with (
            asyncio.timeout(seconds),
            aclosing(self.stream(method, request, read_timeout=read_timeout)) as stream,
        ):
            async for message in stream:
                if response is not None:
                    raise ValueError("unexpected extra response")
                response = message
        if response is None:
            raise ValueError("missing response")
        return response
