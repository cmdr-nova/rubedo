"""Browser event delivery preserves shutdown and wire byte limits, and a
capture reports the sessions that detached under it."""

import asyncio
import contextlib
import json
import sys
from collections.abc import AsyncGenerator
from pathlib import Path
from unittest.mock import MagicMock

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))

from albedo_plugins.browser.capture import CaptureLimits, capture_frames
from albedo_plugins.browser.errors import ConnectionLost, EventOverflow
from albedo_plugins.browser.transport import Connection
from albedo_ws import SimpleWebSocketClient


@contextlib.asynccontextmanager
async def connection(
    *, max_message_bytes: int = 1024
) -> AsyncGenerator[tuple[Connection, asyncio.StreamReader]]:
    reader = asyncio.StreamReader()
    socket = SimpleWebSocketClient(
        reader, MagicMock(spec=asyncio.StreamWriter), max_message_bytes
    )
    opened = Connection(socket, timeout=1, max_message_bytes=max_message_bytes)
    try:
        yield opened, reader
    finally:
        await opened.close()


def test_close_wakes_all_blocked_readers() -> None:
    async def run() -> None:
        async with connection() as (opened, _):
            subscription = opened.subscribe("Page.loadEventFired", None)

            async def read(started: asyncio.Event) -> None:
                started.set()
                with pytest.raises(ConnectionLost):
                    await subscription.next(timeout=0.2)

            readers = []
            for _ in range(2):
                started = asyncio.Event()
                readers.append(asyncio.create_task(read(started)))
                await started.wait()

            subscription.close()
            assert subscription.drain() == []
            await asyncio.gather(*readers)

    asyncio.run(run())


def test_event_byte_budget_counts_utf8_bytes() -> None:
    async def run() -> None:
        async with connection() as (opened, reader):
            message = json.dumps(
                {"method": "Page.changed", "params": {"title": "猫"}},
                ensure_ascii=False,
            )
            payload = message.encode()
            subscription = opened.subscribe(
                "Page.changed", None, max_bytes=len(payload) - 1
            )
            reader.feed_data(bytes((0x81, len(payload))) + payload)
            with pytest.raises(EventOverflow):
                await subscription.next()

    asyncio.run(run())


def test_message_limit_reports_the_websocket_close_code() -> None:
    async def run() -> None:
        async with connection(max_message_bytes=8) as (opened, reader):
            subscription = opened.subscribe("Page.changed", None)
            reader.feed_data(b"\x81\x09" + b" " * 9)
            with pytest.raises(ConnectionLost) as error:
                await subscription.next()
            assert error.value.details["close_code"] == 1009
            assert error.value.details["max_message_bytes"] == 8

    asyncio.run(run())


def test_a_capture_whose_sessions_detached_reports_what_went() -> None:
    """A prerender activation can detach the page's session between reading
    the frame list and capturing it; the poll retries on ConnectionLost. An
    iframe's own session going only drops that frame."""
    limits = CaptureLimits("s1", max_nodes=10, max_text=10, max_depth=5)
    page = {"id": "main", "session_id": "gone", "out_of_process": False}
    child = {"id": "child", "session_id": "gone-too", "out_of_process": True}

    async def run() -> None:
        with pytest.raises(ConnectionLost):
            await capture_frames([page], {}, limits)
        captured = await capture_frames([child], {}, limits)
        assert captured.rows == []
        assert captured.warnings == [
            {"kind": "frame_detached_during_capture", "frame_id": "child"}
        ]

    asyncio.run(run())
