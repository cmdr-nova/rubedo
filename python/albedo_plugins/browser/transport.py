"""One reader owns the socket. It never awaits a consumer or user callback."""

import asyncio
import contextlib
import contextvars
import json
import math
import time
from collections import deque
from collections.abc import Awaitable, Callable, Generator, Mapping
from dataclasses import dataclass
from typing import Any, Never, Protocol, SupportsIndex, TypedDict, overload, override

from albedo_plugins.browser.errors import (
    BrowserError,
    CommandTimeout,
    ConnectionLost,
    EventOverflow,
    ProtocolError,
    WaitTimeout,
)
from albedo_ws import ConnectionClosed, SimpleWebSocketClient

JSON = dict[str, Any]
type FrozenJSON = frozendict[str, Any]  # noqa: AL021  # dynamic CDP JSON payload
DEFAULT_MAX_MESSAGE_BYTES = 16 * 1024 * 1024
DEFAULT_EVENT_CAPACITY = 256
DEFAULT_EVENT_MAX_BYTES = 2 * 1024 * 1024

# Set in the reader, so tasks it starts from events (an iframe's setup, say)
# are not taken for someone using the browser.
_FROM_EVENTS = contextvars.ContextVar("browser_from_events", default=False)


@overload
def freeze_json(value: Mapping[str, object]) -> FrozenJSON: ...


@overload
def freeze_json(value: list[object]) -> tuple[object, ...]: ...


@overload
def freeze_json(value: object) -> object: ...


def freeze_json(value: object) -> object:
    """Freeze nested JSON mappings and arrays into immutable frozendict/tuple."""
    if isinstance(value, Mapping):
        return frozendict((k, freeze_json(v)) for k, v in value.items())
    if isinstance(value, list):
        return tuple(freeze_json(item) for item in value)
    return value


@dataclass(frozen=True)
class _PendingCommand:
    session_id: str | None
    reply: asyncio.Future[JSON]


def positive(value: float, name: str) -> float:
    if isinstance(value, bool) or not math.isfinite(value) or value <= 0:
        raise ValueError(f"{name} must be finite and positive")
    return value


class Subscription:
    def __init__(
        self,
        connection: Connection,
        method: str,
        session_id: str | None,
        capacity: int,
        max_bytes: int,
    ) -> None:
        if capacity < 1 or max_bytes < 1:
            raise ValueError("event capacity and max_bytes must be positive")
        self.connection = connection
        self.method = method
        self.session_id = session_id
        self.capacity = capacity
        self.max_bytes = max_bytes
        self._queue: deque[tuple[FrozenJSON, int]] = deque()
        self._ready = asyncio.Event()
        self._bytes = 0
        self._error: BrowserError | None = None
        self._closed = False

    def push(self, params: FrozenJSON, size: int) -> None:
        if self._closed:
            return
        if len(self._queue) >= self.capacity or self._bytes + size > self.max_bytes:
            self.fail(
                EventOverflow(
                    "Event buffer overflowed; this subscription is no longer complete.",
                    method=self.method,
                    capacity=self.capacity,
                    max_bytes=self.max_bytes,
                    recovery=(
                        "Create a new subscription; do not assume no event occurred."
                    ),
                )
            )
            return
        self._queue.append((params, size))
        self._ready.set()
        self._bytes += size

    def fail(self, error: BrowserError) -> None:
        self._error = error
        self.close()

    def close(self) -> None:
        self._closed = True
        self.connection.unsubscribe(self)
        self._queue.clear()
        self._bytes = 0
        self._ready.set()

    async def _next_matching(
        self, where: Callable[[FrozenJSON], bool] | None
    ) -> FrozenJSON:
        while True:
            if self._error is not None:
                raise self._error
            if self._closed:
                raise ConnectionLost("Event subscription is closed.")
            if not self._queue:
                self._ready.clear()
                await self._ready.wait()
                continue
            params, size = self._queue.popleft()
            self._bytes -= size
            if where is None or where(params):
                return params

    async def next(
        self,
        *,
        where: Callable[[FrozenJSON], bool] | None = None,
        timeout: float = 10,
    ) -> FrozenJSON:
        """Return one payload. A predicate consumes unmatched events on this stream."""
        positive(timeout, "timeout")
        try:
            async with asyncio.timeout(timeout):
                with self.connection.using():
                    return await self._next_matching(where)
        except TimeoutError as exc:
            raise WaitTimeout(
                "No matching event before the deadline.", method=self.method
            ) from exc

    def drain(self) -> list[FrozenJSON]:
        """Take the currently buffered payloads without waiting."""
        if self._error is not None:
            raise self._error
        result = [params for params, _ in self._queue]
        self._queue.clear()
        self._bytes = 0
        return result

    @override
    def __reduce_ex__(self, protocol: SupportsIndex, /) -> Never:
        raise TypeError(
            "Live event subscriptions cannot be saved; drain them to ordinary data."
        )


