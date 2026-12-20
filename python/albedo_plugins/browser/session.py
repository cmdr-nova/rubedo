"""Browser ownership, target routing and explicit event scopes."""

import asyncio
import contextlib
import json
import os
from collections.abc import Callable
from pathlib import Path
from typing import Never, Protocol, SupportsIndex, Unpack, override
from urllib.parse import SplitResult, urlsplit, urlunsplit
lazy import urllib.request  # One GET at connect time; not worth every kernel's boot.

from albedo_api import HostError
from albedo_plugins.browser import hooks
from albedo_plugins.browser.cleanup import finish_cleanup
from albedo_plugins.browser.errors import (
    BrowserError,
    ConnectionLost,
    TargetGone,
    UnsupportedOperation,
)
from albedo_plugins.browser.page import Page
from albedo_plugins.browser.transport import (
    DEFAULT_MAX_MESSAGE_BYTES,
    JSON,
    CDPSession,
    Connection,
    EventOptions,
    EventScope,
    positive,
)


class _ProcessOwner(Protocol):
    profile: Path

    @property
    def pid(self) -> int | None: ...
    async def wait(self, seconds: float) -> bool: ...
    async def stop(self) -> None: ...


class Browser:
    def __init__(
        self,
        connection: Connection,
        endpoint: str,
        *,
        headers: dict[str, str] | None = None,
        owner: _ProcessOwner | None = None,
    ) -> None:
        self._connection = connection
        self.endpoint = endpoint
        # The daemon's name for this browser's view, once it registered one.
        self.view_id: str | None = None
        self._headers = dict(headers) if headers else None
        self._lifecycle_lock = asyncio.Lock()
        self.version: JSON = {}
        self.cdp = CDPSession(connection)
        self._pages: dict[str, Page] = {}
        self._routes: dict[str, Page] = {}
        self._contexts: set[str] = set()
        self._owner = owner
        self._close_task: asyncio.Task[None] | None = None
        self._idle_task: asyncio.Task[None] | None = None
        # Why the browser closed when its owner did not ask, for later errors.
        self.closed_because: str | None = None

    @property
    def connection(self) -> Connection:
        return self._connection

    @property
    def lifecycle_lock(self) -> asyncio.Lock:
        return self._lifecycle_lock

    @property
    def is_closing(self) -> bool:
        return self._close_task is not None

    def register_route(self, session_id: str, page: Page) -> None:
        self._routes[session_id] = page

    def unregister_route(self, session_id: str, page: Page | None = None) -> None:
        if page is None or self._routes.get(session_id) is page:
            self._routes.pop(session_id, None)

    def page_for_target(self, target_id: str) -> Page | None:
        return self._pages.get(target_id)

    def register_page(self, target_id: str, page: Page) -> None:
        self._pages[target_id] = page

    def unregister_page(self, target_id: str) -> None:
        self._pages.pop(target_id, None)

    def replace_page_target(
        self, old_target_id: str, new_target_id: str, page: Page
    ) -> None:
        self._pages.pop(old_target_id, None)
        self._pages[new_target_id] = page

    async def initialize(self) -> None:
        try:
            self.version = await self.cdp.send("Browser.getVersion")
            await self.cdp.send("Target.setDiscoverTargets", {"discover": True})
        except BaseException:
            await self.disconnect()
            raise

    def handle_event(self, method: str, params: JSON, session_id: str | None) -> None:
        page = self._routes.get(session_id)
        if page is not None and session_id is not None:
            page.handle_event(method, params, session_id)
        if method == "Target.detachedFromTarget":
            sid = params.get("sessionId")
            self._connection.detach_session(sid)
            owner = self._routes.get(sid)
            if owner is not None and isinstance(sid, str):
                owner.handle_detached(sid)
                self._routes.pop(sid, None)
        if method == "Target.targetDestroyed":
            owner = self._pages.get(params.get("targetId"))
            if owner is not None:
                owner.invalidate(destroyed=True)

    async def pages(self) -> list[JSON]:
        result = await self.cdp.send("Target.getTargets")
        return [dict(t) for t in result["targetInfos"] if t["type"] == "page"]

    async def attach(
        self, target_id: str, *, owned: bool = False, prerender: bool = False
    ) -> Page:
        page = self._pages.get(target_id)
        if page is not None and not page.destroyed:
            return page if page.attached else await page.reattach()
        async with self._lifecycle_lock:
            # Another attach may have completed while waiting for the lock.
            page = self._pages.get(target_id)
            if page is not None and not page.destroyed:
                if page.attached:
                    return page
                return await page.reattach_from_browser()
            return await self._attach_new(target_id, owned=owned, prerender=prerender)

    async def attach_target(
        self, target_id: str, *, prerender: bool
    ) -> tuple[str, str | None]:
        """Attach to a page, through its tab when it should be allowed to prerender.

        Chrome refuses speculation-rules prerendering while a client is attached
        to the page target itself. A tab session sees the prerendered page too.
        """
        if not prerender:
            result = await self.cdp.send(
                "Target.attachToTarget", {"targetId": target_id, "flatten": True}
            )
            return result["sessionId"], None
        page = next((t for t in await self.pages() if t["targetId"] == target_id), {})
        tabs = (
            await self.cdp.send("Target.getTargets", {"filter": [{"type": "tab"}]})
        )["targetInfos"]
        # Nothing links a page to its tab but asking the tab, so try likely ones first.
        tabs.sort(key=lambda t: t["url"] != page.get("url"))
        for tab in tabs:
            if tab.get("browserContextId") != page.get("browserContextId"):
                continue
            tab_sid = (
                await self.cdp.send(
                    "Target.attachToTarget",
                    {"targetId": tab["targetId"], "flatten": True},
                )
            )["sessionId"]
            session = CDPSession(self._connection, tab_sid)
            attached = self._connection.subscribe("Target.attachedToTarget", tab_sid)
            try:
                await session.send(
                    "Target.setAutoAttach",
                    {
                        "autoAttach": True,
                        "waitForDebuggerOnStart": False,
                        "flatten": True,
                    },
                )
                child = await attached.next(
                    where=lambda e: "subtype" not in e["targetInfo"], timeout=5
                )
            finally:
                attached.close()
            if child["targetInfo"]["targetId"] == target_id:
                return child["sessionId"], tab_sid
            await self.cdp.send("Target.detachFromTarget", {"sessionId": tab_sid})
        raise TargetGone("No tab holds this page.", target_id=target_id)

    async def _attach_new(
        self, target_id: str, *, owned: bool = False, prerender: bool = False
    ) -> Page:
        sid, tab = await self.attach_target(target_id, prerender=prerender)
        page = Page(self, target_id, sid, owned=owned, tab=tab)
        self._pages[target_id] = page
        self._routes[sid] = page
        if tab is not None:
            self._routes[tab] = page
        try:
            await page.initialize()
        except BaseException:
            self._pages.pop(target_id, None)
            page.invalidate()
            await page.stop_tasks()
            with contextlib.suppress(BrowserError, OSError, TimeoutError):
                await self.cdp.send(
                    "Target.detachFromTarget",
                    {"sessionId": tab or sid},
                    timeout=2,
                )
            raise
        return page

    async def new_page(
        self,
        url: str = "about:blank",
        *,
        context_id: str | None = None,
        prerender: bool = False,
    ) -> Page:
        """Open a tab. prerender=True lets its speculation rules prerender.

        Chrome refuses prerendering while a client is attached to the page itself,
        which is how pages attach by default. With prerender=True the page attaches
        through its tab, and on activation this handle follows the prerendered page:
        page.target_id changes.
        """
        if self.closed_because is not None:
            raise ConnectionLost(self.closed_because)
        params: JSON = {"url": "about:blank"}
        if context_id is not None:
            params["browserContextId"] = context_id
        result = await self.cdp.send("Target.createTarget", params)
        target_id = result["targetId"]
        page = await self.attach(target_id, owned=True, prerender=prerender)
        if url != "about:blank":
            await page.goto(url)
        return page

    async def new_context(self) -> str:
        """Create isolated session storage. Dispose explicitly; disconnect
        leaves it alive."""
        context = (await self.cdp.send("Target.createBrowserContext"))[
            "browserContextId"
        ]
        self._contexts.add(context)
        return context

    async def dispose_context(self, context_id: str) -> None:
        if context_id not in self._contexts:
            raise UnsupportedOperation(
                "Will not dispose a context this connection did not create."
            )
        await self.cdp.send(
            "Target.disposeBrowserContext", {"browserContextId": context_id}
        )
        self._contexts.discard(context_id)

    def events(self, method: str, **options: Unpack[EventOptions]) -> EventScope:
        return EventScope(self.cdp, method, **options)

    async def disconnect(self) -> None:
        """Disconnect only. Pages retain identity/settings for explicit reattach."""
        async with self._lifecycle_lock:
            await self.disconnect_locked()

    async def disconnect_locked(self) -> None:
        for page in list(self._pages.values()):
            page.invalidate()
            await page.stop_tasks()
        await self._connection.close()
        self._routes.clear()

    async def ensure_connection(self, max_message_bytes: int | None = None) -> bool:
        """Called only with the lifecycle lock held. Never launches another process."""
        old = self._connection
        if not old.closed:
            return False
        for page in list(self._pages.values()):
            page.invalidate()
            await page.stop_tasks()
        self._routes.clear()
        await old.close()
        connection = await _open_transport(
            self.endpoint,
            timeout=old.timeout,
            headers=self._headers,
            max_message_bytes=(
                old.max_message_bytes
                if max_message_bytes is None
                else max_message_bytes
            ),
            on_event=self.handle_event,
        )
        cdp = CDPSession(connection)
        try:
            version = await cdp.send("Browser.getVersion")
            await cdp.send("Target.setDiscoverTargets", {"discover": True})
        except BaseException:
            await connection.close()
            raise
        # Transfer only transport ownership; the original Browser retains its
        # process, profiles, contexts and page handles. There is no await below.
        self._connection = connection
        self.cdp = cdp
        self.version = version
        return True

    @property
    def owns_process(self) -> bool:
        """Whether this handle was returned by spawn(), not connect()."""
        return self._owner is not None

    @property
    def pid(self) -> int | None:
        """Launched PID (retained for diagnostics after close), or None for
        connect()."""
        return self._owner.pid if self._owner else None

    @property
    def profile(self) -> Path | None:
        """Owned profile path, or None; only temporary profiles are deleted on close."""
        return self._owner.profile if self._owner else None

    def close_when_idle(self, seconds: float) -> None:
        """Close this spawned browser after seconds with nobody using it."""
        with hooks.unobserved():
            self._idle_task = asyncio.create_task(
                close_when_idle(self, seconds), name="browser-idle"
            )

    async def close_idle(self, reason: str) -> None:
        self.closed_because = reason
        await self.close()

    async def _close(self) -> None:
        async with self._lifecycle_lock:
            await self._close_locked()

    async def _close_locked(self) -> None:
        owner = self._owner
        try:
            if owner is not None and not self._connection.closed:
                # Closing the browser can close the socket before its reply.
                with contextlib.suppress(BrowserError):
                    await self.cdp.send("Browser.close", timeout=2)
                await owner.wait(2)
        finally:
            try:
                await self.disconnect_locked()
            finally:
                if owner is not None:
                    await owner.stop()

    async def close(self) -> None:
        """Disconnect; also stop Chrome and clean temporary data when spawned here.

        Attached browsers are never terminated. Idempotent, including concurrent
        close calls. Cancellation propagates after bounded cleanup completes.
        """
        idle_task = self._idle_task
        if idle_task is not None and idle_task is not asyncio.current_task():
            idle_task.cancel()
        if self._close_task is None or (
            self._close_task.done()
            and (
                self._close_task.cancelled() or self._close_task.exception() is not None
            )
        ):
            self._close_task = asyncio.create_task(self._close(), name="browser-close")
        try:
            await finish_cleanup(self._close_task)
        finally:
            await hooks.unregister(self)

    async def __aenter__(self) -> Browser:
        return self

    async def __aexit__(self, *exc: object) -> None:
        await self.close()

    @override
    def __reduce_ex__(self, protocol: SupportsIndex, /) -> Never:
        raise TypeError(
            "Live browsers cannot be saved; save endpoint and page.descriptor()."
        )


