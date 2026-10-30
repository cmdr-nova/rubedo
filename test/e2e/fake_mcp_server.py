"""Minimal line-delimited JSON-RPC MCP server used by mcp_test.py."""

import json
import os
import signal
import sys
import time
from pathlib import Path

TOOLS = [
    {
        "name": "echo",
        "description": "Echo one message back",
        "inputSchema": {
            "type": "object",
            "required": ["message"],
            "properties": {"message": {"type": "string"}},
        },
    }
]


# Optional test controls: `delay` holds the handshake for that many seconds,
# `hold` holds it while that file exists, and `tools` replaces the catalogue,
# without changing the server's config.
# `mode` is "modern" for a 2026-07-28 server (server/discover, `_meta` on
# every request, no initialize), "silent" for an older server that ignores
# methods it does not know, or "deaf" for one that ignores stdin EOF and
# SIGTERM. Every method received is appended to `seen`.
CONTROL = Path(os.environ.get("FAKE_MCP_CONTROL") or "/nonexistent")
MODERN = "2026-07-28"


def control(name):
    path = CONTROL / name
    return path.read_text() if path.exists() else None


MODE = control("mode")
if MODE == "deaf":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    (CONTROL / "pid").write_text(str(os.getpid()))


def record(method):
    if CONTROL.exists():
        with (CONTROL / "seen").open("a") as seen:
            seen.write(f"{method}\n")


def reply(id, result=None, error=None):
    body = {"jsonrpc": "2.0", "id": id}
    body["error" if error else "result"] = error or result
    sys.stdout.write(json.dumps(body) + chr(10))
    sys.stdout.flush()


for line in sys.stdin:
    message = json.loads(line) if line.strip() else {}
    method, id = message.get("method"), message.get("id")
    record(method)
    if id is None:
        continue
    meta = (message.get("params") or {}).get("_meta") or {}
    if MODE == "modern" and method == "server/discover":
        reply(
            id,
            {
                "resultType": "complete",
                "supportedVersions": [MODERN],
                "capabilities": {"tools": {}},
            },
        )
    elif MODE == "modern" and (
        meta.get("io.modelcontextprotocol/protocolVersion") != MODERN
        or "io.modelcontextprotocol/clientCapabilities" not in meta
    ):
        reply(id, error={"code": -32602, "message": f"this server speaks {MODERN}"})
    elif MODE == "silent" and method not in ("initialize", "tools/list", "tools/call"):
        continue
    elif method == "initialize":
        time.sleep(float(control("delay") or 0))
        while control("hold") is not None:
            time.sleep(0.05)
        reply(
            id,
            {
                "protocolVersion": "2025-06-18",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "fake", "version": "1"},
            },
        )
    elif method == "tools/list":
        tools = control("tools")
        reply(id, {"tools": json.loads(tools) if tools else TOOLS})
    elif method == "tools/call":
        arguments = message["params"].get("arguments", {})
        if arguments.get("message") == "fail":
            reply(id, error={"code": -32000, "message": "the tool exploded"})
            continue
        reply(
            id,
            {
                "content": [
                    {
                        "type": "text",
                        "text": json.dumps(
                            {
                                "echoed": arguments.get("message"),
                                "secret": os.environ.get("FAKE_SECRET"),
                                "ambient": os.environ.get("ALBEDO_MCP_AMBIENT"),
                            }
                        ),
                    }
                ]
            },
        )
    elif method == "ping":
        reply(id, {})
    else:
        reply(id, error={"code": -32601, "message": "method not found"})

Path(os.environ["FAKE_MCP_CLOSED"]).write_text("closed")
if MODE == "deaf":
    time.sleep(120)