class Connection:
    def __init__(
        self,
        socket: SimpleWebSocketClient,
        *,
        timeout: float,
        max_message_bytes: int = DEFAULT_MAX_MESSAGE_BYTES,
        on_event: Callable[[str, JSON, str | None], None] | None = None,
    ) -> None:
        self.socket = socket
        self.max_message_bytes = max_message_bytes
        self._detached_sessions: set[str] = set()
        self.timeout = positive(timeout, "timeout")
        self._next_id = 0
        self._pending: dict[int, _PendingCommand] = {}
        self._subscriptions: set[Subscription] = set()
        self._closed: ConnectionLost | None = None
        self._on_event = on_event
        self._in_use = 0
        self._last_used = time.monotonic()
        self._reader = asyncio.create_task(self._read(), name="browser-cdp-reader")

    @classmethod
    async def open(
        cls,
        url: str,
        *,
        timeout: float = 15,
        headers: dict[str, str] | None = None,
        max_message_bytes: int = DEFAULT_MAX_MESSAGE_BYTES,
        on_event: Callable[[str, JSON, str | None], None] | None = None,
    ) -> Connection:
        positive(timeout, "timeout")
        if max_message_bytes < 1024:
            raise ValueError("max_message_bytes must be at least 1024")
        try:
            socket = await SimpleWebSocketClient.connect(
                url,
                headers=headers,
                timeout=timeout,
                max_message_bytes=max_message_bytes,
            )
        except Exception as exc:
            raise ConnectionLost(
                "Could not open the CDP WebSocket.", cause=type(exc).__name__
            ) from exc
        return cls(
            socket,
            timeout=timeout,
            max_message_bytes=max_message_bytes,
            on_event=on_event,
        )

    @property
    def closed(self) -> bool:
        return self._closed is not None

    @property
    def close_error(self) -> ConnectionLost | None:
        return self._closed

    @contextlib.contextmanager
    def using(self) -> Generator[None]:
        """Marks a command or wait as use of the browser, unless events started it."""
        if _FROM_EVENTS.get():
            yield
            return
        self._in_use += 1
        self._last_used = time.monotonic()
        try:
            yield
        finally:
            self._in_use -= 1
            self._last_used = time.monotonic()

    def idle_seconds(self) -> float:
        """Seconds since the last command or wait ended, 0 while one runs."""
        if self._in_use:
            return 0.0
        return time.monotonic() - self._last_used

    def unsubscribe(self, sub: Subscription) -> None:
        self._subscriptions.discard(sub)

    def subscribe(
        self,
        method: str,
        session_id: str | None,
        *,
        capacity: int = DEFAULT_EVENT_CAPACITY,
        max_bytes: int = DEFAULT_EVENT_MAX_BYTES,
    ) -> Subscription:
        if self._closed is not None:
            raise self._closed
        if session_id in self._detached_sessions:
            raise ConnectionLost(
                "Target session detached; use await page.reattach().",
                session_id=session_id,
            )
        if len(self._subscriptions) >= 64:
            raise ValueError("At most 64 live event subscriptions per connection")
        sub = Subscription(self, method, session_id, capacity, max_bytes)
        self._subscriptions.add(sub)
        return sub

    def _validate_send(self, method: str, session_id: str | None) -> None:
        if self._closed is not None:
            raise self._closed
        if session_id in self._detached_sessions:
            raise ConnectionLost(
                "Target session detached; use await page.reattach().",
                session_id=session_id,
            )
        if not isinstance(method, str) or "." not in method:
            raise ValueError("method must be a CDP Domain.command name")
        if len(self._pending) >= 256:
            raise ValueError("At most 256 in-flight CDP commands per connection")

    @staticmethod
    def _unwrap_reply(method: str, reply: JSON) -> JSON:
        if "error" in reply:
            error = reply["error"]
            raise ProtocolError(
                error.get("message", "CDP command failed"),
                method=method,
                code=error.get("code"),
                data=error.get("data"),
            )
        return reply.get("result", {})

    async def send(
        self,
        method: str,
        params: Mapping[str, object] | None = None,
        *,
        session_id: str | None = None,
        timeout: float | None = None,
    ) -> JSON:
        duration = positive(self.timeout if timeout is None else timeout, "timeout")
        self._validate_send(method, session_id)
        self._next_id += 1
        request_id = self._next_id
        request: JSON = {"id": request_id, "method": method, "params": params or {}}
        if session_id is not None:
            request["sessionId"] = session_id
        encoded = json.dumps(request, allow_nan=False)
        future: asyncio.Future[JSON] = asyncio.get_running_loop().create_future()
        self._pending[request_id] = _PendingCommand(session_id, future)
        sent = False
        try:
            with self.using():
                async with asyncio.timeout(duration):
                    sent = True
                    await self.socket.send(encoded)
                    reply = await future
        except TimeoutError as exc:
            raise CommandTimeout(
                "CDP command exceeded its deadline; it was not replayed.",
                method=method,
                may_have_executed=sent,
                timeout=duration,
            ) from exc
        except ConnectionClosed as exc:
            raise ConnectionLost(
                "CDP connection closed.", method=method, may_have_executed=sent
            ) from exc
        finally:
            self._pending.pop(request_id, None)
            if not future.done():
                future.cancel()
            elif not future.cancelled():
                future.exception()
        return self._unwrap_reply(method, reply)

    def detach_session(self, session_id: str | None) -> None:
        if session_id is None:
            return
        self._detached_sessions.add(session_id)
        error = ConnectionLost(
            "Target session detached; use await page.reattach().", session_id=session_id
        )
        for command in self._pending.values():
            if command.session_id == session_id and not command.reply.done():
                command.reply.set_exception(error)
        for sub in tuple(self._subscriptions):
            if sub.session_id == session_id:
                sub.fail(error)

    def _fail(self, error: ConnectionLost) -> None:
        if self._closed is not None:
            return
        self._closed = error
        for command in self._pending.values():
            if not command.reply.done():
                command.reply.set_exception(error)
        for sub in tuple(self._subscriptions):
            sub.fail(error)

    def _dispatch_raw(self, raw: bytes) -> None:
        message = json.loads(raw.decode("utf-8", errors="replace"))
        if not isinstance(message, dict):
            raise TypeError("CDP message is not an object")
        if "id" in message:
            command = self._pending.get(message["id"])
            if command is not None and not command.reply.done():
                command.reply.set_result(message)
            return
        method = message.get("method", "")
        params = message.get("params", {})
        session_id = message.get("sessionId")
        if self._on_event is not None:
            self._on_event(method, params, session_id)
        matching = [
            sub
            for sub in tuple(self._subscriptions)
            if sub.method == method and sub.session_id == session_id
        ]
        if matching:
            frozen: FrozenJSON = freeze_json(params)
            for sub in matching:
                sub.push(frozen, len(raw))

    def _read_connection_lost(self, exc: Exception) -> ConnectionLost:
        details: JSON = {
            "cause": type(exc).__name__,
            "max_message_bytes": self.max_message_bytes,
        }
        if isinstance(exc, ConnectionClosed):
            close = (
                exc.sent
                if exc.sent and exc.sent.code == 1009
                else (exc.rcvd or exc.sent)
            )
            if close is not None:
                details.update(close_code=close.code, close_reason=close.reason)
        if details.get("close_code") == 1009:
            message = (
                "CDP message exceeded max_message_bytes; event history has a gap. "
                "Reattach explicitly with a larger finite max_message_bytes budget."
            )
        else:
            message = (
                "CDP reader stopped; event history has a gap. "
                "Use await page.reattach()."
            )
        return ConnectionLost(message, **details)

    async def _read(self) -> None:
        _FROM_EVENTS.set(True)
        try:
            while True:
                raw = await self.socket.recv_bytes()
                self._dispatch_raw(raw)
        except asyncio.CancelledError:
            raise
        except Exception as exc:  # noqa: BLE001 -- fail pending CDP requests on any reader error
            self._fail(self._read_connection_lost(exc))
        finally:
            self._fail(ConnectionLost("CDP disconnected; event history has a gap."))
            await self.socket.close()

    async def close(self) -> None:
        self._fail(ConnectionLost("CDP connection explicitly disconnected."))
        try:
            await self.socket.close()
        finally:
            self._reader.cancel()
            await asyncio.gather(self._reader, return_exceptions=True)

    @override
    def __reduce_ex__(self, protocol: SupportsIndex, /) -> Never:
        raise TypeError(
            "A live CDP connection cannot be saved; save a reconnect descriptor."
        )


