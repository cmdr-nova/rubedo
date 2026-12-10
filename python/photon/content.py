"""Message formatting, attachment conversion, and daemon event limits."""

import asyncio
import base64
import io
import json
import re
from contextlib import aclosing
from typing import TypedDict

from PIL import Image, ImageOps
from pillow_heif import HeifImageFile

from photon.wire import Client, Message, field

# Escaped punctuation and complete inline code spans are opaque tokens.
TOKENS = re.compile(r"\\([\\*_~`])|(?<!`)(`+)(?!`)[^\n]*?(?<!`)\2(?!`)|\*+|_+|~+")
FENCE = re.compile(r"^ {0,3}(`{3,}|~{3,})")
STYLES = frozendict(
    {
        "*": ("italic",),
        "**": ("bold",),
        "***": ("bold", "italic"),
        "_": ("italic",),
        "__": ("bold",),
        "___": ("bold", "italic"),
        "~~": ("strikethrough",),
    }
)


def inline_pairs(line: str, tokens: list[re.Match[str]]) -> dict[int, int]:
    # Match before removing delimiters so a missing closer stays literal.
    opened: list[int] = []
    pairs: dict[int, int] = {}
    for index, token in enumerate(tokens):
        marker = token[0]
        if marker not in STYLES:
            continue
        before = line[token.start() - 1] if token.start() else ""
        after = line[token.end() : token.end() + 1]
        if (
            opened
            and tokens[opened[-1]][0] == marker
            and before
            and not before.isspace()
            and not after.isalnum()
        ):
            start = opened.pop()
            pairs[index] = start
            pairs[start] = index
        elif not before.isalnum() and before != "_" and after and not after.isspace():
            opened.append(index)
    return pairs


def _advance_fence(fence: str, line: str) -> tuple[str, bool]:
    mark = FENCE.match(line)
    if not fence and not mark:
        return fence, False
    if mark:
        marker = mark[1]
        if not fence:
            fence = marker
        elif marker.startswith(fence) and not line.strip()[len(marker) :].strip():
            fence = ""
    return fence, True


def _append_style_spans(
    spans: bytearray,
    tokens: list[re.Match[str]],
    pairs: dict[int, int],
    offsets: dict[int, int],
) -> None:
    for start, offset in offsets.items():
        end = pairs[start]
        if start < end:
            for style in STYLES[tokens[start][0]]:
                spans.extend(
                    field(
                        8,
                        field(1, style)
                        + field(2, offset)
                        + field(3, offsets[end] - offset),
                    )
                )


def format_message(source: str) -> tuple[str, bytes]:
    parts: list[str] = []
    spans = bytearray()
    units = 0
    fence = ""

    def append(text: str) -> None:
        nonlocal units
        parts.append(text)
        units += len(text.encode("utf-16-le")) // 2

    for line in re.split(r"(?<=\n)", source):
        fence, fenced = _advance_fence(fence, line)
        if fenced:
            append(line)
            continue
        tokens = list(TOKENS.finditer(line))
        pairs = inline_pairs(line, tokens)
        offsets: dict[int, int] = {}
        pos = 0
        for index, token in enumerate(tokens):
            append(line[pos : token.start()])
            pos = token.end()
            if index in pairs:
                offsets[index] = units
            else:
                append(token[1] or token[0])
        append(line[pos:])
        _append_style_spans(spans, tokens, pairs, offsets)
    return "".join(parts), spans.take_bytes()


class Incoming(TypedDict):
    guid: str
    text: str
    images: list[str]


def dump(value: object) -> str:
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False)


def _event_line(sequence: int, value: Incoming | None) -> str:
    return dump({"type": "event", "sequence": sequence, "message": value})


