"""The browser view through the assembled daemon: a kernel's browser registers
with the daemon, and its WebSocket relay streams frames and carries input. The
helper's own CDP mapping is checked in test/harness/browser/browser_view_test.py."""

import base64
import contextlib
import json
import secrets
import socket
import struct
import urllib.parse
from typing import Any

from harness import Albedo, Provider, Reply, python, text

PAGE = (
    "data:text/html,<input id=q autofocus style='width:300px;height:40px'>"
    "<script>document.addEventListener('mousedown',()=>window.clicked=1)</script>"
)


class ViewSocket:
    """A masked stdlib client that keeps text and binary frames apart."""

    def __init__(self, app: Albedo, path: str) -> None:
        address = urllib.parse.urlsplit(app.base)
        self.socket = socket.create_connection((address.hostname, address.port), 30)
        self.reader = self.socket.makefile("rb")
        key = base64.b64encode(secrets.token_bytes(16)).decode()
        self.socket.sendall(
            (
                f"GET {path} HTTP/1.1\r\nHost: {address.netloc}\r\n"
                "Connection: Upgrade\r\nUpgrade: websocket\r\n"
                f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n"
                f"Authorization: Bearer {app.connection['token']}\r\n\r\n"
            ).encode()
        )
        status = self.reader.readline()
        if b" 101 " not in status:
            self.close()
            raise AssertionError(f"WebSocket upgrade failed: {status!r}")
        while self.reader.readline() not in (b"\r\n", b""):
            pass

    def close(self) -> None:
        self.reader.close()
        self.socket.close()

    def send(self, **message: Any) -> None:
        payload = json.dumps(message).encode()
        mask = secrets.token_bytes(4)
        size = len(payload)
        header = bytes([0x81])
        if size < 126:
            header += bytes([0x80 | size])
        else:
            header += bytes([0x80 | 126]) + struct.pack("!H", size)
        self.socket.sendall(
            header + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        )

    def read_exact(self, size: int) -> bytes:
        value = self.reader.read(size)
        if len(value) != size:
            raise AssertionError("WebSocket closed before a complete frame")
        return value

    def receive(self) -> tuple[str, Any]:
        """The next message, as ("text", object) or ("binary", (meta, jpeg))."""
        while True:
            flags, length = self.read_exact(2)
            opcode = flags & 15
            if length == 126:
                length = struct.unpack("!H", self.read_exact(2))[0]
            elif length == 127:
                length = struct.unpack("!Q", self.read_exact(8))[0]
            payload = self.read_exact(length)
            if opcode == 8:
                raise AssertionError(f"WebSocket closed: {payload!r}")
            if opcode == 1:
                message = json.loads(payload)
                if message.get("type") != "pong":
                    return "text", message
            elif opcode == 2:
                size = struct.unpack("!I", payload[:4])[0]
                meta = json.loads(payload[4 : 4 + size])
                return "binary", (meta, payload[4 + size :])

    def next_frame(self) -> tuple[dict[str, Any], bytes]:
        while True:
            kind, value = self.receive()
            if kind == "binary":
                return value


class Browser:
    def __init__(self) -> None:
        self.app: Albedo
        self.provider: Provider
        self.code = ""

    def __call__(self, request: dict[str, Any]) -> Reply:
        if request["messages"][-1].get("role") == "user":
            return python(self.code)
        return text("done")

    def cell(self, session: str, code: str) -> dict[str, Any]:
        self.code = code
        self.app.prompt(session, "use the browser").close()
        self.app.idle(session)
        results = [
            json.loads(part["value"])
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "tool" and entry["tool"]["name"] == "python"
            for part in entry["content"]
            if part["kind"] == "json" and part["field"] == "result"
        ]
        assert results[-1]["status"] == "ok", results[-1]
        return results[-1]

    def browsers(self, session: str) -> list[dict[str, Any]]:
        with self.app.api(f"/extensions/browser/sessions/{session}") as response:
            return json.loads(response.read())["browsers"]


