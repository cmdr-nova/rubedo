"""Explicit session recovery; only acknowledged declarative settings are retained.

This is NOT a command log. Navigation, input, JavaScript, permissions, scripts,
request interception and event subscriptions must never be replayed here.
"""

from collections.abc import Awaitable, Callable, Mapping
from typing import Protocol, TypedDict, override

from albedo_plugins.browser.errors import ConnectionLost
from albedo_plugins.browser.transport import (
    JSON,
    CDPSession,
    Connection,
    FrozenJSON,
    freeze_json,
)

# A closed list, not "anything beginning with Emulation.set". Each entry has
# replacement semantics. Clear commands share a key with their matching setter.
SETTINGS = frozendict(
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
MAX_SETTINGS_BYTES = 256 * 1024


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
        key = SETTINGS.get(method)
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
            max_bytes=MAX_SETTINGS_BYTES,
            send_fn=lambda: base_send(method, payload, timeout=timeout),
        )