def _trim_incoming(
    message: Incoming,
    limits: dict[str, int],
    *,
    sequence: int,
    images: list[str],
    note: str,
    frame: bool,
) -> Incoming | None:
    guid = message["guid"]
    whole = message["text"]

    def make(n: int) -> Incoming:
        text = "\n".join(
            filter(
                None,
                (
                    note,
                    "[Message truncated: too large.]" if n < len(whole) else "",
                    whole[:n],
                ),
            )
        )
        return Incoming(guid=guid, images=images, text=text)

    def fits(m: Incoming) -> bool:
        return len(m["text"].encode()) <= limits["text"] and (
            not frame or len(_event_line(sequence, m).encode()) <= limits["frame"]
        )

    full = make(len(whole))
    if fits(full):
        return full
    lo, hi = 0, min(len(whole) - 1, limits["text"])
    while lo < hi:
        mid = (lo + hi + 1) // 2
        if fits(make(mid)):
            lo = mid
        else:
            hi = mid - 1
    candidate = make(lo)
    return candidate if fits(candidate) else None


def event_frame(sequence: int, message: Incoming | None, limits: dict[str, int]) -> str:
    lost = dump({"type": "event", "sequence": sequence, "message": None, "lost": True})
    if message is None:
        return _event_line(sequence, None)
    if len(message["guid"].encode()) > limits["guid"]:
        return lost
    trimmed = _trim_incoming(
        message,
        limits,
        sequence=sequence,
        images=message["images"],
        note="",
        frame=False,
    )
    if trimmed and len(_event_line(sequence, trimmed).encode()) <= limits["frame"]:
        return _event_line(sequence, trimmed)
    smallest = _trim_incoming(
        message,
        limits,
        sequence=sequence,
        images=[],
        note="[Image attachments omitted: message too large.]"
        if message["images"]
        else "",
        frame=True,
    )
    return _event_line(sequence, smallest) if smallest else lost


def is_heif(data: bytes) -> bool:
    if len(data) < 16 or data[4:8] != b"ftyp":
        return False
    size = int.from_bytes(data[:4])
    header = 16 if size == 1 else 8
    if header == 16:
        size = int.from_bytes(data[8:16])
    elif not size:
        size = len(data)
    end = min(size, len(data), 4096)
    brands = {
        b"heic",
        b"heix",
        b"hevc",
        b"hevx",
        b"heim",
        b"heis",
        b"hevm",
        b"hevs",
        b"mif1",
        b"msf1",
    }
    return end >= header + 8 and any(
        data[i : i + 4] in brands for i in range(header, end - 3, 4) if i != header + 4
    )


def normalize(data: bytes, budget: int) -> bytes:
    src = io.BytesIO(data)
    with HeifImageFile(src) if is_heif(data) else Image.open(src) as image:
        if (
            Image.MAX_IMAGE_PIXELS is not None
            and image.width * image.height > Image.MAX_IMAGE_PIXELS
        ):
            raise ValueError("image exceeds pixel limit")
        image.thumbnail((2000, 2000))
        oriented = ImageOps.exif_transpose(image)
        if oriented.has_transparency_data:
            rgba = oriented.convert("RGBA")
            rgb = Image.new("RGB", rgba.size, "white")
            rgb.paste(rgba, mask=rgba.getchannel("A"))
        else:
            rgb = oriented.convert("RGB")
        rgb.info.clear()
        dest = io.BytesIO()
        rgb.save(dest, format="JPEG", quality=85)
        if dest.tell() > min(budget, 5 << 20):
            raise ValueError("image exceeds byte limit")
        return dest.getvalue()


async def _download_photo(
    client: Client, item: Message, guid: str, budget: int
) -> bytes:
    async with asyncio.timeout(30):
        while item.number(8) in (0, 1):
            await asyncio.sleep(0.5)
            item = (
                await client.unary(
                    "AttachmentService/GetAttachmentInfo", field(1, guid)
                )
            ).nested(1)
    if item.number(8) == 2 or budget <= 0 or item.number(6) > 25 << 20:
        raise ValueError("photo unavailable")
    raw = bytearray()
    async with (
        asyncio.timeout(15),
        aclosing(
            client.stream("AttachmentService/DownloadAttachment", field(1, guid))
        ) as stream,
    ):
        async for frame in stream:
            if 3 in frame.fields:
                break
            chunk = frame.binary(2)
            if len(raw) + len(chunk) > 25 << 20:
                raise ValueError("photo too large")
            raw.extend(chunk)
    if not raw:
        raise ValueError("empty photo")
    return raw.take_bytes()