# How long to wait before asking a daemon that did not answer again. Until it
# answers, a person may be using the view, so the browser stays.
RETRY_SECONDS = 60


class _Use(Protocol):
    def idle_seconds(self) -> float: ...


class _Owned(Protocol):
    view_id: str | None

    @property
    def connection(self) -> _Use: ...
    @property
    def is_closing(self) -> bool: ...
    async def close_idle(self, reason: str) -> None: ...


async def close_when_idle(browser: _Owned, seconds: float) -> None:
    """Close a browser spawn() started once nobody has used it for seconds.

    Use is a command or wait the kernel runs on the browser's connection
    (`Connection.using`), or a person's input in its view in the web client,
    which the daemon stamps (robot-docs/browser-view.md). CDP events, the
    view's frames and its keepalives are not use.
    """
    while not browser.is_closing:
        left = seconds - browser.connection.idle_seconds()
        if left > 0:
            await asyncio.sleep(left)
            continue
        try:
            watched = await hooks.input_age(browser)
        except HostError, OSError, RuntimeError, TimeoutError, ValueError:
            await asyncio.sleep(min(RETRY_SECONDS, seconds))
            continue
        # The kernel may have used the browser while the daemon answered.
        left = seconds - min(watched, browser.connection.idle_seconds())
        if left > 0:
            await asyncio.sleep(left)
            continue
        with contextlib.suppress(BrowserError, OSError):
            await browser.close_idle(
                f"spawn() closed this browser after {seconds:g} s without use; "
                "start another with browser.spawn()."
            )
        return


