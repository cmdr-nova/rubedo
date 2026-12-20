"""A browser spawn() started closes itself once nobody uses it: no command or
wait from the kernel and no input from a person in its web view."""

import asyncio
import contextlib
import json
import math
import shutil
import sys
from collections.abc import AsyncGenerator, Callable
from pathlib import Path
from typing import cast
from unittest import mock
from unittest.mock import AsyncMock, MagicMock

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "python"))

from albedo_api import HostError
from albedo_plugins.browser import connect, hooks, launch, session, spawn, transport
from albedo_plugins.browser.errors import ConnectionLost, WaitTimeout
from albedo_plugins.browser.launch import OwnedChrome
from albedo_plugins.browser.session import Browser
from albedo_plugins.browser.transport import JSON, Connection
from albedo_ws import SimpleWebSocketClient


def chrome_installed() -> bool:
    return any(
        shutil.which(name)
        for name in ("chrome-headless-shell", "chromium", "google-chrome")
    )


class Clock:
    def __init__(self) -> None:
        self.now = 100.0

    def monotonic(self) -> float:
        return self.now


@contextlib.asynccontextmanager
async def fake_connection(
    clock: Clock,
    on_event: Callable[[str, JSON, str | None], None] | None = None,
) -> AsyncGenerator[tuple[Connection, asyncio.StreamReader, asyncio.Queue[bytes]]]:
    reader = asyncio.StreamReader()
    written: asyncio.Queue[bytes] = asyncio.Queue()
    writer = MagicMock(spec=asyncio.StreamWriter)
    writer.write.side_effect = written.put_nowait
    writer.drain = AsyncMock()
    writer.is_closing.return_value = False
    socket = SimpleWebSocketClient(reader, writer, 4096)
    with mock.patch.object(transport, "time", clock):
        opened = Connection(socket, timeout=5, on_event=on_event)
        try:
            yield opened, reader, written
        finally:
            await opened.close()


def feed(reader: asyncio.StreamReader, message: dict[str, object]) -> None:
    payload = json.dumps(message).encode()
    reader.feed_data(bytes((0x81, len(payload))) + payload)


def test_a_command_or_wait_is_use_and_work_events_start_is_not() -> None:
    async def run() -> None:
        clock = Clock()
        started: list[asyncio.Task[JSON]] = []

        def on_event(method: str, params: JSON, session_id: str | None) -> None:
            # What an iframe's setup does: a command started by an event.
            started.append(asyncio.create_task(opened.send("Page.enable")))

        async with fake_connection(clock, on_event) as (opened, reader, written):
            clock.now += 10
            assert opened.idle_seconds() == 10
            sending = asyncio.create_task(opened.send("Page.enable"))
            await written.get()
            clock.now += 5
            assert opened.idle_seconds() == 0
            feed(reader, {"id": 1, "result": {}})
            await sending
            clock.now += 10
            assert opened.idle_seconds() == 10

            feed(reader, {"method": "Target.attachedToTarget", "params": {}})
            await written.get()
            clock.now += 5
            feed(reader, {"id": 2, "result": {}})
            await started[0]
            assert opened.idle_seconds() == 15

            subscription = opened.subscribe("Page.loadEventFired", None)
            waiting = asyncio.create_task(subscription.next(timeout=5))
            feed(reader, {"method": "Page.loadEventFired", "params": {}})
            await waiting
            assert opened.idle_seconds() == 0

    asyncio.run(run())


class FakeBrowser:
    """What close_when_idle reads of a Browser, with its idle time set by hand."""

    def __init__(self) -> None:
        self.view_id: str | None = "view"
        self.idle = 0.0
        self.closed: list[str] = []
        self.connection = self

    def idle_seconds(self) -> float:
        return self.idle

    @property
    def is_closing(self) -> bool:
        return bool(self.closed)

    async def close_idle(self, reason: str) -> None:
        self.closed.append(reason)


async def settle(task: asyncio.Task[None], seconds: float) -> None:
    with contextlib.suppress(TimeoutError):
        await asyncio.wait_for(asyncio.shield(task), seconds)


def test_it_closes_only_once_neither_the_kernel_nor_a_viewer_used_it() -> None:
    async def run() -> None:
        browser = FakeBrowser()
        seen = [0.0]

        async def input_age(_: object) -> float:
            return seen[0]

        with mock.patch.object(hooks, "input_age", input_age):
            task = asyncio.create_task(session.close_when_idle(browser, 0.2))
            # The kernel is using it (a long wait, say).
            await settle(task, 0.4)
            assert browser.closed == []
            # The kernel is done, but a person is driving the view.
            browser.idle = 1.0
            await settle(task, 0.3)
            assert browser.closed == []
            seen[0] = math.inf
            await settle(task, 0.5)
            assert task.done()
            assert "0.2 s without use" in browser.closed[0]

    asyncio.run(run())


