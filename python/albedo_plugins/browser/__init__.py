"""Data-first CDP browser plugin. Use top-level await inside Albedo cells.

    b = await browser.spawn()
    page = await b.new_page()
    await page.goto("https://example.com")
    snapshot = await page.observe()
    print(browser.render(snapshot))

No run() entry point: the plugin is a regular importable module. Only the
errors load with the kernel; the rest loads on first use, so a kernel that
never drives a browser does not hold it.
"""

import importlib
import sys
from types import ModuleType
from typing import TYPE_CHECKING, override

import albedo_trace

# Lazy submodules use these after the kernel replaces its startup sys.path entry.
from albedo_hook import reported as _reported  # noqa: F401
from albedo_plugins.browser import hooks
from albedo_plugins.browser.errors import (
    ActionOutcomeUnknown,
    BrowserError,
    CommandTimeout,
    ConnectionLost,
    EventOverflow,
    IncompleteObservation,
    JavaScriptError,
    LaunchError,
    NotActionable,
    ProtocolError,
    RecoveryError,
    SelectionError,
    StaleReference,
    TargetGone,
    UnsupportedOperation,
    WaitTimeout,
)
from albedo_ws import ConnectionClosed as _ConnectionClosed  # noqa: F401
from albedo_ws import SimpleWebSocketClient as _SimpleWebSocketClient  # noqa: F401

if TYPE_CHECKING:
    from albedo_api import PythonApi
    from albedo_plugins.browser.events import EventScope
    from albedo_plugins.browser.launch import spawn
    from albedo_plugins.browser.observation import Node, Observation, find, one, render
    from albedo_plugins.browser.page import Page
    from albedo_plugins.browser.session import Browser, connect
    from albedo_plugins.browser.transport import CDPSession, Subscription

# Where each name that loads on first use lives.
_LAZY = {
    "spawn": "launch",
    "cleanup_all": "launch",
    "connect": "session",
    "Browser": "session",
    "EventScope": "events",
    "Page": "page",
    "Observation": "observation",
    "Node": "observation",
    "find": "observation",
    "one": "observation",
    "render": "observation",
    "CDPSession": "transport",
    "Subscription": "transport",
}

__all__ = [
    "connect",
    "spawn",
    "Browser",
    "Page",
    "Observation",
    "Node",
    "find",
    "one",
    "render",
    "CDPSession",
    "EventScope",
    "Subscription",
    "BrowserError",
    "ActionOutcomeUnknown",
    "CommandTimeout",
    "ConnectionLost",
    "EventOverflow",
    "IncompleteObservation",
    "JavaScriptError",
    "LaunchError",
    "NotActionable",
    "ProtocolError",
    "SelectionError",
    "StaleReference",
    "UnsupportedOperation",
    "WaitTimeout",
    "TargetGone",
    "RecoveryError",
]


def __getattr__(name: str) -> object:
    if name not in _LAZY:
        raise AttributeError(f"module {__name__!r} has no attribute {name!r}")
    return getattr(importlib.import_module(f".{_LAZY[name]}", __name__), name)


class BrowserApi:
    """Browser CDP control for Chrome and Chromium."""

    _METHODS = ("spawn", "connect", "render", "find", "one")

    def __getattr__(self, name: str) -> object:
        if name not in self._METHODS:
            raise AttributeError(name)
        return __getattr__(name)

    @override
    def __dir__(self) -> list[str]:
        return [*super().__dir__(), *self._METHODS]

    @override
    def __repr__(self) -> str:
        return "<browser api: spawn(), connect(), render(), find(), one()>"


browser = BrowserApi()

# Register module alias so `import browser` works alongside the `browser` binding
sys.modules["browser"] = sys.modules[__name__]


def _loaded_launch() -> ModuleType | None:
    return sys.modules.get(f"{__name__}.launch")


async def _cleanup() -> None:
    """End the browsers this kernel launched, if it ever launched one."""
    launch = _loaded_launch()
    try:  # noqa: SIM105
        await hooks.unregister_all()
    except Exception:  # noqa: BLE001, S110
        pass
    if launch is not None:
        await launch.cleanup_all()


def owns_resources() -> bool:
    launch = _loaded_launch()
    return launch is not None and launch.owns_resources()


def setup(api: PythonApi) -> dict[str, object]:
    hooks.host = api.host
    if api.on_attach is not None:
        api.on_attach(hooks.register_again)
    hooks.attach_media = api.attach_media
    hooks.unobserved = albedo_trace.unobserved
    api.on_shutdown(_cleanup)
    if api.owns_resources is not None:
        api.owns_resources(owns_resources)
    return {
        "browser": browser,
        "BrowserError": BrowserError,
    }