async def _discover_ws_url(
    parsed: SplitResult,
    *,
    timeout: float,
    headers: dict[str, str] | None,
) -> str:
    path = parsed.path.rstrip("/")
    if not path.endswith("/json/version"):
        path += "/json/version"
    discovery = urlunsplit((parsed.scheme, parsed.netloc, path, parsed.query, ""))

    def _get_discovery() -> str:
        _, _, rest = discovery.partition("://")
        req = (
            urllib.request.Request("https://" + rest, headers=headers or {})
            if parsed.scheme == "https"
            else urllib.request.Request("http://" + rest, headers=headers or {})
        )
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        with opener.open(req, timeout=timeout) as resp:
            data = json.loads(resp.read().decode("utf-8"))
            return str(data["webSocketDebuggerUrl"])

    try:
        ws_url = await asyncio.to_thread(_get_discovery)
    except Exception as exc:
        raise ConnectionLost(
            (
                "CDP discovery failed. Start Chrome with a dedicated "
                "debugging profile, or supply a browser WebSocket URL."
            ),
            cause=type(exc).__name__,
        ) from exc
    # Never forward caller-supplied credentials to an arbitrary discovery hostname.
    discovered = urlsplit(ws_url)
    if headers and (
        discovered.hostname != parsed.hostname
        or (parsed.scheme == "https" and discovered.scheme != "wss")
    ):
        raise ConnectionLost(
            "Discovery returned a different host; use its explicit "
            "WebSocket URL with appropriate credentials."
        )
    return ws_url


