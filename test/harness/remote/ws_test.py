"""WebSocket masking and the ssh bridge need a controlled peer.

Daemon E2E cannot expose that peer directly.
"""

import asyncio
import json
import os
import sys
from pathlib import Path
from unittest.mock import MagicMock, patch

import pytest

import albedo_ws
import subproc
from albedo_ws import SimpleWebSocketClient
from ws_support import handshake, read_frame, server_frame

ROOT = Path(__file__).resolve().parents[3]
PRIV = ROOT / "python"


def test_browser_preload_leaves_http_client_unloaded() -> None:
    subproc.run(
        [
            sys.executable,
            "-I",
            "-c",
            (
                "import sys; sys.path.insert(0, sys.argv[1]); "
                "import albedo_api; import albedo_plugins.browser; "
                "assert 'urllib.request' not in sys.modules"
            ),
            str(PRIV),
        ],
        check=True,
    )


async def _text_and_binary_messages() -> None:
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
        assert (await client.recv_message()) == "echo: hello albedo"
        assert (await client.recv_bytes()) == b"\xff\x00\xfe"
        await client.close()
        # Closing the client does not wait for the server to read the
        # pong, and leaving `async with server` waits for handlers only
        # from Python 3.12.
        await asyncio.wait_for(answered.wait(), 10)
    assert received[:2] == [(0x1, b"hello albedo"), (0x2, b"\x00\x01binary")]
    assert received[2] == (0x2, big)
    assert received[3] == (0xA, b"are you there")


def test_text_and_binary_messages() -> None:
    asyncio.run(_text_and_binary_messages())


async def _stdio_is_copied_both_ways_with_headers_from_the_environment() -> None:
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
            str(PRIV / "runtime/services/albedo_ws.py"),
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

    assert echoed == b"SSH BYTES"
    assert seen["x-test"] == "yes"
    assert process.returncode == 0


async def _missing_url_fails_with_a_message() -> None:
    environment = {k: v for k, v in os.environ.items() if k != "ALBEDO_WS_URL"}
    process = await asyncio.create_subprocess_exec(
        sys.executable,
        str(PRIV / "runtime/services/albedo_ws.py"),
        stdin=asyncio.subprocess.DEVNULL,
        stderr=asyncio.subprocess.PIPE,
        env={**environment, "PYTHONPATH": str(PRIV)},
    )
    _, stderr = await process.communicate()
    assert process.returncode == 1
    assert "ALBEDO_WS_URL" in stderr.decode()


def test_stdio_is_copied_both_ways_with_headers_from_the_environment() -> None:
    asyncio.run(_stdio_is_copied_both_ways_with_headers_from_the_environment())


def test_missing_url_fails_with_a_message() -> None:
    asyncio.run(_missing_url_fails_with_a_message())


async def _closing_a_peer_that_stopped_reading_gives_up() -> None:
    stop = asyncio.Event()

    async def handler(
        reader: asyncio.StreamReader, writer: asyncio.StreamWriter
    ) -> None:
        await handshake(reader, writer)
        await stop.wait()  # never reads again
        writer.close()

    server = await asyncio.start_server(handler, "127.0.0.1", 0)
    port = server.sockets[0].getsockname()[1]
    async with server:
        client = await SimpleWebSocketClient.connect(f"ws://127.0.0.1:{port}/")
        # More than the socket buffers hold, so the close frame cannot drain.
        client.writer.write(b"x" * (64 * 1024 * 1024))
        try:
            with patch.object(albedo_ws, "CLOSE_SECONDS", 0.2):
                await asyncio.wait_for(client.close(), 5)
        finally:
            client.writer.transport.abort()
            stop.set()


def test_closing_a_peer_that_stopped_reading_gives_up() -> None:
    # A reconnect closing a socket whose peer went quiet waited on it for good.
    asyncio.run(_closing_a_peer_that_stopped_reading_gives_up())


def test_peer_close_releases_transport_even_if_the_reply_fails() -> None:
    async def run() -> None:
        reader = asyncio.StreamReader()
        writer = MagicMock(spec=asyncio.StreamWriter)
        writer.drain.side_effect = BrokenPipeError
        client = SimpleWebSocketClient(reader, writer)
        reader.feed_data(server_frame(0x8, b""))
        with pytest.raises(albedo_ws.ConnectionClosed):
            await client.recv_bytes()
        writer.close.assert_called_once()
        with pytest.raises(albedo_ws.ConnectionClosed):
            await client.send(b"late")
        writer.write.assert_called_once()

    asyncio.run(run())