def test_an_unknown_or_malformed_answer_keeps_the_browser_and_retries() -> None:
    async def run() -> None:
        browser = FakeBrowser()
        browser.idle = 1.0
        replies: list[object] = [
            HostError("unavailable", "the browser registry is unavailable"),
            TimeoutError(),
            None,
            {},
            {"input_ms_ago": "1"},
            {"input_ms_ago": True},
            {"input_ms_ago": -5},
            {"input_ms_ago": None},
        ]
        calls = 0

        async def host(method: str, args: dict[str, object]) -> object:
            nonlocal calls
            calls += 1
            reply = replies.pop(0)
            if isinstance(reply, BaseException):
                raise reply
            assert not browser.closed, "closed before the daemon said nobody"
            return reply

        with (
            mock.patch.object(hooks, "host", host),
            mock.patch.object(session, "RETRY_SECONDS", 0.01),
        ):
            await asyncio.wait_for(session.close_when_idle(browser, 0.2), 5)
        assert calls == 8 and replies == []
        assert len(browser.closed) == 1

    asyncio.run(run())


def test_input_age_reads_the_daemons_answer() -> None:
    async def run() -> None:
        calls: list[tuple[str, dict[str, object]]] = []
        replies: list[object] = [
            {"input_ms_ago": 1500},
            {"input_ms_ago": None},
            {"input_ms_ago": 1.5},
            ["input_ms_ago", 0],
        ]

        async def host(method: str, args: dict[str, object]) -> object:
            calls.append((method, args))
            return replies.pop(0)

        browser = FakeBrowser()
        with mock.patch.object(hooks, "host", host):
            assert await hooks.input_age(browser) == pytest.approx(1.5)
            assert await hooks.input_age(browser) == math.inf
            for _ in range(2):
                with pytest.raises(ValueError, match="browser.activity answered"):
                    await hooks.input_age(browser)
            browser.view_id = None
            assert await hooks.input_age(browser) == math.inf
        assert calls == [("browser.activity", {"id": "view"})] * 4

    asyncio.run(run())


class FakeOwner:
    def require_running(self, message: str) -> None:
        pass


class ArmedBrowser:
    def __init__(self) -> None:
        self.armed: list[float] = []

    def close_when_idle(self, seconds: float) -> None:
        self.armed.append(seconds)


@pytest.mark.parametrize("headless", [True, False])
def test_every_spawn_is_armed_whether_headless_or_not(headless: bool) -> None:
    async def run() -> None:
        registered = AsyncMock()
        with mock.patch.object(hooks, "register", registered):
            for idle_timeout, armed in ((300, [300]), (None, [])):
                browser = ArmedBrowser()
                await launch._finalize_spawn(
                    cast("OwnedChrome", FakeOwner()),
                    cast("Browser", browser),
                    headless=headless,
                    idle_timeout=idle_timeout,
                )
                assert browser.armed == armed
        assert registered.await_count == 2

    asyncio.run(run())


def test_a_spawned_browser_outlives_a_long_wait_then_closes_itself() -> None:
    async def run() -> None:
        if not chrome_installed():
            pytest.skip("No Chrome or Chromium installed on this system")
        b = await spawn(idle_timeout=0.5)
        attached = None
        try:
            page = await b.new_page()
            await page.goto("data:text/html,<p>quiet</p>")
            # Polls further apart than the idle limit send nothing between
            # them; the wait still holds the browser open.
            with pytest.raises(WaitTimeout):
                await page.wait_for(
                    role="button", name="never", timeout=1.6, interval=0.8
                )
            assert not b.is_closing
            # Another handle attached to it is never closed for idleness.
            attached = await connect(b.endpoint)
            assert attached._idle_task is None
            owner, profile, idling = b._owner, b.profile, b._idle_task
            assert isinstance(owner, OwnedChrome) and owner.process is not None
            assert profile is not None and idling is not None
            await asyncio.wait_for(idling, 10)
            assert owner.process.poll() is not None
            assert not profile.exists()
            with pytest.raises(ConnectionLost, match="without use"):
                await page.observe()
            with pytest.raises(ConnectionLost, match="without use"):
                await page.reattach()
            with pytest.raises(ConnectionLost, match="without use"):
                await b.new_page()
        finally:
            if attached is not None:
                await attached.disconnect()
            await b.close()

    asyncio.run(run())


def test_idle_timeout_none_watches_nothing() -> None:
    async def run() -> None:
        if not chrome_installed():
            pytest.skip("No Chrome or Chromium installed on this system")
        b = await spawn(idle_timeout=None)
        try:
            assert b._idle_task is None
        finally:
            await b.close()

    asyncio.run(run())
