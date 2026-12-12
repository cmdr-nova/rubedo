"""A stdio MCP server that holds `subscriptions/listen` requests the way a
2026-07-28 server does, for the client's subscription tests.

`SUBSCRIPTION_MODE` is "modern" for a server that answers server/discover;
anything else is opened by initialize. `SUBSCRIPTION_CAPABILITIES` is the
capabilities object its open result declares, as JSON.

A listen request is acknowledged with the list flags it asked for that the
capabilities declare, and with the resource URIs it asked for except those
containing "unwatched", unless `SUBSCRIPTION_ACKNOWLEDGE` is "never". One
asking for a URI containing "unacknowledged" is left for a test to acknowledge.
`notifications/cancelled` ends one. `resources/unsubscribe` from a URI
containing "stuck" is refused.

`test/seen` answers every message received so far. `test/push` writes each
frame in its `frames` params after it answers; a string "$N" as a frame's
`id`, its params' `requestId`, or its `_meta` subscription id stands for the
id of the Nth listen request received.
"""

import json
import os
import sys

MODERN = "2026-07-28"
KEY = "io.modelcontextprotocol/subscriptionId"
FLAGS = {
    "toolsListChanged": "tools",
    "resourcesListChanged": "resources",
    "promptsListChanged": "prompts",
}

capabilities = json.loads(os.environ.get("SUBSCRIPTION_CAPABILITIES") or "{}")
seen: list[object] = []
listens: list[object] = []


def write(frame: object) -> None:
    sys.stdout.write(json.dumps(frame) + "\n")
    sys.stdout.flush()


def reply(id: object, result: object) -> None:
    write({"jsonrpc": "2.0", "id": id, "result": result})


def acknowledge(id: object, asked: dict) -> None:
    agreed: dict[str, object] = {
        flag: True
        for flag, kind in FLAGS.items()
        if asked.get(flag) and (capabilities.get(kind) or {}).get("listChanged")
    }
    asked_uris = asked.get("resourceSubscriptions") or []
    if any("unacknowledged" in uri for uri in asked_uris):
        return
    uris = [uri for uri in asked_uris if "unwatched" not in uri]
    if uris and (capabilities.get("resources") or {}).get("subscribe"):
        agreed["resourceSubscriptions"] = uris
    write(
        {
            "jsonrpc": "2.0",
            "method": "notifications/subscriptions/acknowledged",
            "params": {"_meta": {KEY: id}, "notifications": agreed},
        }
    )


def resolve(value: object) -> object:
    if isinstance(value, str) and value.startswith("$"):
        return listens[int(value[1:])]
    return value


def stamped(frame: dict) -> dict:
    if "id" in frame:
        frame["id"] = resolve(frame["id"])
    body = frame.get("params") or frame.get("result") or {}
    if "requestId" in body:
        body["requestId"] = resolve(body["requestId"])
    meta = body.get("_meta")
    if isinstance(meta, dict) and KEY in meta:
        meta[KEY] = resolve(meta[KEY])
    return frame


for line in sys.stdin:
    if not line.strip():
        continue
    message = json.loads(line)
    method, id = message.get("method"), message.get("id")
    if not str(method).startswith("test/"):
        seen.append(message)
    params = message.get("params") or {}
    if method == "server/discover" and os.environ.get("SUBSCRIPTION_MODE") == "modern":
        reply(
            id,
            {
                "resultType": "complete",
                "supportedVersions": [MODERN],
                "capabilities": capabilities,
                "serverInfo": {"name": "subscription-fake", "version": "1"},
            },
        )
    elif method == "initialize":
        reply(
            id,
            {
                "protocolVersion": "2025-11-25",
                "capabilities": capabilities,
                "serverInfo": {"name": "subscription-fake", "version": "1"},
            },
        )
    elif method == "subscriptions/listen":
        listens.append(id)
        if os.environ.get("SUBSCRIPTION_ACKNOWLEDGE") != "never":
            acknowledge(id, params.get("notifications") or {})
    elif method == "tools/list":
        reply(id, {"tools": []})
    elif method == "resources/unsubscribe" and "stuck" in params.get("uri", ""):
        write(
            {
                "jsonrpc": "2.0",
                "id": id,
                "error": {"code": -32603, "message": "still subscribed"},
            }
        )
    elif method in ("resources/subscribe", "resources/unsubscribe"):
        reply(id, {})
    elif method == "test/seen":
        reply(id, {"seen": seen})
    elif method == "test/push":
        reply(id, {})
        for frame in params.get("frames") or []:
            write(stamped(frame))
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