async def _open_transport(
    endpoint: str,
    *,
    timeout: float,
    headers: dict[str, str] | None,
    max_message_bytes: int,
    on_event: Callable[[str, JSON, str | None], None],
) -> Connection:
    parsed = urlsplit(endpoint)
    if parsed.scheme not in {"http", "https", "ws", "wss"} or not parsed.hostname:
        raise ValueError("Expected an http(s) or ws(s) CDP endpoint")
    ws_url = (
        await _discover_ws_url(parsed, timeout=timeout, headers=headers)
        if parsed.scheme in {"http", "https"}
        else endpoint
    )
    if "/devtools/page/" in ws_url:
        raise ValueError(
            "Use the browser endpoint from /json/version, not a page WebSocket URL"
        )
    return await Connection.open(
        ws_url,
        timeout=timeout,
        headers=headers,
        max_message_bytes=max_message_bytes,
        on_event=on_event,
    )


async def connect(
    endpoint: str | None = None,
    *,
    timeout: float = 15,
    headers: dict[str, str] | None = None,
    max_message_bytes: int = DEFAULT_MAX_MESSAGE_BYTES,
    _view: bool = True,
    _owner: _ProcessOwner | None = None,
) -> Browser:
    """Attach to a browser-level CDP endpoint; do not launch or own its process.

    Accepts an HTTP base URL (discovers /json/version) or a browser WebSocket URL.
    Headers are sent to discovery and the WebSocket handshake, but never saved in
    reconnect descriptors. Environment proxies are deliberately disabled.
    """
    positive(timeout, "timeout")
    endpoint = endpoint or os.environ.get(
        "ALBEDO_BROWSER_CDP_URL", "http://127.0.0.1:9222"
    )
    browser: Browser | None = None

    def dispatch(method: str, params: JSON, session_id: str | None) -> None:
        if browser is not None:
            browser.handle_event(method, params, session_id)

    connection = await _open_transport(
        endpoint,
        timeout=timeout,
        headers=headers,
        max_message_bytes=max_message_bytes,
        on_event=dispatch,
    )
    browser = Browser(connection, endpoint, headers=headers, owner=_owner)
    await browser.initialize()
    if _view:
        await hooks.register(browser, owned=False, headless=None)
    return browser
