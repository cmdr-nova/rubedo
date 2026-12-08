"""The browser view helper streams a real Chrome and drives it from a viewer.

`albedo_browser_view.py` is the daemon's side of the view: the daemon opens it
with a browser's CDP endpoint and relays its packets to a WebSocket client.
These scenarios run the helper itself, so they see the protocol the daemon and
the web client share (robot-docs/browser-view.md).
"""

import asyncio
import base64
import contextlib
import json
import shutil
import struct
import sys
from collections.abc import AsyncGenerator, Awaitable, Callable
from pathlib import Path
from typing import Any

import pytest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "python"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from albedo_plugins.browser import spawn  # noqa: E402
from albedo_plugins.browser.page import Page  # noqa: E402
from albedo_plugins.browser.session import Browser  # noqa: E402
from ws_support import handshake, read_frame, server_frame  # noqa: E402

HELPER = ROOT / "python/albedo_browser_view.py"

PAGE = (
    "<!doctype html><title>View</title>"
    "<style>html,body{margin:0}</style>"
    "<input id=field style='position:fixed;left:0;top:0;width:300px;height:40px;"
    "font-size:20px;border:0;padding:0'>"
    "<script>addEventListener('mousedown',e=>{window.clicked=[e.clientX,e.clientY]})</script>"
)

FRAME_TEXT = 0
FRAME_BINARY = 1
FRAME_GONE = 2
READ_SECONDS = 30


def has_chrome() -> bool:
    return any(
        shutil.which(name)
        for name in ("chrome-headless-shell", "chromium", "google-chrome")
    )