def test_a_kernel_browser_streams_to_a_viewer_and_takes_input() -> None:
    browser = Browser()
    with Provider(browser) as provider, Albedo(provider) as app:
        browser.app, browser.provider = app, provider
        session = app.session()
        assert browser.browsers(session) == []
        browser.cell(
            session,
            "b = await browser.spawn()\n"
            "p = await b.new_page()\n"
            f"await p.goto({PAGE!r})\n",
        )
        listed = browser.browsers(session)
        assert len(listed) == 1, listed
        assert "endpoint" not in listed[0]
        assert listed[0]["owned"]

        with contextlib.closing(
            ViewSocket(app, f"/extensions/browser/view/{session}/{listed[0]['id']}")
        ) as view:
            kind, ready = view.receive()
            assert (kind, ready["type"]) == ("text", "ready"), ready
            meta, jpeg = view.next_frame()
            assert jpeg.startswith(b"\xff\xd8"), jpeg[:4]
            assert meta["width"] > 0
            view.send(type="ack", seq=meta["seq"])

            # A command outside the list is refused by the daemon, not forwarded.
            view.send(type="evaluate", expression="1")
            while True:
                kind, message = view.receive()
                if kind == "text" and message["type"] == "error":
                    break

            for event in ("down", "up"):
                view.send(
                    type="mouse",
                    event=event,
                    x=40,
                    y=20,
                    button="left",
                    buttons=1 if event == "down" else 0,
                    clickCount=1,
                    modifiers=0,
                    deltaX=0,
                    deltaY=0,
                )
            view.send(type="text", text="from the viewer")
            result = browser.cell(
                session,
                "import asyncio\n"
                "for _ in range(50):\n"
                "    v = await p.evaluate(\"document.getElementById('q').value\")\n"
                "    if v: break\n"
                "    await asyncio.sleep(0.1)\n"
                "print(json.dumps([v, await p.evaluate('window.clicked || 0')]))\n",
            )
            assert json.loads(result["output"]) == ["from the viewer", 1]

            # A browser that dies under the kernel (so nothing unregisters it
            # there) ends the view, and the daemon drops the registration before
            # the viewer can hang up on hearing `closed`.
            browser.cell(session, "b._owner.process.kill()")
            while True:
                kind, message = view.receive()
                if kind == "text" and message["type"] == "closed":
                    break
            view.close()
            assert browser.browsers(session) == []


def mouse(view: ViewSocket) -> None:
    view.send(
        type="mouse",
        event="move",
        x=10,
        y=20,
        button="none",
        buttons=0,
        clickCount=0,
        modifiers=0,
        deltaX=0,
        deltaY=0,
    )


def test_a_viewers_input_keeps_an_idle_spawned_browser_until_it_stops() -> None:
    browser = Browser()
    with Provider(browser) as provider, Albedo(provider) as app:
        browser.app, browser.provider = app, provider
        session = app.session()
        browser.cell(
            session,
            "b = await browser.spawn(idle_timeout=4)\n"
            "p = await b.new_page()\n"
            f"await p.goto({PAGE!r})\n",
        )
        [listed] = browser.browsers(session)
        with contextlib.closing(
            ViewSocket(app, f"/extensions/browser/view/{session}/{listed['id']}")
        ) as view:
            kind, ready = view.receive()
            assert (kind, ready["type"]) == ("text", "ready"), ready
            # The kernel waits without touching the browser while a person
            # moves the mouse, until well past the limit of the kernel's own use.
            mouse(view)
            browser.cell(session, "await asyncio.sleep(3)")
            mouse(view)
            result = browser.cell(
                session, "await asyncio.sleep(2.5)\nprint(b.is_closing)"
            )
            assert result["output"].strip() == "False", result
            # Then nobody: the kernel closes it and the view hears so.
            while True:
                kind, message = view.receive()
                if kind == "text" and message["type"] == "closed":
                    break
        assert browser.browsers(session) == []
        result = browser.cell(session, "print(b.closed_because)")
        assert "without use" in result["output"], result
