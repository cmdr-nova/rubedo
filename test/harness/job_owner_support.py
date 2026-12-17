"""Buffered kernel owner for job tests that wait through silent windows."""

from typing import Any, override

from kernel_owner_support import OwnerChannel
from wait import Deadline


class Owner(OwnerChannel):
    def expect_no_call(self, method: str, window: float) -> None:
        frame = self._wait_for_until(
            lambda f: f.get("type") == "call" and f.get("method") == method,
            Deadline(window),
        )
        if frame is not None:
            raise AssertionError(f"unexpected {method} call: {frame}")

    @override
    def invoke(self, call_id: str, **frame: Any) -> dict[str, Any]:
        self.send({"type": "invoke", "id": call_id, **frame})
        while True:
            reply = self.wait_for(
                lambda f: f.get("id") == call_id and f["type"] == "invoked"
            )
            if reply.get("ok") is True or "error" in reply:
                return reply
