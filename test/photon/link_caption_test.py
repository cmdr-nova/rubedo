"""Replay Apple's URL balloon and caption as the one send they represent."""

import asyncio
from collections.abc import AsyncIterator
from typing import cast, override

from hypothesis import given
from hypothesis import strategies as st

import hypothesis_profiles
from photon.content import Incoming
from photon.session import Session
from photon.wire import Client, Message, field

_ = hypothesis_profiles.PROFILE  # load the repository profile.


def received(seq: int, guid: str, text: str, content: bytes, metadata: bytes) -> bytes:
    message = (
        field(1, guid)
        + field(2, field(1, text) + content)
        + field(20, field(1, "sender") + field(2, 1))
        + metadata
    )
    return field(1, seq) + field(10, field(1, "chat") + field(10, field(1, message)))


class Replay:
    def __init__(self, batches: list[list[bytes]]) -> None:
        self.batches = iter(batches)

    async def stream(self, _method: str, request: bytes) -> AsyncIterator[Message]:
        head = Message(request).number(1)
        for raw in next(self.batches):
            event = Message(raw)
            head = event.number(1)
            yield event
        yield Message(field(20, field(1, head)))


class RecordingSession(Session):
    def __init__(self, batches: list[list[bytes]]) -> None:
        super().__init__(cast("Client", Replay(batches)), "chat", {})
        self.posts: list[tuple[int, Incoming | None]] = []

    @override
    async def publish(self, cursor: int, msg: Incoming | None) -> None:
        self.posts.append((cursor, msg))


@given(
    split=st.booleans(),
    parent=st.sampled_from(["url", "elsewhere"]),
    elapsed_ms=st.sampled_from([191, 1000, 1001]),
    thread=st.booleans(),
)
def test_link_and_caption_share_one_checkpoint(
    *, split: bool, parent: str, elapsed_ms: int, thread: bool
) -> None:
    link = received(
        1,
        "url",
        "https://example.org",
        field(5, "com.apple.messages.URLBalloonProvider"),
        field(10, field(1, 10)),
    )
    caption = received(
        3,
        "caption",
        "please read this",
        b"",
        field(73, parent)
        + (field(74, parent) if thread else b"")
        + field(
            10,
            field(1, 10 + elapsed_ms // 1000) + field(2, elapsed_ms % 1000 * 1_000_000),
        ),
    )
    unrelated_event = field(1, 2)
    batches = (
        [[link, unrelated_event], [caption]]
        if split
        else [[link, unrelated_event, caption]]
    )
    session = RecordingSession(batches)

    async def replay() -> None:
        cursor = 0
        for _ in batches:
            cursor = await session._catch_up_once("sender", cursor)
            if cursor == 2:
                assert session.posts == []

    asyncio.run(replay())
    if parent == "url" and elapsed_ms <= 1000 and not thread:
        assert session.posts == [
            (
                3,
                Incoming(
                    guid="caption",
                    text="https://example.org\nplease read this",
                    images=[],
                ),
            )
        ]
    else:
        assert session.posts == [
            (1, Incoming(guid="url", text="https://example.org", images=[])),
            (3, Incoming(guid="caption", text="please read this", images=[])),
        ]


def test_standalone_link_released_after_next_poll() -> None:
    link = received(
        1,
        "url",
        "https://example.org",
        field(5, "com.apple.messages.URLBalloonProvider"),
        field(10, field(1, 10)),
    )
    session = RecordingSession([[link], []])

    async def replay() -> None:
        cursor = await session._catch_up_once("sender", 0)
        assert session.posts == []
        await session._catch_up_once("sender", cursor)

    asyncio.run(replay())
    assert session.posts == [
        (1, Incoming(guid="url", text="https://example.org", images=[]))
    ]