class CDPSession:
    """A session-bound escape hatch. Raw commands bypass high-level safety checks."""

    def __init__(self, connection: Connection, session_id: str | None = None) -> None:
        self.connection = connection
        self.session_id = session_id

    async def send(
        self,
        method: str,
        params: Mapping[str, object] | None = None,
        *,
        timeout: float | None = None,
    ) -> JSON:
        return await self.connection.send(
            method, params, session_id=self.session_id, timeout=timeout
        )


class EventOptions(TypedDict, total=False):
    capacity: int
    max_bytes: int
    enable: bool


class EventScope:
    """Explicit event subscription scope, separate from observation and interaction."""

    def __init__(
        self,
        cdp: CDPSession,
        method: str,
        *,
        capacity: int = DEFAULT_EVENT_CAPACITY,
        max_bytes: int = DEFAULT_EVENT_MAX_BYTES,
        enable: bool = True,
    ) -> None:
        self.cdp = cdp
        self.method = method
        self.capacity = capacity
        self.max_bytes = max_bytes
        self.enable = enable
        self.subscription: Subscription | None = None

    async def __aenter__(self) -> Subscription:
        if self.subscription is not None:
            raise RuntimeError("An event scope cannot be entered twice")
        subscription = self.cdp.connection.subscribe(
            self.method,
            self.cdp.session_id,
            capacity=self.capacity,
            max_bytes=self.max_bytes,
        )
        self.subscription = subscription
        try:
            if self.enable:
                domain = self.method.partition(".")[0]
                if domain not in {
                    "Network",
                    "Runtime",
                    "Page",
                    "DOM",
                    "Accessibility",
                    "Log",
                    "Performance",
                    "Security",
                }:
                    raise ValueError(
                        f"Enable {domain} explicitly with CDP, then use enable=False"
                    )
                await self.cdp.send(f"{domain}.enable")
        except BaseException:
            subscription.close()
            raise
        else:
            return subscription

    async def __aexit__(self, *exc: object) -> None:
        if self.subscription is not None:
            self.subscription.close()


