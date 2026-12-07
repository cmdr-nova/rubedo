"""WebSocket masking and the ssh bridge need a controlled peer.

Daemon E2E cannot expose that peer directly.
"""

import asyncio
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PRIV = ROOT / "python"
sys.path.insert(0, str(PRIV))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from albedo_ws import SimpleWebSocketClient  # noqa: E402
from ws_support import handshake, read_frame, server_frame  # noqa: E402


class BrowserPreloadTest(unittest.TestCase):
    def test_browser_preload_leaves_http_client_unloaded(self) -> None:
        subprocess.run(
            [
                sys.executable,
                "-I",
                "-c",
                (
                    "import sys; sys.path.insert(0, sys.argv[1]); "
                    "import albedo_plugins.browser; "
                    "assert 'urllib.request' not in sys.modules"
                ),
                str(PRIV),
            ],
            check=True,
        )


class WebSocketClientTest(unittest.IsolatedAsyncioTestCase):
    async def test_text_and_binary_messages(self) -> None:
        received: list[tuple[int, bytes]] = []
        answered = asyncio.Event()
        big = os.urandom(70_000)

        async def handler(
            reader: asyncio.StreamReader, writer: asyncio.StreamWriter
        ) -> None:
            await handshake(reader, writer)
            received.append(await read_frame(reader))
            received.append(await read_frame(reader))
            received.append(await read_frame(reader))
            writer.write(server_frame(0x9, b"are you there"))  # ping
            writer.write(server_frame(0x1, b"echo: hello albedo"))
            writer.write(server_frame(0x2, b"\xff\x00\xfe"))
            await writer.drain()
            pong = await read_frame(reader)
            received.append(pong)
            answered.set()
            writer.close()

        server = await asyncio.start_server(handler, "127.0.0.1", 0)
        port = server.sockets[0].getsockname()[1]
        async with server:
            client = await SimpleWebSocketClient.connect(f"ws://127.0.0.1:{port}/")
            await client.send("hello albedo")
            await client.send(b"\x00\x01binary")
            await client.send(big)
            self.assertEqual(await client.recv_message(), "echo: hello albedo")
            self.assertEqual(await client.recv_bytes(), b"\xff\x00\xfe")
            await client.close()
            # Closing the client does not wait for the server to read the
            # pong, and leaving `async with server` waits for handlers only
            # from Python 3.12.
            await asyncio.wait_for(answered.wait(), 10)
        self.assertEqual(
            received[:2], [(0x1, b"hello albedo"), (0x2, b"\x00\x01binary")]
        )
        self.assertEqual(received[2], (0x2, big))
        self.assertEqual(received[3], (0xA, b"are you there"))


class BridgeTest(unittest.IsolatedAsyncioTestCase):
    async def test_stdio_is_copied_both_ways_with_headers_from_the_environment(
        self,
    ) -> None:
        seen: dict[str, str] = {}

        async def handler(
            reader: asyncio.StreamReader, writer: asyncio.StreamWriter
        ) -> None:
            seen.update(await handshake(reader, writer))
            while True:
                opcode, payload = await read_frame(reader)
                if opcode == 0x8:
                    break
                writer.write(server_frame(0x2, payload.upper()))
                await writer.drain()
            writer.close()

        server = await asyncio.start_server(handler, "127.0.0.1", 0)
        port = server.sockets[0].getsockname()[1]
        async with server:
            process = await asyncio.create_subprocess_exec(
                sys.executable,
                "-m",
                "albedo_ws",
                stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE,
                stderr=asyncio.subprocess.PIPE,
                env={
                    **os.environ,
                    "PYTHONPATH": str(PRIV),
                    "ALBEDO_WS_URL": f"ws://127.0.0.1:{port}/colab/ssh?token=secret",
                    "ALBEDO_WS_HEADERS": json.dumps({"X-Test": "yes"}),
                },
            )
            assert process.stdin and process.stdout
            process.stdin.write(b"ssh bytes")
            await process.stdin.drain()
            echoed = await asyncio.wait_for(process.stdout.readexactly(9), 10)
            process.stdin.close()
            await asyncio.wait_for(process.wait(), 10)

        self.assertEqual(echoed, b"SSH BYTES")
        self.assertEqual(seen["x-test"], "yes")
        self.assertEqual(process.returncode, 0)

    async def test_missing_url_fails_with_a_message(self) -> None:
        environment = {k: v for k, v in os.environ.items() if k != "ALBEDO_WS_URL"}
        process = await asyncio.create_subprocess_exec(
            sys.executable,
            "-m",
            "albedo_ws",
            stdin=asyncio.subprocess.DEVNULL,
            stderr=asyncio.subprocess.PIPE,
            env={**environment, "PYTHONPATH": str(PRIV)},
        )
        _, stderr = await process.communicate()
        self.assertEqual(process.returncode, 1)
        self.assertIn("ALBEDO_WS_URL", stderr.decode())


if __name__ == "__main__":
    unittest.main()
