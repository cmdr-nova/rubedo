"""Semantic observations and deliberately explicit actions, on a live CDP page."""

import asyncio
import base64
import contextlib
import json
import math
import time
import uuid
import warnings
from collections import OrderedDict
from collections.abc import AsyncGenerator, Awaitable, Callable
from contextlib import asynccontextmanager
from datetime import UTC, datetime
from pathlib import Path
from typing import Any, Never, Protocol, SupportsIndex, Unpack, override

from albedo_hook import reported
from albedo_plugins.browser import hooks, paths, pixels
from albedo_plugins.browser import javascript as js
from albedo_plugins.browser.capture import (
    CaptureLimits,
    FrameSession,
    Reference,
    capture_frames,
)
from albedo_plugins.browser.cleanup import finish_cleanup
from albedo_plugins.browser.errors import (
    ActionOutcomeUnknown,
    BrowserError,
    ConnectionLost,
    JavaScriptError,
    NotActionable,
    ProtocolError,
    RecoveryError,
    SelectionError,
    StaleReference,
    TargetGone,
    UnsupportedOperation,
    WaitTimeout,
)
from albedo_plugins.browser.observation import (
    Node,
    NodeQuery,
    Observation,
    attributes_from_node,
    find,
)
from albedo_plugins.browser.transport import (
    JSON,
    CDPSession,
    Connection,
    EventOptions,
    EventScope,
    FrozenJSON,
    PageCDPSession,
    RecoverySetting,
    freeze_json,
    positive,
)

# CALIBRATION frames learn how much each block moves on its own, then FLOOR
# frames measure the noise floor.
CALIBRATION = 4
FLOOR = 3
CALIBRATION_STEP = 0.2


# CDP uses the key name as its code for these keys, including Space.
_KEY_DEFINITIONS = {
    "Enter": (13, "\r"),
    "Tab": (9, ""),
    "Escape": (27, ""),
    "Backspace": (8, ""),
    "Delete": (46, ""),
    "ArrowLeft": (37, ""),
    "ArrowUp": (38, ""),
    "ArrowRight": (39, ""),
    "ArrowDown": (40, ""),
    "Home": (36, ""),
    "End": (35, ""),
    "PageUp": (33, ""),
    "PageDown": (34, ""),
    "Space": (32, " "),
}


def _key_definition(key: str) -> tuple[int, str]:
    definition = _KEY_DEFINITIONS.get(key)
    if definition is None:
        raise ValueError(
            "Unsupported key; use named keys or raw Input.dispatchKeyEvent for chords"
        )
    return definition


def now() -> str:
    return datetime.now(UTC).isoformat()


class _PageBrowser(Protocol):
    """The connection and target routing a page needs from its browser."""

    endpoint: str
    cdp: CDPSession
    closed_because: str | None

    @property
    def connection(self) -> Connection: ...
    @property
    def lifecycle_lock(self) -> asyncio.Lock: ...
    @property
    def is_closing(self) -> bool: ...

    def register_route(self, session_id: str, page: Page) -> None: ...
    def unregister_route(self, session_id: str, page: Page | None = None) -> None: ...
    def page_for_target(self, target_id: str) -> Page | None: ...
    def register_page(self, target_id: str, page: Page) -> None: ...
    def unregister_page(self, target_id: str) -> None: ...
    def replace_page_target(
        self, old_target_id: str, new_target_id: str, page: Page
    ) -> None: ...
    async def pages(self) -> list[JSON]: ...
    async def attach_target(
        self, target_id: str, *, prerender: bool
    ) -> tuple[str, str | None]: ...
    async def disconnect_locked(self) -> None: ...
    async def ensure_connection(self, max_message_bytes: int | None = None) -> bool: ...