class Viewer:
    """The daemon's side of one helper: {packet, 4} frames over stdio."""

    def __init__(self, endpoint: str) -> None:
        self.endpoint = endpoint
        self.process: asyncio.subprocess.Process | None = None
        self.errors: list[str] = []
        self._stderr: asyncio.Task[None] | None = None

    async def start(self) -> Viewer:
        self.process = await asyncio.create_subprocess_exec(
            sys.executable,
            "-u",
            str(HELPER),
            self.endpoint,
            stdin=asyncio.subprocess.PIPE,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        self._stderr = asyncio.create_task(self._collect())
        return self

    async def _collect(self) -> None:
        assert self.process is not None and self.process.stderr is not None
        while True:
            line = await self.process.stderr.readline()
            if not line:
                return
            self.errors.append(line.decode("utf-8", "replace"))

    async def read(self, seconds: float = READ_SECONDS) -> tuple[int, bytes]:
        assert self.process is not None and self.process.stdout is not None
        header = await asyncio.wait_for(self.process.stdout.readexactly(4), seconds)
        (length,) = struct.unpack("!I", header)
        frame = await asyncio.wait_for(self.process.stdout.readexactly(length), seconds)
        return frame[0], frame[1:]

    async def text(self, seconds: float = READ_SECONDS) -> dict[str, Any]:
        kind, payload = await self.read(seconds)
        assert kind == FRAME_TEXT, payload
        return json.loads(payload)

    async def binary(
        self, seconds: float = READ_SECONDS
    ) -> tuple[dict[str, Any], bytes]:
        kind, payload = await self.read(seconds)
        assert kind == FRAME_BINARY, payload[:80]
        (size,) = struct.unpack("!I", payload[:4])
        return json.loads(payload[4 : 4 + size]), payload[4 + size :]

    async def send(self, message: dict[str, Any]) -> None:
        assert self.process is not None and self.process.stdin is not None
        payload = json.dumps(message).encode()
        self.process.stdin.write(struct.pack("!I", len(payload)) + payload)
        await self.process.stdin.drain()

    async def frame_for(self, target: str) -> tuple[dict[str, Any], bytes]:
        """The next frame of `target`, acking the frames of any other page."""
        while True:
            meta, jpeg = await self.binary()
            await self.send({"type": "ack", "seq": meta["seq"]})
            if meta["target"] == target:
                return meta, jpeg

    async def message(self, done: Callable[[dict[str, Any]], Any]) -> dict[str, Any]:
        """The next text message `done` accepts, acking any frame before it."""
        while True:
            frame = await self.read()
            if frame[0] == FRAME_BINARY:
                payload = frame[1]
                (size,) = struct.unpack("!I", payload[:4])
                meta = json.loads(payload[4 : 4 + size])
                await self.send({"type": "ack", "seq": meta["seq"]})
                continue
            message = json.loads(frame[1])
            if done(message):
                return message

    async def stop(self) -> None:
        if self.process is not None and self.process.returncode is None:
            self.process.kill()
            await self.process.wait()
        if self._stderr is not None:
            self._stderr.cancel()


JPEG = b"\xff\xd8 one frame"


async def eager_browser(
    reader: asyncio.StreamReader, writer: asyncio.StreamWriter
) -> None:
    """A CDP peer with one page that answers every command. Its first
    screencast frame goes out in the same write as the reply that starts the
    screencast, so the helper has read the frame before it can announce
    anything: Chrome does this now and then, a real one cannot be made to."""
    await handshake(reader, writer)
    try:
        while True:
            try:
                opcode, payload = await read_frame(reader)
            except asyncio.IncompleteReadError:
                return  # the helper was stopped
            if opcode == 0x8:
                return
            if opcode != 0x1:
                continue
            command = json.loads(payload)
            result: dict[str, object] = {}
            events: list[dict[str, object]] = []
            if command["method"] == "Target.getTargets":
                page = {"targetId": "T", "type": "page", "title": "View", "url": "x:y"}
                result = {"targetInfos": [page]}
            elif command["method"] == "Target.attachToTarget":
                result = {"sessionId": "S"}
            elif command["method"] == "Page.startScreencast":
                frame = {
                    "data": base64.b64encode(JPEG).decode(),
                    "metadata": {"deviceWidth": 8, "deviceHeight": 6},
                    "sessionId": 1,
                }
                events = [
                    {
                        "method": "Page.screencastFrame",
                        "sessionId": "S",
                        "params": frame,
                    }
                ]
            writer.write(
                b"".join(
                    server_frame(0x1, json.dumps(message).encode())
                    for message in [{"id": command["id"], "result": result}, *events]
                )
            )
            await writer.drain()
    finally:
        writer.close()


def test_a_frame_read_before_ready_is_sent_after_it() -> None:
    async def run() -> None:
        server = await asyncio.start_server(eager_browser, "127.0.0.1", 0)
        # Closed after the viewer stops: the peer serves until the helper leaves.
        try:
            port = server.sockets[0].getsockname()[1]
            viewer = await Viewer(f"ws://127.0.0.1:{port}/").start()
            try:
                ready = await viewer.text()
                assert (ready["type"], ready["active"]) == ("ready", "T"), ready
                # The frame was held, not dropped: Chrome sends the next one only
                # when the page changes.
                meta, jpeg = await viewer.binary()
                assert (meta["seq"], meta["target"], jpeg) == (1, "T", JPEG)
            finally:
                await viewer.stop()
        finally:
            server.close()

    asyncio.run(run())


class View:
    """A headless browser showing PAGE, and the viewers opened on it."""

    def __init__(self, browser: Browser, page: Page) -> None:
        self.browser, self.page = browser, page
        self.viewers: list[Viewer] = []

    async def open_view(self) -> Viewer:
        viewer = await Viewer(self.browser.endpoint).start()
        self.viewers.append(viewer)
        return viewer


@contextlib.asynccontextmanager
async def browser_view() -> AsyncGenerator[View]:
    browser = await spawn(headless=True)
    try:
        page = await browser.new_page()
        await page.goto("data:text/html," + PAGE)
        view = View(browser, page)
        try:
            yield view
        finally:
            for viewer in view.viewers:
                await viewer.stop()
    finally:
        await browser.close()


needs_chrome = pytest.mark.skipif(
    not has_chrome(), reason="No Chrome or Chromium installed on this system"
)


@needs_chrome
def test_a_viewer_sees_frames_and_drives_the_page() -> None:
    async def run() -> None:
        async with browser_view() as view:
            viewer = await view.open_view()
            ready = await viewer.text()
            assert ready["type"] == "ready", viewer.errors
            mine = [item for item in ready["targets"] if item["title"] == "View"]
            assert mine, f"the page target was not announced: {ready}"
            target = mine[0]["id"]
            # The newest page target is watched, which need not be the test's page.
            if ready["active"] != target:
                await viewer.send({"type": "target", "id": target})
                switched = await viewer.message(
                    lambda message: (
                        message["type"] == "targets" and message["active"] == target
                    )
                )
                assert switched["active"] == target

            meta, jpeg = await viewer.frame_for(target)
            assert (meta["target"], meta["width"] > 0) == (target, True)
            assert jpeg.startswith(b"\xff\xd8"), "a frame is a JPEG"
            # Acking the frame releases the next one Chrome captures, and Chrome
            # captures only when the page changes.
            await view.page.evaluate("document.body.style.background = '#eeeeee'")
            following, _ = await viewer.frame_for(target)
            assert following["seq"] > meta["seq"]

            await viewer.send(
                {
                    "type": "mouse",
                    "event": "down",
                    "x": 30,
                    "y": 20,
                    "button": "left",
                    "buttons": 1,
                    "clickCount": 1,
                    "modifiers": 0,
                }
            )
            await viewer.send(
                {
                    "type": "mouse",
                    "event": "up",
                    "x": 30,
                    "y": 20,
                    "button": "left",
                    "buttons": 0,
                    "clickCount": 1,
                    "modifiers": 0,
                }
            )
            await viewer.send({"type": "text", "text": "hello"})
            pressed = await wait_for(
                lambda: view.page.evaluate(
                    "[window.clicked, document.querySelector('#field').value]"
                ),
                lambda value: value == [[30, 20], "hello"],
            )
            assert pressed == [[30, 20], "hello"]

            # Ending the browser reports it gone (the daemon then drops the
            # registration) instead of leaving the view waiting.
            await view.browser.close()
            assert await next_gone(viewer)
            assert viewer.process is not None
            assert await asyncio.wait_for(viewer.process.wait(), READ_SECONDS) == 0

    asyncio.run(run())


@needs_chrome
def test_a_viewer_exits_when_the_daemon_hangs_up() -> None:
    async def run() -> None:
        async with browser_view() as view:
            viewer = await view.open_view()
            assert (await viewer.text())["type"] == "ready", viewer.errors
            assert viewer.process is not None and viewer.process.stdin is not None
            viewer.process.stdin.close()
            assert await asyncio.wait_for(viewer.process.wait(), READ_SECONDS) == 0

    asyncio.run(run())


async def next_gone(viewer: Viewer) -> str:
    """The browser-gone report, past anything the browser sent before it."""
    while True:
        kind, payload = await viewer.read()
        if kind == FRAME_GONE:
            return payload.decode()


async def wait_for(
    read: Callable[[], Awaitable[Any]],
    done: Callable[[Any], Any],
    seconds: float = 15,
) -> Any:
    """`read` until `done(value)`, so a slow page never fails the test."""
    deadline = asyncio.get_running_loop().time() + seconds
    while True:
        value = await read()
        if done(value):
            return value
        if asyncio.get_running_loop().time() > deadline:
            pytest.fail(f"the page never reached the expected state: {value!r}")
        await asyncio.sleep(0.05)
