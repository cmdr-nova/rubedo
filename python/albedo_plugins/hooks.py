"""A session's own Python hooks (robot-docs/hooks.md). `hooks.set` saves a
function's source with the daemon, which runs it around the session's turns
and folds by posting a `session_hook` frame to this kernel. A call a cell
makes holds the kernel's loop while it waits on its hooks, so the hooks on
those calls run here instead, before the daemon is asked (`albedo_hook`).
The code that runs a hook loads with the first one that runs."""

import builtins
import contextvars
import re
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from typing import Protocol

import albedo_hook
from albedo_api import (
    Host,
    HostError,
    HostNow,
    PythonApi,
    Record,
    saved_source,
    scoped_host,
)
lazy from albedo_plugins import hooks_runtime


class Hook(Record):
    name: str
    event: str
    matcher: str
    source: str


class HooksError(HostError):
    pass


class _Bounded(Protocol):
    def __call__[T](
        self, call: Callable[[], Awaitable[T]], seconds: float
    ) -> Awaitable[T]: ...


@dataclass
class _State:
    host: Host | None = None
    host_now: HostNow | None = None
    bounded: _Bounded | None = None
    namespace: dict[str, object] | None = None  # noqa: AL026 -- live Python REPL namespace.
    # The hooks the daemon saved, once this kernel has read them.
    saved: builtins.list[Hook] | None = None


_STATE = _State()
# Each hook's function by name, with the source it was saved from. The daemon
# keeps only the source, so a restarted kernel rebuilds the function from it.
_LIVE: dict[str, tuple[str, Callable[[object], object]]] = {}
# Set while a session hook runs, so the calls it makes run no session hooks.
RUNNING = contextvars.ContextVar("albedo_session_hook", default=False)


def state() -> _State:
    return _STATE


def live() -> dict[str, tuple[str, Callable[[object], object]]]:
    return _LIVE


def matches(matcher: str, subject: str) -> bool:
    """A matcher as hooks.json's: empty or `*` matches every subject."""
    return matcher in ("", "*") or re.search(matcher, subject) is not None


def _host() -> Host:
    if _STATE.host is None:
        raise RuntimeError("hooks plugin not initialized")
    return _STATE.host


def _hook(value: object, method: str) -> Hook:
    if not isinstance(value, dict):
        raise TypeError(f"expected dict from {method}, got {type(value).__name__}")
    return Hook(value)


class Hooks:
    async def set(
        self,
        name: str,
        event: str,
        fn: Callable[[object], object],
        matcher: str = "",
    ) -> Hook:
        """Add or replace this session's hook called `name`: `fn(event)` runs
        on `event`, for subjects `matcher` matches."""
        source = saved_source(fn)
        if source is None:
            raise TypeError(
                "a hook is a plain module-level def or async def without "
                "closures, so a restarted kernel can rebuild it from its source"
            )
        re.compile(matcher)
        hook = _hook(
            await _host()(
                "hooks.set",
                {"name": name, "event": event, "matcher": matcher, "source": source},
            ),
            "hooks.set",
        )
        _LIVE[hook.name] = (source, fn)
        if _STATE.saved is not None:
            _STATE.saved = [
                *(h for h in _STATE.saved if h.get("name") != hook.name),
                hook,
            ]
        return hook

    async def list(self) -> builtins.list[Hook]:
        """The hooks this session set, by name."""
        value = await _host()("hooks.list", {})
        if not isinstance(value, builtins.list):
            raise TypeError(
                f"expected list from hooks.list, got {type(value).__name__}"
            )
        return [_hook(item, "hooks.list") for item in value]

    async def remove(self, name: str) -> bool:
        """Drop one hook; False when the session had none by that name."""
        removed = bool(await _host()("hooks.remove", {"name": name}))
        _LIVE.pop(name, None)
        if _STATE.saved is not None:
            _STATE.saved = [h for h in _STATE.saved if h.get("name") != name]
        return removed

    async def clear(self) -> None:
        """Drop every hook this session set."""
        await _host()("hooks.clear", {})
        _LIVE.clear()
        _STATE.saved = []


def _local(event: str, subject: str, given: dict[str, object]) -> dict[str, object]:
    """The verdict of the session's hooks on a call this kernel reports. The
    first call reads which hooks the session set; one without any matching
    loads nothing more."""
    if RUNNING.get() or _STATE.host_now is None:
        return {}
    if _STATE.saved is None:
        try:
            listed = _STATE.host_now("hooks.list", {})
        except Exception as error:  # noqa: BLE001 -- session hook listing fails open with a note
            return {"notes": [f"session hooks failed open: {error}"]}
        listed = listed if isinstance(listed, builtins.list) else []
        _STATE.saved = [Hook(hook) for hook in listed if isinstance(hook, dict)]
    hooks = [
        hook
        for hook in _STATE.saved
        if hook.get("event") == event and matches(str(hook.get("matcher")), subject)
    ]
    if not hooks:
        return {}
    return hooks_runtime.run_now(event, given, hooks)


async def _answer(message: dict[str, object]) -> None:
    await hooks_runtime.answer(message)


def setup(api: PythonApi) -> dict[str, object]:
    _STATE.host = scoped_host(api.host, HooksError)
    _STATE.host_now = api.host_now
    _STATE.bounded = getattr(api, "bounded", None)
    _STATE.namespace = getattr(api, "namespace", None)
    if api.on_event is not None:
        api.on_event("session_hook", _answer)
    albedo_hook.local = _local
    return {"hooks": Hooks()}
