"""A scripted WebSocket server side for tests of albedo's clients: the upgrade
handshake and unmasked server frames, read and written by hand so a test
controls exactly which bytes arrive together."""

import asyncio
import base64
import hashlib
import struct

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"


async def handshake(
    reader: asyncio.StreamReader, writer: asyncio.StreamWriter
) -> dict[str, str]:
    """Accept an upgrade; the request headers, lowercased."""
    headers: dict[str, str] = {}
    await reader.readline()
    while (line := await reader.readline()) not in (b"\r\n", b"\n", b""):
        name, _, value = line.decode("latin1").partition(":")
        headers[name.strip().lower()] = value.strip()
    accept = base64.b64encode(
        hashlib.sha1(
            (headers["sec-websocket-key"] + GUID).encode("ascii"),
            usedforsecurity=False,
        ).digest()
    ).decode("ascii")
    writer.write(
        (
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n"
            f"Connection: Upgrade\r\nSec-WebSocket-Accept: {accept}\r\n\r\n"
        ).encode("ascii")
    )
    await writer.drain()
    return headers


async def read_frame(reader: asyncio.StreamReader) -> tuple[int, bytes]:
    """One client frame, which must be final and masked: (opcode, payload)."""
    b1, b2 = await reader.readexactly(2)
    assert b1 & 0x80 and b2 & 0x80, "client frames are final and masked"
    size = b2 & 0x7F
    if size == 126:
        (size,) = struct.unpack("!H", await reader.readexactly(2))
    elif size == 127:
        (size,) = struct.unpack("!Q", await reader.readexactly(8))
    key = await reader.readexactly(4)
    payload = await reader.readexactly(size)
    return b1 & 0x0F, bytes(byte ^ key[i % 4] for i, byte in enumerate(payload))


def server_frame(opcode: int, payload: bytes) -> bytes:
    if len(payload) <= 125:
        head = struct.pack("!BB", 0x80 | opcode, len(payload))
    else:
        head = struct.pack("!BBH", 0x80 | opcode, 126, len(payload))
    return head + payload
