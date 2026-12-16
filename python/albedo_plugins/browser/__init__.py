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

# Cache top-level modules before the kernel replaces its startup sys.path entry.
# The browser package keeps its own search path for its lazy submodules.
import albedo_hook as albedo_hook
import albedo_ws as albedo_ws
from albedo_plugins.browser.api import (
    BrowserApi as BrowserApi,
)
from albedo_plugins.browser.api import (
    browser as browser,
)
from albedo_plugins.browser.api import (
    owns_resources as owns_resources,
)
from albedo_plugins.browser.api import (
    setup as setup,
)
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
lazy from albedo_plugins.browser.events import EventScope
lazy from albedo_plugins.browser.launch import cleanup_all as cleanup_all
lazy from albedo_plugins.browser.launch import spawn
lazy from albedo_plugins.browser.observation import Node, Observation, find, one, render
lazy from albedo_plugins.browser.page import Page
lazy from albedo_plugins.browser.session import Browser, connect
lazy from albedo_plugins.browser.transport import CDPSession, Subscription

__all__ = [
    "ActionOutcomeUnknown",
    "Browser",
    "BrowserError",
    "CDPSession",
    "CommandTimeout",
    "ConnectionLost",
    "EventOverflow",
    "EventScope",
    "IncompleteObservation",
    "JavaScriptError",
    "LaunchError",
    "Node",
    "NotActionable",
    "Observation",
    "Page",
    "ProtocolError",
    "RecoveryError",
    "SelectionError",
    "StaleReference",
    "Subscription",
    "TargetGone",
    "UnsupportedOperation",
    "WaitTimeout",
    "connect",
    "find",
    "one",
    "render",
    "spawn",
]