class Page:
    def __init__(
        self,
        browser: _PageBrowser,
        target_id: str,
        session_id: str,
        *,
        owned: bool,
        tab: str | None = None,
    ) -> None:
        self.browser = browser
        self.target_id = target_id
        self.cdp = PageCDPSession(self, self.browser.connection, session_id)
        self.owned = owned
        self._sessions = {session_id: FrameSession(self.cdp, target_id)}
        self._tasks: set[asyncio.Task[None]] = set()
        self._snapshots: OrderedDict[str, dict[str, Reference]] = OrderedDict()
        self._lock = asyncio.Lock()
        self._settings_lock = asyncio.Lock()
        self._settings: dict[str, RecoverySetting] = {}
        self._recovering = False
        self._destroyed = False
        self.last_recovery: JSON | None = None
        self._closed = False
        self._main_frame = ""
        self.last_action: FrozenJSON | None = None
        self._frame_sessions: dict[str, str | None] = {}
        self._frame_info: dict[str, JSON] = {}
        self._tab = tab
        self._prerenders: dict[str, FrameSession] = {}

    @property
    def destroyed(self) -> bool:
        return self._destroyed

    async def apply_recovery_setting(
        self,
        session: PageCDPSession,
        key: str,
        method: str,
        payload: FrozenJSON,
        *,
        max_bytes: int,
        send_fn: Callable[[], Awaitable[JSON]],
    ) -> JSON:
        async with self._settings_lock:
            self._check()
            if session is not self.cdp:
                raise ConnectionLost("This CDP session was replaced; use page.cdp.")
            candidate = dict(self._settings)
            candidate.pop(key, None)
            candidate[key] = {"method": method, "params": payload}
            if len(json.dumps(candidate, allow_nan=False).encode()) > max_bytes:
                raise ValueError(
                    "Remembered emulation settings exceed 256 KiB; command was not sent"
                )
            result = await send_fn()
            self._settings = candidate
            return result

    async def initialize(self) -> None:
        session_id = self.cdp.session_id
        assert session_id is not None
        await self._init_session(self._sessions[session_id])
        self._main_frame = self._sessions[session_id].root_frame

    async def _enable_frame_session(self, state: FrameSession) -> None:
        for domain in ("Page", "DOM", "Runtime", "Accessibility"):
            await state.cdp.send(f"{domain}.enable")
        await state.cdp.send("Page.setLifecycleEventsEnabled", {"enabled": True})
        tree = await state.cdp.send("Page.getFrameTree")
        state.root_frame = tree["frameTree"]["frame"]["id"]
        await state.cdp.send(
            "Target.setAutoAttach",
            {
                "autoAttach": True,
                "waitForDebuggerOnStart": False,
                "flatten": True,
                "filter": [{"type": "iframe", "exclude": False}, {"exclude": True}],
            },
        )
        state.ready = True

    async def _init_session(self, state: FrameSession) -> None:
        try:
            await self._enable_frame_session(state)
        except Exception as exc:
            state.error = type(exc).__name__ + ": " + str(exc)
            if state.cdp.session_id == self.cdp.session_id:
                raise

    def handle_event(self, method: str, params: JSON, session_id: str) -> None:
        if session_id == self._tab:
            self._on_tab_event(method, params)
            return
        state = self._sessions.get(session_id)
        if (
            method
            in {
                "DOM.documentUpdated",
                "Runtime.executionContextsCleared",
                "Page.frameNavigated",
            }
            and state
        ):
            state.generation += 1
        if method == "Page.frameDetached" and params.get("reason") != "swap" and state:
            state.generation += 1
        if (
            method == "Target.attachedToTarget"
            and params.get("targetInfo", {}).get("type") == "iframe"
        ):
            sid = params["sessionId"]
            if sid in self._sessions:
                return
            child = FrameSession(
                CDPSession(self.browser.connection, sid),
                params["targetInfo"]["targetId"],
            )
            self._sessions[sid] = child
            self.browser.register_route(sid, self)
            task = asyncio.create_task(
                self._init_session(child), name="browser-iframe-init"
            )
            self._tasks.add(task)
            task.add_done_callback(self._tasks.discard)

    def _on_tab_event(self, method: str, params: JSON) -> None:
        info = params.get("targetInfo", {})
        if method == "Target.attachedToTarget" and info.get("subtype") == "prerender":
            sid = params["sessionId"]
            state = FrameSession(
                CDPSession(self.browser.connection, sid), info["targetId"]
            )
            self._prerenders[sid] = state
            self.browser.register_route(sid, self)
            task = asyncio.create_task(
                self._init_prerender(state), name="browser-prerender-init"
            )
            self._tasks.add(task)
            task.add_done_callback(self._tasks.discard)
        if method == "Target.targetInfoChanged" and "subtype" not in info:
            for sid, state in self._prerenders.items():
                if state.target_id == info["targetId"]:
                    self._activate(sid)
                    return

    async def _init_prerender(self, state: FrameSession) -> None:
        await self._init_session(state)
        try:
            for item in self.recovery_settings:
                await state.cdp.send(item["method"], item["params"])
        except BrowserError as exc:
            state.error = type(exc).__name__ + ": " + str(exc)
        if state.cdp.session_id == self.cdp.session_id:
            self._main_frame = state.root_frame

    def _activate(self, sid: str) -> None:
        """The tab now shows the prerendered page: this handle follows it."""
        state = self._prerenders.pop(sid)
        old_target_id = self.target_id
        self.target_id = state.target_id
        self.browser.replace_page_target(old_target_id, self.target_id, self)
        self.cdp = PageCDPSession(self, self.browser.connection, sid)
        state.cdp = self.cdp
        self._sessions = {sid: state}
        self._snapshots.clear()
        self._frame_sessions.clear()
        self._frame_info.clear()
        self._main_frame = state.root_frame
        self._closed = False

    def handle_detached(self, sid: str) -> None:
        self._prerenders.pop(sid, None)
        state = self._sessions.pop(sid, None)
        if state is not None:
            state.generation += 1
        if sid == self.cdp.session_id:
            self.invalidate()

    def invalidate(self, *, destroyed: bool = False) -> None:
        """Invalidate a whole attachment, including child sessions and references."""
        self._closed = True
        self._destroyed = self._destroyed or destroyed
        self._snapshots.clear()
        for task in self._tasks:
            task.cancel()
        for sid, state in tuple(self._sessions.items()):
            state.generation += 1
            state.cdp.connection.detach_session(sid)
            self.browser.unregister_route(sid, self)
        self._sessions.clear()
        self._frame_sessions.clear()
        self._frame_info.clear()
        self._main_frame = ""

    async def stop_tasks(self) -> None:
        tasks = list(self._tasks)
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)

    @property
    def attached(self) -> bool:
        """Local attachment status, not a network health probe."""
        return (
            not self._closed
            and not self._destroyed
            and not self._recovering
            and not self.cdp.connection.closed
            and self.cdp.connection is self.browser.connection
        )

    @property
    def recovery_settings(self) -> list[RecoverySetting]:
        """Copy of acknowledged, replayable root-page settings; not browser state."""
        return [
            {"method": item["method"], "params": item["params"]}
            for item in self._settings.values()
        ]

    def _check(self) -> None:
        if self.browser.closed_because is not None:
            raise ConnectionLost(self.browser.closed_because)
        if self._destroyed:
            raise TargetGone(
                "The original tab is closed; reattachment cannot recreate it.",
                target_id=self.target_id,
            )
        if not self.attached:
            failure = self.cdp.connection.close_error
            raise ConnectionLost(
                (
                    "This page handle is detached or disconnected; "
                    "use await page.reattach()."
                ),
                target_id=self.target_id,
                recovery="await page.reattach()",
                connection_error=failure.to_dict() if failure else None,
            )

    async def reattach_from_browser(self) -> Page:
        """Reattach while the browser lifecycle lock is already held."""
        async with self._lock, self._settings_lock:
            return await self._reattach_locked(
                restore_settings=True, max_message_bytes=None
            )

    async def reattach(
        self,
        *,
        timeout: float = 15,
        restore_settings: bool = True,
        max_message_bytes: int | None = None,
    ) -> Page:
        """Recover this exact target and Python object, without navigating or
        retrying actions.

        Reopens a lost browser socket when needed, retaining headers and process
        ownership. Other tabs on that socket require their own explicit reattach.
        Healthy handles are no-ops. References and event streams from a replaced
        session remain invalid. Only the documented acknowledged settings replay.
        """
        positive(timeout, "timeout")
        if not isinstance(restore_settings, bool):
            raise TypeError("restore_settings must be a bool")
        if max_message_bytes is not None and (
            isinstance(max_message_bytes, bool)
            or not isinstance(max_message_bytes, int)
            or max_message_bytes < 1024
        ):
            raise ValueError("max_message_bytes must be an integer of at least 1024")
        try:
            async with asyncio.timeout(timeout):
                # The browser lock serializes connection replacement, attaching,
                # disconnecting and closing. Then serialize with actions/settings.
                async with (
                    self.browser.lifecycle_lock,
                    self._lock,
                    self._settings_lock,
                ):
                    return await self._reattach_locked(
                        restore_settings=restore_settings,
                        max_message_bytes=max_message_bytes,
                    )
        except TimeoutError as exc:
            raise RecoveryError(
                "Reattachment exceeded its deadline; no action was replayed.",
                target_id=self.target_id,
                timeout=timeout,
            ) from exc

    def _validate_reattach(self, max_message_bytes: int | None) -> bool:
        """Return True if already attached, else validate preconditions or raise."""
        if self.browser.closed_because is not None:
            raise ConnectionLost(self.browser.closed_because)
        if self._destroyed:
            raise TargetGone(
                "The original tab is closed; no replacement was created.",
                target_id=self.target_id,
            )
        if self.browser.is_closing:
            raise ConnectionLost(
                "Browser.close() was called; use a new browser handle."
            )
        connection = self.browser.connection
        if (
            not connection.closed
            and max_message_bytes is not None
            and max_message_bytes != connection.max_message_bytes
        ):
            raise ValueError(
                "Changing max_message_bytes requires a lost or explicitly "
                "disconnected browser socket"
            )
        if self.attached:
            return True
        other = self.browser.page_for_target(self.target_id)
        if other is not None and other is not self:
            raise RecoveryError(
                (
                    "Another page handle now owns this target's attachment; "
                    "use that handle."
                ),
                target_id=self.target_id,
            )
        return False

    async def _attach_for_reattach(self) -> tuple[str, str | None]:
        """Detach any old tab route and attach to this page's target."""
        if self._tab is not None:
            self.browser.unregister_route(self._tab)
            with contextlib.suppress(BrowserError):
                await self.browser.cdp.send(
                    "Target.detachFromTarget", {"sessionId": self._tab}, timeout=2
                )
        try:
            return await self.browser.attach_target(
                self.target_id, prerender=self._tab is not None
            )
        except ProtocolError as exc:
            if self._destroyed or not any(
                t["targetId"] == self.target_id for t in await self.browser.pages()
            ):
                self._destroyed = True
                raise TargetGone(
                    (
                        "The target closed during reattachment; "
                        "no replacement was created."
                    ),
                    target_id=self.target_id,
                ) from exc
            raise

    async def _restore_recovery_settings(self, session_id: str, receipt: JSON) -> None:
        for item in self.recovery_settings:
            try:
                # Bypass recording: restoration is not a new configuration.
                await self.cdp.connection.send(
                    item["method"], item["params"], session_id=session_id
                )
            except BrowserError as exc:
                raise RecoveryError(
                    ("Emulation restoration failed; this handle remains detached."),
                    target_id=self.target_id,
                    failed_method=item["method"],
                    restored_methods=list(receipt["restored_methods"]),
                    cause=exc.to_dict(),
                ) from exc
            receipt["restored_methods"].append(item["method"])

    async def _cleanup_failed_reattach(
        self,
        new_sid: str | None,
        *,
        attach_started: bool,
        receipt: JSON,
    ) -> None:
        await self.stop_tasks()
        if new_sid is not None and not self.browser.connection.closed:
            try:
                await self.browser.cdp.send(
                    "Target.detachFromTarget", {"sessionId": new_sid}, timeout=2
                )
            except BrowserError:
                # Cannot prove cleanup of the failed attachment. Release
                # every session on this socket, while preserving tabs.
                receipt["transport_disconnected_for_cleanup"] = True
                await self.browser.disconnect_locked()
        elif attach_started and not self.browser.connection.closed:
            # The attach may have succeeded but its session ID was lost.
            # Closing the socket releases unknown sessions without closing
            # their tabs. Other page handles must explicitly reattach too.
            receipt["transport_disconnected_for_cleanup"] = True
            await self.browser.disconnect_locked()

    async def _prepare_reattach(
        self, receipt: JSON, max_message_bytes: int | None
    ) -> None:
        await self.stop_tasks()
        receipt["transport_reconnected"] = await self.browser.ensure_connection(
            max_message_bytes
        )
        targets = await self.browser.pages()
        if not any(t["targetId"] == self.target_id for t in targets):
            self._destroyed = True
            raise TargetGone(
                "The original target no longer exists; no new tab was created.",
                target_id=self.target_id,
            )

    async def _complete_reattach(
        self,
        new_sid: str,
        tab: str | None,
        *,
        restore_settings: bool,
        receipt: JSON,
    ) -> None:
        if tab is not None:
            self._tab = tab
            self.browser.register_route(tab, self)
        self.cdp = PageCDPSession(self, self.browser.connection, new_sid)
        self._sessions = {new_sid: FrameSession(self.cdp, self.target_id)}
        self.browser.register_page(self.target_id, self)
        self.browser.register_route(new_sid, self)
        # _closed stays True until initialization and settings both succeed.
        await self.initialize()
        if restore_settings:
            await self._restore_recovery_settings(new_sid, receipt)
        if (
            self.cdp.connection.closed
            or new_sid not in self._sessions
            or self._destroyed
        ):
            raise ConnectionLost(
                "Target detached again during reattachment.",
                target_id=self.target_id,
            )
        self._closed = False
        receipt.update(
            status="reattached",
            new_session_id=new_sid,
            finished_at=now(),
            settings_restored=restore_settings,
        )

    async def _reattach_locked(
        self, *, restore_settings: bool, max_message_bytes: int | None
    ) -> Page:
        if self._validate_reattach(max_message_bytes):
            return self
        receipt: JSON = {
            "status": "recovering",
            "target_id": self.target_id,
            "old_session_id": self.cdp.session_id,
            "restored_methods": [],
            "event_history_gap": True,
            "started_at": now(),
            "transport_reconnected": False,
        }
        self.last_recovery = receipt
        self._recovering = True
        new_sid: str | None = None
        attach_started = False
        # invalidate() kills the previous session's event streams and references.
        self.invalidate()
        try:
            await self._prepare_reattach(receipt, max_message_bytes)
            attach_started = True
            new_sid, tab = await self._attach_for_reattach()
            await self._complete_reattach(
                new_sid, tab, restore_settings=restore_settings, receipt=receipt
            )
        except BaseException as exc:
            if isinstance(exc, (ProtocolError, TargetGone)) and new_sid is None:
                attach_started = False
            receipt.update(
                status="cancelled"
                if isinstance(exc, asyncio.CancelledError)
                else "failed",
                error=type(exc).__name__,
                finished_at=now(),
            )
            self.invalidate()
            # Bounded cleanup survives repeated interruption. Never close the tab.
            await finish_cleanup(
                asyncio.create_task(
                    self._cleanup_failed_reattach(
                        new_sid, attach_started=attach_started, receipt=receipt
                    ),
                    name="browser-reattach-cleanup",
                )
            )
            raise
        else:
            return self
        finally:
            self._recovering = False

    def descriptor(self) -> JSON:
        """Serializable reconnect data; no sockets, headers or actionable references."""
        return {"endpoint": self.browser.endpoint, "target_id": self.target_id}

    def events(self, method: str, **options: Unpack[EventOptions]) -> EventScope:
        """Root-target events only; for OOPIFs use frame_cdp() with EventScope."""
        return EventScope(self.cdp, method, **options)

    async def frames(self) -> list[JSON]:
        self._check()
        for _ in range(4):
            tasks = list(self._tasks)
            if not tasks:
                break
            await asyncio.gather(*tasks)
        frames: dict[str, JSON] = {}
        routes: dict[str, str | None] = {}
        # Root target first; an OOPIF's own session takes precedence over its
        # placeholder.
        states = sorted(
            self._sessions.values(),
            key=lambda s: s.cdp.session_id != self.cdp.session_id,
        )
        for state in states:
            if not state.ready:
                continue
            try:
                tree = (await state.cdp.send("Page.getFrameTree"))["frameTree"]
            except ProtocolError:
                continue
            stack: list[tuple[JSON, str | None]] = [(tree, None)]
            while stack:
                entry, parent = stack.pop()
                f = entry["frame"]
                fid = f["id"]
                old = frames.get(fid, {})
                frames[fid] = {
                    "id": fid,
                    "parent_id": f.get("parentId", parent or old.get("parent_id")),
                    "url": f.get("url", ""),
                    "name": f.get("name", ""),
                    "session_id": state.cdp.session_id,
                    "out_of_process": state.cdp.session_id != self.cdp.session_id,
                }
                routes[fid] = state.cdp.session_id
                for child in reversed(entry.get("childFrames", [])):
                    stack.append((child, fid))
        self._frame_sessions = routes
        self._frame_info = frames
        return list(frames.values())

    async def frame_cdp(self, frame_id: str) -> CDPSession:
        await self.frames()
        sid = self._frame_sessions.get(frame_id)
        if sid is None:
            raise UnsupportedOperation("Frame is not attached.", frame_id=frame_id)
        return self._sessions[sid].cdp

    async def observe(
        self,
        *,
        max_nodes: int = 1500,
        max_text: int = 1500,
        max_depth: int = 50,
        frame_id: str | None = None,
        retain: int = 8,
    ) -> Observation:
        """Capture AX + safe DOM attributes into JSON-compatible records.

        max_nodes bounds retained records, NOT Chromium's full per-frame AX capture.
        max_depth and the connection's message-size ceiling bound other dimensions.
        Coverage reports omissions/races. Capture is not atomic with page scripts.
        """
        if min(max_nodes, max_text, max_depth, retain) < 1 or retain > 64:
            raise ValueError(
                "Capture limits must be positive; retain must be at most 64"
            )
        self._check()
        started = time.monotonic()
        snapshot_id = "s" + uuid.uuid4().hex[:12]
        frames = await self.frames()
        chosen = [f for f in frames if frame_id is None or f["id"] == frame_id]
        if not chosen:
            raise UnsupportedOperation(
                "Requested frame was not found.", frame_id=frame_id
            )
        warnings: list[JSON] = []
        for state in self._sessions.values():
            if not state.ready:
                warnings.append(
                    {
                        "kind": "frame_not_ready",
                        "target_id": state.target_id,
                        "error": state.error,
                    }
                )
        captured = await capture_frames(
            chosen,
            self._sessions,
            CaptureLimits(snapshot_id, max_nodes, max_text, max_depth),
        )
        warnings.extend(captured.warnings)
        rows, refs = captured.rows, captured.references
        self._snapshots[snapshot_id] = refs
        while len(self._snapshots) > retain:
            self._snapshots.popitem(last=False)
        title = await self.evaluate("document.title")
        return {
            "snapshot_id": snapshot_id,
            "target_id": self.target_id,
            "url": self._frame_info.get(self._main_frame, {}).get("url", ""),
            "title": title,
            "captured_at": now(),
            "capture_ms": round((time.monotonic() - started) * 1000, 1),
            "nodes": rows,
            "frames": frames,
            "coverage": {
                "complete": not warnings,
                "warnings": warnings,
                "scope_frame_id": frame_id,
                "atomic": False,
                "max_nodes_is_retention_limit": True,
            },
        }

    def _ref(self, ref: str | Node) -> tuple[str, Reference, FrameSession]:
        self._check()
        key = ref.get("ref") if isinstance(ref, dict) else ref
        if not isinstance(key, str) or ":" not in key:
            raise StaleReference("This node has no actionable reference.")
        record = self._snapshots.get(key.split(":", 1)[0], {}).get(key)
        if record is None:
            raise StaleReference(
                "Reference is unknown, evicted, or from another connection.", ref=key
            )
        state = self._sessions.get(record.session_id)
        if state is None or state.generation != record.generation:
            raise StaleReference(
                "Document or frame changed after observation.", ref=key
            )
        return key, record, state

    async def _call(
        self,
        cdp: CDPSession,
        object_id: str,
        function: str,
        *,
        arguments: list[JSON] | None = None,
    ) -> Any:  # noqa: ANN401
        response = await cdp.send(
            "Runtime.callFunctionOn",
            {
                "objectId": object_id,
                "functionDeclaration": function,
                "arguments": arguments or [],
                "returnByValue": True,
                "awaitPromise": True,
            },
        )
        return self._value(response)

    @staticmethod
    def _value(response: JSON) -> Any:  # noqa: ANN401
        if "exceptionDetails" in response:
            detail = response["exceptionDetails"]
            raise JavaScriptError(
                "Page JavaScript threw an exception.",
                description=detail.get("exception", {}).get(
                    "description", detail.get("text")
                ),
            )
        result = response.get("result", {})
        if "unserializableValue" in result:
            raise JavaScriptError(
                "Result is not JSON-serializable; convert it explicitly in JavaScript.",
                value=result["unserializableValue"],
            )
        if "objectId" in result:
            raise JavaScriptError(
                "Result did not serialize by value; return plain JSON data."
            )
        return result.get("value")

    async def _verify_reference_identity(
        self, key: str, record: Reference, state: FrameSession
    ) -> None:
        node = (
            await state.cdp.send(
                "DOM.describeNode", {"backendNodeId": record.backend_id}
            )
        )["node"]
        if attributes_from_node(node) != record.attributes:
            raise StaleReference("Element identity attributes changed.", ref=key)
        ax = (
            await state.cdp.send(
                "Accessibility.getPartialAXTree",
                {
                    "backendNodeId": record.backend_id,
                    "fetchRelatives": False,
                },
            )
        )["nodes"]
        current = next(
            (n for n in ax if n.get("backendDOMNodeId") == record.backend_id),
            None,
        )
        if (
            current is None
            or current.get("ignored")
            or current.get("role", {}).get("value") != record.role
            or current.get("name", {}).get("value", "") != record.name
        ):
            raise StaleReference("Element role or accessible name changed.", ref=key)

    async def _resolve_object_id(
        self, key: str, record: Reference, state: FrameSession
    ) -> str:
        obj = (
            await state.cdp.send(
                "DOM.resolveNode", {"backendNodeId": record.backend_id}
            )
        )["object"]
        object_id = obj.get("objectId")
        if not object_id:
            raise StaleReference("Element no longer resolves.", ref=key)
        return str(object_id)

    async def _check_connected_state(
        self, key: str, state: FrameSession, object_id: str
    ) -> JSON:
        status = await self._call(state.cdp, object_id, js.STATE)
        self._ref(key)
        if not status.get("connected"):
            raise StaleReference("Element was detached.", ref=key)
        return status

    @asynccontextmanager
    async def _resolved(
        self, ref: str | Node
    ) -> AsyncGenerator[tuple[str, Reference, FrameSession, str, JSON]]:
        key, record, state = self._ref(ref)
        object_id: str | None = None
        try:
            try:
                await self._verify_reference_identity(key, record, state)
                object_id = await self._resolve_object_id(key, record, state)
                status = await self._check_connected_state(key, state, object_id)
            except ProtocolError as exc:
                raise StaleReference(
                    "Element no longer resolves in its original document.", ref=key
                ) from exc
            yield key, record, state, object_id, status
        finally:
            if object_id and not state.cdp.connection.closed:
                with contextlib.suppress(BrowserError):
                    await state.cdp.send(
                        "Runtime.releaseObject", {"objectId": object_id}, timeout=2
                    )

    @asynccontextmanager
    async def _action(
        self, action: str, ref: str | Node | None = None
    ) -> AsyncGenerator[JSON]:
        async with self._lock:
            self._check()
            receipt: JSON = {
                "action": action,
                "ref": ref.get("ref") if isinstance(ref, dict) else ref,
                "status": "preparing",
                "may_have_executed": False,
                "started_at": now(),
            }
            self.last_action = freeze_json(receipt)
            try:
                yield receipt
                receipt["status"] = "input_dispatched"
                receipt["finished_at"] = now()
                self.last_action = freeze_json(receipt)
            except BaseException as exc:
                receipt["status"] = (
                    "outcome_unknown" if receipt["may_have_executed"] else "rejected"
                )
                receipt["error"] = type(exc).__name__
                receipt["finished_at"] = now()
                self.last_action = freeze_json(receipt)
                if receipt["may_have_executed"] and isinstance(exc, Exception):
                    raise ActionOutcomeUnknown(
                        (
                            "Action may have happened. "
                            "Observe application state before retrying."
                        ),
                        receipt=self.last_action,
                        cause=exc.to_dict()
                        if isinstance(exc, BrowserError)
                        else str(exc),
                    ) from exc
                if receipt["may_have_executed"]:
                    exc.add_note(
                        "Browser input may have been dispatched; "
                        "inspect page.last_action and observe before retrying."
                    )
                raise

    @reported("browser.evaluate", {"expression": "expression"})
    async def evaluate(
        self,
        expression: str,
        *,
        frame_id: str | None = None,
        timeout: float | None = None,
    ) -> Any:  # noqa: ANN401
        """Evaluate an expression, function, or statement body; await promises;
        return data.

        This is a raw escape hatch: it may mutate the page and bypasses action locking.
        Explicitly invoke functions taking arguments in the supplied expression.
        """
        self._check()
        cdp = self.cdp
        params: JSON = {
            "expression": (
                f"(async () => {{ const v = ({expression}\n); "
                "return typeof v === 'function' ? await v() : await v; })()"
            ),
            "returnByValue": True,
            "awaitPromise": True,
        }
        if frame_id is not None:
            cdp = await self.frame_cdp(frame_id)
            # Isolated worlds avoid guessing a frame's default executionContextId.
            world = await cdp.send(
                "Page.createIsolatedWorld",
                {
                    "frameId": frame_id,
                    "worldName": "prime-browser-evaluate",
                },
            )
            params["contextId"] = world["executionContextId"]
        result = await cdp.send("Runtime.evaluate", params, timeout=timeout)
        detail = result.get("exceptionDetails", {})
        # Parse failures have no stack; a runtime SyntaxError must not run twice.
        if (
            detail.get("exception", {}).get("className") == "SyntaxError"
            and "stackTrace" not in detail
        ):
            params["expression"] = f"(async () => {{\n{expression}\n}})()"
            result = await cdp.send("Runtime.evaluate", params, timeout=timeout)
        return self._value(result)

    async def _navigate_and_wait(
        self, url: str, *, wait: str, limit: float, receipt: JSON
    ) -> None:
        # Subscribe first: lifecycle events may precede the navigate reply.
        async with self.events("Page.lifecycleEvent", enable=False) as events:
            receipt["may_have_executed"] = True
            result = await self.cdp.send("Page.navigate", {"url": url}, timeout=limit)
            if result.get("errorText") or result.get("isDownload"):
                raise BrowserError(
                    "Navigation failed or became a download.", result=result
                )
            loader = result.get("loaderId")
            if wait != "commit" and loader:
                milestone = "DOMContentLoaded" if wait == "domcontentloaded" else "load"
                await events.next(
                    where=lambda e: (
                        e.get("loaderId") == loader and e.get("name") == milestone
                    ),
                    timeout=limit,
                )
            receipt["navigation"] = result
            receipt["milestone"] = wait

    @reported("browser.goto", {"url": "url"})
    async def goto(
        self,
        url: str,
        *,
        wait: str = "domcontentloaded",
        timeout: float = 30,
    ) -> JSON:
        if wait not in {"commit", "domcontentloaded", "load"}:
            raise ValueError("wait must be commit, domcontentloaded, or load")
        positive(timeout, "timeout")
        async with self._action("goto") as receipt:
            try:
                async with asyncio.timeout(timeout):
                    await self._navigate_and_wait(
                        url, wait=wait, limit=timeout, receipt=receipt
                    )
            except TimeoutError as exc:
                raise WaitTimeout(
                    "Navigation did not reach its milestone before the deadline."
                ) from exc
        return receipt

    @staticmethod
    def _match_semantic_state(
        snapshot: Observation,
        *,
        state: str,
        query: NodeQuery,
    ) -> tuple[bool, Node | None]:
        matches = find(snapshot, **query)
        if state == "absent":
            return (not matches and bool(snapshot["coverage"]["complete"]), None)
        if state == "present" and matches:
            if len(matches) != 1:
                raise SelectionError(
                    "State query is ambiguous.",
                    count=len(matches),
                    query=query,
                )
            return True, matches[0]
        return False, None

    async def _poll_semantic(
        self,
        *,
        interval: float,
        state: str,
        query: NodeQuery,
        last_coverage: list[JSON],
    ) -> Node | None:
        while True:
            try:
                snapshot = await self.observe(frame_id=query.get("frame_id"))
            except ConnectionLost:
                # A prerender activation swaps the session under the poll.
                if self._tab is None or not (self._prerenders or self.attached):
                    raise
                await asyncio.sleep(interval)
                continue
            last_coverage[:] = [snapshot["coverage"]]
            matched, node = self._match_semantic_state(
                snapshot, state=state, query=query
            )
            if matched:
                return node
            await asyncio.sleep(interval)

    async def wait_for(
        self,
        *,
        timeout: float = 10,
        interval: float = 0.15,
        state: str = "present",
        **query: Unpack[NodeQuery],
    ) -> Node | None:
        """Poll semantic state; no input is dispatched. 'absent' requires full
        coverage."""
        positive(timeout, "timeout")
        positive(interval, "interval")
        if state not in {"present", "absent"}:
            raise ValueError("state must be present or absent")
        if not query:
            raise ValueError(
                "Supply a semantic query such as role='button', name='Save'"
            )
        last_coverage: list[JSON] = []
        try:
            # A long interval sends nothing between polls; the wait is still use.
            with self.browser.connection.using():
                async with asyncio.timeout(timeout):
                    return await self._poll_semantic(
                        interval=interval,
                        state=state,
                        query=query,
                        last_coverage=last_coverage,
                    )
        except TimeoutError as exc:
            raise WaitTimeout(
                "Semantic condition was not met.",
                query=query,
                state=state,
                last_coverage=last_coverage[0] if last_coverage else None,
            ) from exc

    async def wait_for_change(
        self,
        region: tuple[float, float, float, float] | None = None,
        *,
        min_change: float = 0.02,
        timeout: float = 30,
        interval: float = 0.5,
        tolerance: float = 24,
    ) -> JSON:
        """Wait until min_change of region, a fraction of its area, looks different.

        region is (x, y, width, height) in viewport coordinates, default the
        whole viewport. The region is compared in blocks of 8 page pixels or
        more, so dither and one-pixel shimmer average out. The first two
        seconds measure how much of it moves on its own, and that noise floor is
        added to min_change. Choose a region larger than what you wait for, so
        the fraction is steady. Returns the seconds waited and the fraction
        changed.
        """
        positive(timeout, "timeout")
        positive(interval, "interval")
        if not 0 < min_change < 1:
            raise ValueError("min_change must be a fraction between 0 and 1")
        if not 0 <= tolerance < 255:
            raise ValueError("tolerance must be from 0 to 255")
        self._check()
        started = time.monotonic()
        metrics = await self.cdp.send("Page.getLayoutMetrics")
        viewport = metrics.get("cssLayoutViewport", metrics["layoutViewport"])
        clip = self._region(region, viewport, 1)
        clip["scale"] = pixels.scale(clip["width"], clip["height"])
        params: JSON = {"format": "png", "fromSurface": True, "clip": clip}

        async def capture() -> list[tuple[float, ...]]:
            shot = await self.cdp.send("Page.captureScreenshot", params)
            return pixels.blocks(base64.b64decode(shot["data"]))

        detector = pixels.ChangeDetector(min_change, tolerance, CALIBRATION, FLOOR)

        async def poll() -> float:
            detector.feed(await capture())
            while True:
                measuring = detector.measuring
                await asyncio.sleep(CALIBRATION_STEP if measuring else interval)
                fraction = detector.feed(await capture())
                if fraction is not None:
                    return fraction

        try:
            with self.browser.connection.using():
                async with asyncio.timeout(timeout):
                    fraction = await poll()
        except TimeoutError as exc:
            raise WaitTimeout(
                detector.shortfall(), region=region, timeout=timeout
            ) from exc
        return {
            "waited": round(time.monotonic() - started, 2),
            "changed": round(fraction, 4),
            "noise_floor": round(detector.floor or 0.0, 4),
        }

    async def _hit(self, cdp: CDPSession, x: float, y: float, viewport: JSON) -> JSON:
        # DOM hit testing uses document coordinates; Input uses viewport coordinates.
        try:
            return await cdp.send(
                "DOM.getNodeForLocation",
                {
                    "x": int(x + viewport["pageX"]),
                    "y": int(y + viewport["pageY"]),
                    "includeUserAgentShadowDOM": True,
                },
            )
        except ProtocolError as exc:
            raise NotActionable("No hit-testable node at this point.") from exc

    @staticmethod
    def _is_axis_aligned_box(box: list[float]) -> bool:
        # Scale/translate are supported. Do not guess perspective/rotation geometry.
        aligned = (
            abs(box[0] - box[6]) <= 0.25
            and abs(box[2] - box[4]) <= 0.25
            and abs(box[1] - box[3]) <= 0.25
            and abs(box[5] - box[7]) <= 0.25
        )
        return aligned and box[2] > box[0] and box[7] > box[1]

    async def _to_main_point(
        self, state: FrameSession, x: float, y: float
    ) -> tuple[float, float]:
        """Cross OOPIF boundaries, checking each frame's embedding for occlusion."""
        visited = set()
        while state.cdp.session_id != self.cdp.session_id:
            if state.root_frame in visited:
                raise UnsupportedOperation("Cycle in the frame ancestry map.")
            visited.add(state.root_frame)
            parent_id = self._frame_info.get(state.root_frame, {}).get("parent_id")
            parent_sid = self._frame_sessions.get(parent_id)
            parent = self._sessions.get(parent_sid)
            if parent is None:
                raise StaleReference("Frame ancestry changed; observe again.")
            owner = await parent.cdp.send(
                "DOM.getFrameOwner", {"frameId": state.root_frame}
            )
            await parent.cdp.send(
                "DOM.scrollIntoViewIfNeeded", {"backendNodeId": owner["backendNodeId"]}
            )
            box = (
                await parent.cdp.send(
                    "DOM.getBoxModel", {"backendNodeId": owner["backendNodeId"]}
                )
            )["model"]["content"]
            if not self._is_axis_aligned_box(box):
                raise UnsupportedOperation(
                    "Rotated, mirrored or perspective-transformed "
                    "cross-process frames are not supported."
                )
            size = self._value(
                await state.cdp.send(
                    "Runtime.evaluate",
                    {
                        "expression": "({width:innerWidth,height:innerHeight})",
                        "returnByValue": True,
                    },
                )
            )
            if not size or size["width"] <= 0 or size["height"] <= 0:
                raise NotActionable("Frame has no visible viewport.")
            x = box[0] + x * (box[2] - box[0]) / size["width"]
            y = box[1] + y * (box[7] - box[1]) / size["height"]
            metrics = await parent.cdp.send("Page.getLayoutMetrics")
            viewport = metrics["cssLayoutViewport"]
            if not (
                0 <= x < viewport["clientWidth"] and 0 <= y < viewport["clientHeight"]
            ):
                raise NotActionable(
                    "Frame click point is clipped by its parent viewport."
                )
            hit = await self._hit(parent.cdp, x, y, viewport)
            if hit.get("backendNodeId") != owner["backendNodeId"]:
                raise NotActionable("An ancestor frame is obscured by another element.")
            state = parent
        return x, y

    @staticmethod
    def _quad_center(
        quad: list[float], width: float, height: float
    ) -> tuple[float, float] | None:
        xs, ys = quad[0::2], quad[1::2]
        left, right = max(0, min(xs)), min(width, max(xs))
        top, bottom = max(0, min(ys)), min(height, max(ys))
        if right - left < 1 or bottom - top < 1:
            return None
        return (left + right) / 2, (top + bottom) / 2

    async def _hit_matches_target(
        self,
        state: FrameSession,
        record: Reference,
        object_id: str,
        hit: JSON,
    ) -> bool:
        if hit.get("backendNodeId") == record.backend_id:
            return True
        obj = (
            await state.cdp.send(
                "DOM.resolveNode", {"backendNodeId": hit["backendNodeId"]}
            )
        )["object"].get("objectId")
        if not obj:
            return False
        try:
            return bool(
                await self._call(
                    state.cdp,
                    object_id,
                    js.CONTAINS,
                    arguments=[{"objectId": obj}],
                )
            )
        except JavaScriptError, ProtocolError:
            return False
        finally:
            await state.cdp.send("Runtime.releaseObject", {"objectId": obj})

    async def _click_point(
        self,
        record: Reference,
        state: FrameSession,
        object_id: str,
        *,
        scroll: bool = True,
    ) -> tuple[float, float]:
        if scroll:
            await state.cdp.send(
                "DOM.scrollIntoViewIfNeeded", {"backendNodeId": record.backend_id}
            )
        quads = (
            await state.cdp.send(
                "DOM.getContentQuads", {"backendNodeId": record.backend_id}
            )
        )["quads"]
        metrics = await state.cdp.send("Page.getLayoutMetrics")
        viewport = metrics["cssLayoutViewport"]
        if metrics["cssVisualViewport"].get("scale", 1) != 1:
            raise UnsupportedOperation(
                "Pinch-zoomed viewports are not supported by high-level click."
            )
        width, height = viewport["clientWidth"], viewport["clientHeight"]
        covering: JSON = {}
        for quad in quads:
            point = self._quad_center(quad, width, height)
            if point is None:
                continue
            x, y = point
            try:
                hit = await self._hit(state.cdp, x, y, viewport)
            except NotActionable:
                continue
            if await self._hit_matches_target(state, record, object_id, hit):
                return await self._to_main_point(state, x, y)
            covering = await self._ax_summary(state, hit.get("backendNodeId"))
        raise NotActionable(
            "No unobstructed, visible click point was found"
            + ("; something else is over the target." if covering else "."),
            **({"covering": covering} if covering else {}),
        )

    async def _ax_summary(self, state: FrameSession, backend_id: int | None) -> JSON:
        """Name what is over a target, so "something covers it" is actionable."""
        if backend_id is None:
            return {}
        try:
            nodes = (
                await state.cdp.send(
                    "Accessibility.getPartialAXTree",
                    {
                        "backendNodeId": backend_id,
                        "fetchRelatives": False,
                    },
                )
            )["nodes"]
        except ProtocolError:
            return {"backendNodeId": backend_id}
        node = next((n for n in nodes if n.get("backendDOMNodeId") == backend_id), None)
        if node is None:
            return {"backendNodeId": backend_id}
        return {
            "backendNodeId": backend_id,
            "role": str(node.get("role", {}).get("value", "")),
            "name": str(node.get("name", {}).get("value", ""))[:80],
        }

    async def _point(
        self, target: str | Node | tuple[float, float], *, scroll: bool = True
    ) -> tuple[float, float]:
        if isinstance(target, tuple):
            if len(target) != 2 or not all(
                isinstance(v, (int, float)) and math.isfinite(v) for v in target
            ):
                raise ValueError("point must be a finite (x, y) pair")
            return target
        async with self._resolved(target) as (key, record, state, obj, status):
            if status["disabled"]:
                raise NotActionable("Element is disabled.", ref=key)
            point = await self._click_point(record, state, obj, scroll=scroll)
            self._ref(key)
            return point

    async def _mouse_gesture(
        self, points: list[tuple[float, float]], button: str, receipt: JSON
    ) -> None:
        x, y = points[0]
        pressed = False
        failed = True
        receipt["may_have_executed"] = True
        try:
            await self.cdp.send(
                "Input.dispatchMouseEvent", {"type": "mouseMoved", "x": x, "y": y}
            )
            pressed = True
            await self.cdp.send(
                "Input.dispatchMouseEvent",
                {
                    "type": "mousePressed",
                    "x": x,
                    "y": y,
                    "button": button,
                    "clickCount": 1,
                },
            )
            for x, y in points[1:]:
                await self.cdp.send(
                    "Input.dispatchMouseEvent",
                    {
                        "type": "mouseMoved",
                        "x": x,
                        "y": y,
                        "button": button,
                        "buttons": {"left": 1, "right": 2, "middle": 4}[button],
                    },
                )
            failed = False
        finally:
            if pressed and not self.browser.connection.closed:
                # Release normally too; cleanup must not replace a move's error.
                with (
                    contextlib.suppress(BrowserError, OSError, TimeoutError)
                    if failed
                    else contextlib.nullcontext()
                ):
                    await self.cdp.send(
                        "Input.dispatchMouseEvent",
                        {
                            "type": "mouseReleased",
                            "x": x,
                            "y": y,
                            "button": button,
                            "clickCount": 1,
                        },
                        timeout=1,
                    )

    @reported("browser.click", {"ref": "ref"})
    async def click(
        self, ref: str | Node | tuple[float, float], *, button: str = "left"
    ) -> JSON:
        """Click an observed node or a viewport (x, y) point."""
        if button not in {"left", "right", "middle"}:
            raise ValueError("button must be left, right, or middle")
        async with self._action(
            "click", None if isinstance(ref, tuple) else ref
        ) as receipt:
            await self._mouse_gesture([await self._point(ref)], button, receipt)
        return receipt

    @reported("browser.hover", {"ref": "ref"})
    async def hover(self, ref: str | Node | tuple[float, float]) -> JSON:
        async with self._action(
            "hover", None if isinstance(ref, tuple) else ref
        ) as receipt:
            x, y = await self._point(ref)
            receipt["may_have_executed"] = True
            await self.cdp.send(
                "Input.dispatchMouseEvent", {"type": "mouseMoved", "x": x, "y": y}
            )
        return receipt

    async def click_text(self, text: str) -> JSON:
        """Click the unique button or link whose accessible name contains text."""
        if not isinstance(text, str) or not text:
            raise ValueError("text must be a nonempty string")
        observation = await self.observe()
        matches = [
            node
            for node in find(observation, name=text, exact=False)
            if node["role"] in {"button", "link"}
        ]
        if len(matches) != 1:
            raise SelectionError(
                (
                    f"Expected one button or link containing {text!r}, "
                    f"found {len(matches)}."
                ),
                matches=matches[:10],
                observation_complete=observation["coverage"].get("complete", False),
            )
        return await self.click(matches[0])

    @reported("browser.drag", {"start": "start", "end": "end"})
    async def drag(
        self,
        start: str | Node | tuple[float, float],
        end: str | Node | tuple[float, float],
        *,
        steps: int = 20,
    ) -> JSON:
        """Drag between nodes or viewport points with the left button held."""
        if (
            isinstance(steps, bool)
            or not isinstance(steps, int)
            or not 1 <= steps <= 1000
        ):
            raise ValueError("steps must be an integer from 1 to 1000")
        async with self._action("drag") as receipt:
            x0, y0 = await self._point(start)
            x1, y1 = await self._point(end, scroll=False)
            points = [
                (x0 + (x1 - x0) * i / steps, y0 + (y1 - y0) * i / steps)
                for i in range(steps + 1)
            ]
            await self._mouse_gesture(points, "left", receipt)
        return receipt

    @reported("browser.fill", {"ref": "ref", "text": "text"})
    async def fill(self, ref: str | Node, text: str) -> JSON:
        if not isinstance(text, str):
            raise TypeError("text must be a string")
        async with (
            self._action("fill", ref) as receipt,
            self._resolved(ref) as (key, _record, state, obj, status),
        ):
            if status["disabled"] or status["readonly"] or not status["visible"]:
                held = [
                    name
                    for name, value in (
                        ("disabled", status["disabled"]),
                        ("read-only", status["readonly"]),
                        ("not visible", not status["visible"]),
                    )
                    if value
                ]
                raise NotActionable(
                    f"Field is {' and '.join(held)}.",
                    ref=key,
                    disabled=status["disabled"],
                    readonly=status["readonly"],
                )
            supported = (
                status["tag"] == "textarea"
                or status["editable"]
                or (
                    status["tag"] == "input"
                    and status["type"]
                    in {"text", "search", "url", "tel", "email", "password"}
                )
            )
            if not supported:
                raise UnsupportedOperation(
                    (
                        "fill supports text-like inputs, textarea and "
                        "contenteditable only."
                    ),
                    tag=status["tag"],
                    type=status["type"],
                )
            receipt["may_have_executed"] = True
            if not await self._call(state.cdp, obj, js.SELECT_TEXT):
                raise NotActionable("Could not focus and select the field.")
            if text:
                await state.cdp.send("Input.insertText", {"text": text})
            else:
                await self._key(state.cdp, "Backspace")
            actual = await self._call(state.cdp, obj, js.READ_VALUE)
            if actual != text:
                raise BrowserError(
                    "Field value did not match after input; no retry was attempted.",
                    expected_length=len(text),
                    actual_length=len(str(actual)),
                )
        return receipt

    @reported("browser.select", {"ref": "ref", "value": "value"})
    async def select(self, ref: str | Node, value: str) -> JSON:
        """Choose the option whose value, or failing that label, is `value`."""
        if not isinstance(value, str):
            raise TypeError("value must be a string")
        async with (
            self._action("select", ref) as receipt,
            self._resolved(ref) as (key, _record, state, obj, status),
        ):
            if status["tag"] != "select":
                raise UnsupportedOperation(
                    "select works on a <select> element only.", tag=status["tag"]
                )
            if status["disabled"] or not status["visible"]:
                raise NotActionable(
                    "Select is disabled."
                    if status["disabled"]
                    else "Select is not visible.",
                    ref=key,
                )
            chosen = await self._call(
                state.cdp, obj, js.SELECT_OPTION, arguments=[{"value": value}]
            )
            if not chosen.get("found"):
                raise NotActionable(
                    "No option has that value or label.", ref=key, **chosen
                )
            receipt["may_have_executed"] = True
            receipt["selected"] = chosen
        return receipt

    async def _key(self, cdp: CDPSession, key: str) -> None:
        virtual_key, text = _key_definition(key)
        params = {
            "key": " " if key == "Space" else key,
            "code": key,
            "windowsVirtualKeyCode": virtual_key,
        }
        try:
            await cdp.send(
                "Input.dispatchKeyEvent", {"type": "keyDown", **params, "text": text}
            )
        finally:
            if not self.browser.connection.closed:
                await cdp.send(
                    "Input.dispatchKeyEvent", {"type": "keyUp", **params}, timeout=2
                )

    @reported("browser.press", {"key": "key", "ref": "ref", "count": "count"})
    async def press(
        self, key: str, *, ref: str | Node | None = None, count: int = 1
    ) -> JSON:
        _key_definition(key)
        if (
            isinstance(count, bool)
            or not isinstance(count, int)
            or not 1 <= count <= 1000
        ):
            raise ValueError("count must be an integer from 1 to 1000")

        async def presses(cdp: CDPSession) -> None:
            for _ in range(count):
                await self._key(cdp, key)

        return await self._keyboard("press", ref, presses)

    @reported("browser.type", {"text": "text", "ref": "ref"})
    async def type(self, text: str, *, ref: str | Node | None = None) -> JSON:
        """Unlike fill, nothing is selected or replaced first, and the focused
        element may be any editable one, such as a canvas app's hidden
        textarea."""
        if not isinstance(text, str) or not text:
            raise ValueError("text must be a nonempty string")
        return await self._keyboard(
            "type", ref, lambda cdp: cdp.send("Input.insertText", {"text": text})
        )

    async def _keyboard(
        self,
        action: str,
        ref: str | Node | None,
        send: Callable[[CDPSession], Awaitable[object]],
    ) -> JSON:
        async with self._action(action, ref) as receipt:
            if ref is None:
                receipt["may_have_executed"] = True
                await send(self.cdp)
            else:
                async with self._resolved(ref) as (refkey, record, state, _obj, status):
                    if status["disabled"] or not status["visible"]:
                        raise NotActionable(
                            "Element cannot receive keyboard input.", ref=refkey
                        )
                    receipt["may_have_executed"] = True
                    await state.cdp.send(
                        "DOM.focus", {"backendNodeId": record.backend_id}
                    )
                    await send(state.cdp)
        return receipt

    async def scroll(
        self,
        *,
        dy: float = 600,
        dx: float = 0,
        x: float | None = None,
        y: float | None = None,
    ) -> JSON:
        if not all(math.isfinite(v) for v in (dx, dy)):
            raise ValueError("Scroll deltas must be finite")
        async with self._action("scroll") as receipt:
            metrics = await self.cdp.send("Page.getLayoutMetrics")
            viewport = metrics.get("cssLayoutViewport", metrics["layoutViewport"])
            x = viewport["clientWidth"] / 2 if x is None else x
            y = viewport["clientHeight"] / 2 if y is None else y
            if not all(math.isfinite(v) for v in (x, y)):
                raise ValueError("Scroll coordinates must be finite")
            receipt["may_have_executed"] = True
            await self.cdp.send(
                "Input.dispatchMouseEvent",
                {
                    "type": "mouseWheel",
                    "x": x,
                    "y": y,
                    "deltaX": dx,
                    "deltaY": dy,
                },
            )
        return receipt

    @staticmethod
    def _region(
        region: tuple[float, float, float, float] | None, viewport: JSON, scale: float
    ) -> JSON:
        if region is None:
            region = (0, 0, viewport["clientWidth"], viewport["clientHeight"])
        if (
            not isinstance(region, tuple)
            or len(region) != 4
            or not all(isinstance(v, (int, float)) and math.isfinite(v) for v in region)
            or region[2] <= 0
            or region[3] <= 0
        ):
            raise ValueError("region must be a finite (x, y, width, height) tuple")
        x, y, width, height = region
        # CDP clips in document coordinates; the caller counts from the viewport.
        return {
            "x": x + viewport["pageX"],
            "y": y + viewport["pageY"],
            "width": width,
            "height": height,
            "scale": scale,
        }

    def _screenshot_params(
        self,
        metrics: JSON,
        *,
        full_page: bool,
        clip: tuple[float, float, float, float] | None,
        scale: float,
    ) -> tuple[JSON, float, float]:
        viewport = metrics.get("cssLayoutViewport", metrics["layoutViewport"])
        params: JSON = {
            "format": "png",
            "fromSurface": True,
            "captureBeyondViewport": full_page,
        }
        if full_page:
            size = metrics.get("cssContentSize", metrics["contentSize"])
            width, height = size["width"] * scale, size["height"] * scale
            params["clip"] = {
                "x": size["x"],
                "y": size["y"],
                "width": size["width"],
                "height": size["height"],
                "scale": scale,
            }
            return params, width, height
        if clip is None and scale == 1:
            return params, viewport["clientWidth"], viewport["clientHeight"]
        region = self._region(clip, viewport, scale)
        params["clip"] = region
        return params, region["width"] * scale, region["height"] * scale

    async def _write_screenshot(self, path: str | Path | None, data: str) -> Path:
        destination = (
            Path(path)
            if path is not None
            else paths.screenshots() / (uuid.uuid7().hex + ".png")
        )
        destination = destination.expanduser().resolve()
        if destination.suffix.lower() != ".png":
            raise ValueError("Screenshot path must end in .png")
        raw = base64.b64decode(data, validate=True)
        if hooks.attach_media is not None:
            try:
                hooks.attach_media(raw)
            except Exception as error:  # noqa: BLE001 -- media attachment failure warns without aborting screenshot save
                warnings.warn(f"screenshot not attached: {error}", stacklevel=2)

        def write() -> None:
            destination.parent.mkdir(parents=True, exist_ok=True)
            if path is None:
                paths.prune(destination.parent)
            destination.write_bytes(raw)

        # A screenshot the cell asked for by path is its work; one filed in
        # the cache is the browser's, and stays out of the trace.
        with contextlib.nullcontext() if path is not None else hooks.unobserved():
            await asyncio.to_thread(write)
        return destination

    async def screenshot(
        self,
        path: str | Path | None = None,
        *,
        full_page: bool = False,
        clip: tuple[float, float, float, float] | None = None,
        scale: float = 1,
        max_pixels: int = 16_000_000,
    ) -> Path:
        """A clip is (x, y, width, height) in viewport coordinates, as click
        takes. scale=3 enlarges small text."""
        self._check()
        if max_pixels < 1:
            raise ValueError("max_pixels must be positive")
        if full_page and clip is not None:
            raise ValueError("full_page and clip cannot be combined")
        if isinstance(scale, bool) or not (
            isinstance(scale, (int, float)) and math.isfinite(scale) and scale > 0
        ):
            raise ValueError("scale must be a positive number")
        metrics = await self.cdp.send("Page.getLayoutMetrics")
        params, width, height = self._screenshot_params(
            metrics, full_page=full_page, clip=clip, scale=scale
        )
        ratio = await self.evaluate("devicePixelRatio")
        if width * height * ratio * ratio > max_pixels:
            raise UnsupportedOperation(
                "Screenshot exceeds pixel budget; "
                "use a viewport capture or raise max_pixels."
            )
        data = (await self.cdp.send("Page.captureScreenshot", params))["data"]
        return await self._write_screenshot(path, data)

    async def close(self, *, allow_existing: bool = False) -> None:
        self._check()
        if not self.owned and not allow_existing:
            raise UnsupportedOperation(
                "This tab was not created by this connection; "
                "pass allow_existing=True to explicitly close it."
            )
        await self.browser.cdp.send("Target.closeTarget", {"targetId": self.target_id})
        self.invalidate(destroyed=True)
        await self.stop_tasks()
        self.browser.unregister_page(self.target_id)

    @override
    def __reduce_ex__(self, protocol: SupportsIndex, /) -> Never:
        raise TypeError(
            "Live pages cannot be saved; "
            "save page.descriptor() and ordinary observations."
        )
