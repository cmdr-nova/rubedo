"""PNG fixtures and readers for the pictures a Responses request carries."""

import base64
import struct
import zlib
from typing import Any


def png(width: int, height: int, metadata: bytes = b"") -> bytes:
    """A whole RGB PNG of one colour, with `metadata` in a private chunk."""

    def chunk(kind: bytes, data: bytes) -> bytes:
        body = kind + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body))

    rows = b"".join(b"\x00" + b"\x80\x40\x20" * width for _ in range(height))
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
        + (chunk(b"npAD", metadata) if metadata else b"")
        + chunk(b"IDAT", zlib.compress(rows))
        + chunk(b"IEND", b"")
    )


def pictures(parts: Any) -> list[tuple[str, bytes]]:
    """MIME and bytes of the pictures in a Responses message or tool result."""
    if not isinstance(parts, list):
        return []
    found = []
    for part in parts:
        if part["type"] == "input_image":
            header, data = part["image_url"].split(",", 1)
            mime = header.removeprefix("data:").removesuffix(";base64")
            found.append((mime, base64.b64decode(data, validate=True)))
    return found
