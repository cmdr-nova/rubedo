"""A closed browser event stream wakes readers even if it is drained immediately."""

import asyncio
import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))

from albedo_plugins.browser.errors import ConnectionLost  # noqa: E402
from albedo_plugins.browser.transport import Connection  # noqa: E402
from albedo_plugins.ws import SimpleWebSocketClient  # noqa: E402


class BrowserEventTest(unittest.IsolatedAsyncioTestCase):
    async def test_close_wakes_all_blocked_readers(self):
        async def idle_peer():
            await asyncio.Event().wait()
            yield ""

        socket = MagicMock(spec=SimpleWebSocketClient)
        socket.__aiter__.side_effect = idle_peer
        connection = Connection(socket, timeout=1)
        self.addAsyncCleanup(connection.close)
        subscription = connection.subscribe("Page.loadEventFired", None)

        async def read(started):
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