def _classify_photo(data: bytes, name: str, mime: str) -> tuple[bool, bool]:
    known = data.startswith((b"\xff\xd8\xff", b"\x89PNG\r\n\x1a\n")) or (
        data[:4] == b"RIFF" and data[8:12] == b"WEBP"
    )
    heic = is_heif(data) or (
        not known
        and (name.endswith((".heic", ".heif")) or mime in ("image/heic", "image/heif"))
    )
    return known, heic


async def photo(client: Client, item: Message, budget: int) -> tuple[bytes, str]:
    guid = item.text(1)
    mime = item.text(4).lower()
    name = item.text(3).lower()
    unknown = mime in ("", "application/octet-stream")
    if (unknown and name.endswith((".mov", ".mp4", ".m4v"))) or (
        not unknown
        and not mime.startswith("image/")
        and not name.endswith((".jpg", ".jpeg", ".png", ".heic", ".heif", ".webp"))
    ):
        return b"", "[Non-image attachment omitted.]"
    heic = False
    try:
        data = await _download_photo(client, item, guid, budget)
        known, heic = _classify_photo(data, name, mime)
        if unknown and not heic and not known:
            return b"", "[Non-image attachment omitted.]"
        return await asyncio.to_thread(normalize, data, budget), ""
    except Exception:  # noqa: BLE001 -- one expired or unreadable photo must not block replay.
        return (
            b"",
            "[Could not convert this HEIC photo. Please resend it as JPEG or PNG.]"
            if heic
            else "[An image attachment could not be loaded.]",
        )


def _is_direct_incoming(
    change: Message, msg: Message, chat: str, recipient: str
) -> bool:
    if change.text(1).lower() != chat.lower() or change.number(4):
        return False
    if any(msg.number(tag) for tag in (21, 60, 42, 48)) or 82 in msg.fields:
        return False
    sender = msg.nested(20)
    return (
        sender.number(2) == 1
        and sender.text(1).lower() == recipient.lower()
        and bool(msg.text(1))
    )


async def _fetch_stored_content(
    client: Client, msg: Message, chat: str, recipient: str
) -> Message | None:
    try:
        stored = (
            await client.unary("MessageService/GetMessage", field(2, msg.text(1)))
        ).nested(1)
    except Exception:  # noqa: BLE001 -- retain the original caption.
        return None
    chat_targets = [
        v.lower() for v in stored.fields.get(92, []) if isinstance(v, bytes)
    ]
    if (
        stored.text(1) == msg.text(1)
        and not stored.number(21)
        and stored.nested(20).text(1).lower() == recipient.lower()
        and chat.lower().encode() in chat_targets
    ):
        return stored.nested(2)
    return None


async def _collect_attachments(
    client: Client, content: Message
) -> tuple[list[str], list[str]]:
    raw_items = [Message(v) for v in content.fields.get(2, []) if isinstance(v, bytes)]
    items = [
        v
        for v in raw_items
        if v.text(1) and not any(v.number(tag) for tag in (7, 9, 10))
    ]
    images: list[str] = []
    notes: list[str] = []
    remaining = 10 << 20
    for item in items[:8]:
        data, note = await photo(client, item, remaining)
        if note:
            notes.append(note)
        else:
            images.append(base64.b64encode(data).decode())
            remaining -= len(data)
    if len(items) > 8:
        notes.append("[Additional attachments omitted.]")
    return images, notes


async def incoming(
    client: Client, event: Message, chat: str, recipient: str
) -> Incoming | None:
    change = event.nested(10)
    msg = change.nested(10).nested(1)
    if not _is_direct_incoming(change, msg, chat, recipient):
        return None
    content = msg.nested(2)
    notes: list[str] = []
    if "\ufffc" in content.text(1) and 2 not in content.fields:
        stored_content = await _fetch_stored_content(client, msg, chat, recipient)
        if stored_content is not None:
            content = stored_content
        if 2 not in content.fields:
            notes.append("[An attachment was unavailable.]")
    images, attachment_notes = await _collect_attachments(client, content)
    notes.extend(attachment_notes)
    caption = content.text(1).replace("\ufffc", "")
    if not caption.strip() and not notes and not images:
        return None
    return Incoming(
        guid=msg.text(1), text="\n".join(filter(None, [*notes, caption])), images=images
    )
