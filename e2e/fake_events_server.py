"""A stdio 2026-07-28 MCP server with the Events extension's push delivery,
for the scenarios of an editor's Events subscription.

It lists one push-only event type, `note`. Each `emit-*` file in
`FAKE_MCP_CONTROL` is one event, in name order, whose data is the file's
JSON; the cursor is how many there are. An `events/stream` is confirmed with
`notifications/events/active` and stays open, and gets every event after its
cursor, or after the current one when it names none, so a stream that opens
after an event was emitted still receives it. `notifications/cancelled` ends
the stream it names.
"""

import json
import os
import sys
import threading
import time
from pathlib import Path
from typing import Any

MODERN = "2026-07-28"
EVENTS = "io.modelcontextprotocol/events"
SUBSCRIPTION_ID = "io.modelcontextprotocol/subscriptionId"
CONTROL = Path(os.environ.get("FAKE_MCP_CONTROL") or "/nonexistent")
NOTE = {
    "name": "note",
    "description": "A note",
    "delivery": ["push"],
    "inputSchema": {"type": "object"},
    "payloadSchema": {"type": "object"},
}

lock = threading.Lock()
# The open streams, by request id, with the cursor each has been sent up to.
streams: dict[Any, int] = {}


def write(frame: dict[str, Any]) -> None:
    with lock:
        sys.stdout.write(json.dumps(frame) + "\n")
        sys.stdout.flush()


def reply(id: Any, result: dict[str, Any]) -> None:
    write({"jsonrpc": "2.0", "id": id, "result": {"resultType": "complete", **result}})


def notify(method: str, stream: Any, **params: Any) -> None:
    params["_meta"] = {SUBSCRIPTION_ID: stream}
    write({"jsonrpc": "2.0", "method": method, "params": params})


def emitted() -> list[Path]:
    return sorted(CONTROL.glob("emit-*"))


def deliver() -> None:
    """Send each open stream the events after its cursor, as they appear."""
    while True:
        events = emitted()
        with lock:
            due = list(streams.items())
        for stream, sent in due:
            for index in range(sent, len(events)):
                notify(
                    "notifications/events/event",
                    stream,
                    eventId=f"note-{index + 1}",
                    name="note",
                    timestamp="2026-12-07T12:00:00Z",
                    data=json.loads(events[index].read_text(encoding="utf-8")),
                    cursor=str(index + 1),
                )
            with lock:
                if stream in streams:
                    streams[stream] = max(streams[stream], len(events))
        time.sleep(0.1)  # noqa: AL030 -- fake server polls control directory


threading.Thread(target=deliver, daemon=True).start()
for line in sys.stdin:
    if not line.strip():
        continue
    message = json.loads(line)
    method, id = message.get("method"), message.get("id")
    params = message.get("params") or {}
    if method == "server/discover":
        reply(
            id,
            {
                "supportedVersions": [MODERN],
                "capabilities": {"extensions": {EVENTS: {}}},
                "serverInfo": {"name": "events-fake", "version": "1"},
            },
        )
    elif method == "events/list":
        reply(id, {"events": [NOTE]})
    elif method == "events/stream":
        cursor = params.get("cursor")
        start = int(cursor) if cursor else len(emitted())
        notify("notifications/events/active", id, cursor=str(start), heartbeatMs=60000)
        with lock:
            streams[id] = start
    elif method == "notifications/cancelled":
        with lock:
            streams.pop(params.get("requestId"), None)
        reply(params.get("requestId"), {})
    elif id is not None:
        write(
            {
                "jsonrpc": "2.0",
                "id": id,
                "error": {"code": -32601, "message": f"Method not found: {method}"},
            }
        )
