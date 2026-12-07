"""A stdio MCP server that declares the Claude Code channel capability and
pushes the frames a test names.

`CHANNEL_MODE` is "modern" for a 2026-07-28 server that answers
server/discover; anything else is opened by initialize. `CHANNEL_CAPABILITY`
is "1" when the open result declares
capabilities.experimental["claude/channel"].

A `test/push` request writes each frame in its `early` params, answers, then
writes each frame in its `frames` params. A test that registers its listener
after the request therefore knows the early frames arrived first, and one
that registered before it controls every notification the listener sees.
"""

import json
import os
import sys

MODERN = "2026-07-28"


def capabilities() -> dict[str, object]:
    if os.environ.get("CHANNEL_CAPABILITY") != "1":
        return {}
    return {"experimental": {"claude/channel": {}}}


def write(frame: dict[str, object]) -> None:
    sys.stdout.write(json.dumps(frame) + "\n")
    sys.stdout.flush()


def reply(id: object, result: object) -> None:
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
        params = message.get("params") or {}
        for frame in params.get("early") or []:
            write(frame)
        reply(id, {})
        for frame in params.get("frames") or []:
            write(frame)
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