# A closed list, not "anything beginning with Emulation.set". Each entry has
# replacement semantics. Clear commands share a key with their matching setter.
RECOVERY_SETTINGS = frozendict(
    {
        "Emulation.setDeviceMetricsOverride": "metrics",
        "Emulation.clearDeviceMetricsOverride": "metrics",
        "Emulation.setTouchEmulationEnabled": "touch",
        "Emulation.setEmulatedMedia": "media",
        "Emulation.setTimezoneOverride": "timezone",
        "Emulation.setLocaleOverride": "locale",
        "Emulation.setUserAgentOverride": "user_agent",
        "Network.setUserAgentOverride": "user_agent",
        "Emulation.setGeolocationOverride": "geolocation",
        "Emulation.clearGeolocationOverride": "geolocation",
        "Emulation.setCPUThrottlingRate": "cpu",
        "Emulation.setDefaultBackgroundColorOverride": "background",
        "Emulation.setEmulatedVisionDeficiency": "vision",
    }
)
MAX_RECOVERY_SETTINGS_BYTES = 256 * 1024


class RecoverySetting(TypedDict):
    method: str
    params: FrozenJSON


class _RecoverablePage(Protocol):
    cdp: PageCDPSession

    async def apply_recovery_setting(
        self,
        session: PageCDPSession,
        key: str,
        method: str,
        payload: FrozenJSON,
        *,
        max_bytes: int,
        send_fn: Callable[[], Awaitable[JSON]],
    ) -> JSON: ...


class PageCDPSession(CDPSession):
    """Raw CDP plus retention of the documented root-page emulation setters.

    Sending still happens exactly once. Settings are saved only after success.
    A saved CDPSession is tied to its original attachment, never silently rebound.
    """

    def __init__(
        self, page: _RecoverablePage, connection: Connection, session_id: str
    ) -> None:
        super().__init__(connection, session_id)
        self.page = page

    @override
    async def send(
        self,
        method: str,
        params: Mapping[str, object] | None = None,
        *,
        timeout: float | None = None,
    ) -> JSON:
        if self is not self.page.cdp:
            raise ConnectionLost(
                "This CDP session was replaced; use page.cdp after reattachment."
            )
        key = RECOVERY_SETTINGS.get(method)
        if key is None:
            return await super().send(method, params, timeout=timeout)
        # Serialize configuration and reattachment, so a late acknowledgement
        # cannot overwrite a newer intended setting. Freeze before the first await.
        payload: FrozenJSON = freeze_json(params or {})
        base_send = super().send
        return await self.page.apply_recovery_setting(
            self,
            key,
            method,
            payload,
            max_bytes=MAX_RECOVERY_SETTINGS_BYTES,
            send_fn=lambda: base_send(method, payload, timeout=timeout),
        )
