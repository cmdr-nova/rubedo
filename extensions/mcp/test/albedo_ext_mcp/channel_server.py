"""A stdio MCP server that declares, and pushes, Claude Code channel events.

`CHANNEL_MODE` is "modern" for a 2026-07-28 server that answers server/discover,
or "legacy" for one opened by initialize. `CHANNEL_CAPABILITY` is "1" when the
open result declares capabilities.experimental["claude/channel"].

A `test/push` request pushes the notification its `kind` params name: the
kinds in PUSHES after the answer, so the client's callback is registered before
they arrive, and the kinds in EARLY before it, so a test can push ahead of
registering one and still know the client handled them by the time the request
returns.
"""

import json
import os
import sys

MODERN = "2026-07-28"


def capabilities() -> dict:
    if os.environ.get("CHANNEL_CAPABILITY") != "1":
        return {}
    return {"experimental": {"claude/channel": {}}}


PUSHES = {
    "channel": {
        "jsonrpc": "2.0",
        "method": "notifications/claude/channel",
        "params": {
            "content": "hello from the server",
            "meta": {"chat_id": "C1", "ts": "42"},
        },
    },
    "channel-without-params": {
        "jsonrpc": "2.0",
        "method": "notifications/claude/channel",
    },
    "channel-with-odd-params": {
        "jsonrpc": "2.0",
        "method": "notifications/claude/channel",
        "params": ["not", "an", "object"],
    },
    "list-changed": {
        "jsonrpc": "2.0",
        "method": "notifications/tools/list_changed",
    },
}


def channel_frame(content: str) -> dict:
    return {
        "jsonrpc": "2.0",
        "method": "notifications/claude/channel",
        "params": {"content": content, "meta": {"chat_id": "C1"}},
    }


# Pushed before the request is answered, one per line, in this order.
EARLY = {
    "two-channels": [channel_frame("first"), channel_frame("second")],
    "many-channels": [channel_frame(f"m{index}") for index in range(40)],
}


def write(frame: dict) -> None:
    sys.stdout.write(json.dumps(frame) + "\n")
    sys.stdout.flush()


def reply(id, result) -> None:
    write({"jsonrpc": "2.0", "id": id, "result": result})


for line in sys.stdin:
    if not line.strip():
        continue
    message = json.loads(line)
    method, id = message.get("method"), message.get("id")
    if method == "server/discover" and os.environ.get("CHANNEL_MODE") == "modern":
        reply(
            id,
            {
                "resultType": "complete",
                "supportedVersions": [MODERN],
                "capabilities": capabilities(),
                "serverInfo": {"name": "channel-fake", "version": "1"},
            },
        )
    elif method == "initialize":
        reply(
            id,
            {
                "protocolVersion": "2025-06-18",
                "capabilities": capabilities(),
                "serverInfo": {"name": "channel-fake", "version": "1"},
            },
        )
    elif method == "tools/list":
        reply(id, {"tools": []})
    elif method == "test/push":
        kind = (message.get("params") or {}).get("kind")
        for frame in EARLY.get(kind, []):
            write(frame)
        reply(id, {})
        if kind in PUSHES:
            write(PUSHES[kind])
    elif id is not None:
        write(
            {
                "jsonrpc": "2.0",
                "id": id,
                "error": {
                    "code": -32601,
                    "message": "method not found: " + str(method),
                },
            }
        )
