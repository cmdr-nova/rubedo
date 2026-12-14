"""A stdio 2026-07-28 server with the Events extension's push delivery, for
the tests of held requests over one shared channel.

It lists one push-only event type, `tick`. Each `events/stream` is confirmed
with `notifications/events/active` and stays open, unanswered. A `test/emit`
request answers, then writes one `notifications/events/event` to every open
stream, tagged with that stream's request id in
`_meta["io.modelcontextprotocol/subscriptionId"]`, and one tagged with an id
no stream has. `notifications/cancelled` closes the stream it names and
then answers it with its result anyway, which stdio allows. `test/finish`
ends the stream it names with its result, `test/terminate` ends it with
`notifications/events/terminated` carrying the given message, and
`test/cancelled` answers with every cancellation received, oldest first.
"""

import json
import sys

MODERN = "2026-07-28"
EVENTS = "io.modelcontextprotocol/events"
SUBSCRIPTION_ID = "io.modelcontextprotocol/subscriptionId"
TICK = {
    "name": "tick",
    "description": "A tick",
    "delivery": ["push"],
    "inputSchema": {"type": "object"},
    "payloadSchema": {"type": "object"},
}


def write(frame: dict[str, object]) -> None:
    sys.stdout.write(json.dumps(frame) + "\n")
    sys.stdout.flush()


def reply(id: object, result: dict[str, object]) -> None:
    write({"jsonrpc": "2.0", "id": id, "result": {"resultType": "complete", **result}})


def notify(method: str, stream: object, **params: object) -> None:
    params["_meta"] = {SUBSCRIPTION_ID: stream}
    write({"jsonrpc": "2.0", "method": method, "params": params})


streams: list[object] = []
cancelled: list[object] = []
ticks = 0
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
        reply(id, {"events": [TICK]})
    elif method == "events/stream":
        streams.append(id)
        notify("notifications/events/active", id, cursor=str(ticks), heartbeatMs=60000)
    elif method == "test/emit":
        reply(id, {})
        ticks += 1
        for stream in streams:
            notify(
                "notifications/events/event",
                stream,
                eventId=f"tick-{stream}-{ticks}",
                name="tick",
                timestamp="2026-12-07T12:00:00Z",
                data={"tick": ticks},
                cursor=str(ticks),
            )
        notify("notifications/events/heartbeat", -1, cursor=str(ticks))
    elif method == "notifications/cancelled":
        cancelled.append(params)
        streams = [stream for stream in streams if stream != params.get("requestId")]
        reply(params.get("requestId"), {})
    elif method == "test/finish":
        streams = [stream for stream in streams if stream != params.get("stream")]
        reply(params.get("stream"), {})
        reply(id, {})
    elif method == "test/terminate":
        streams = [stream for stream in streams if stream != params.get("stream")]
        error = {"code": -32603, "message": params.get("message")}
        notify("notifications/events/terminated", params.get("stream"), error=error)
        reply(id, {})
    elif method == "test/cancelled":
        reply(id, {"cancelled": cancelled})
    elif id is not None:
        write(
            {
                "jsonrpc": "2.0",
                "id": id,
                "error": {"code": -32601, "message": f"Method not found: {method}"},
            }
        )
