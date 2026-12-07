"""Browser event delivery preserves shutdown and wire byte limits."""

import asyncio
import json
import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))

from albedo_plugins.browser.errors import ConnectionLost, EventOverflow
from albedo_plugins.browser.transport import Connection
from albedo_ws import SimpleWebSocketClient


class BrowserEventTest(unittest.IsolatedAsyncioTestCase):
    def connection(
        self, *, max_message_bytes: int = 1024
    ) -> tuple[Connection, asyncio.StreamReader]:
        reader = asyncio.StreamReader()
        socket = SimpleWebSocketClient(
            reader, MagicMock(spec=asyncio.StreamWriter), max_message_bytes
        )
        connection = Connection(socket, timeout=1, max_message_bytes=max_message_bytes)
        self.addAsyncCleanup(connection.close)
        return connection, reader

    async def test_close_wakes_all_blocked_readers(self) -> None:
        connection, _ = self.connection()
        subscription = connection.subscribe("Page.loadEventFired", None)

        async def read(started: asyncio.Event) -> None:
            started.set()
            with self.assertRaises(ConnectionLost):
                await subscription.next(timeout=0.2)

        readers = []
        for _ in range(2):
            started = asyncio.Event()
            readers.append(asyncio.create_task(read(started)))
            await started.wait()

        subscription.close()
        self.assertEqual(subscription.drain(), [])
        await asyncio.gather(*readers)

    async def test_event_byte_budget_counts_utf8_bytes(self) -> None:
        connection, reader = self.connection()
        message = json.dumps(
            {"method": "Page.changed", "params": {"title": "猫"}}, ensure_ascii=False
        )
        payload = message.encode()
        subscription = connection.subscribe(
            "Page.changed", None, max_bytes=len(payload) - 1
        )
        reader.feed_data(bytes((0x81, len(payload))) + payload)
        with self.assertRaises(EventOverflow):
            await subscription.next()

    async def test_message_limit_reports_the_websocket_close_code(self) -> None:
        connection, reader = self.connection(max_message_bytes=8)
        subscription = connection.subscribe("Page.changed", None)
        reader.feed_data(b"\x81\x09" + b" " * 9)
        with self.assertRaises(ConnectionLost) as error:
            await subscription.next()
        self.assertEqual(error.exception.details["close_code"], 1009)
        self.assertEqual(error.exception.details["max_message_bytes"], 8)
