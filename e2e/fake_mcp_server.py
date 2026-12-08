"""Minimal line-delimited JSON-RPC MCP server used by the MCP scenarios.

Run with no arguments it speaks over stdio. `--socket PATH` listens on that
unix socket instead and serves every connection the same way, one thread
each, until it is killed.
"""

import json
import os
import signal
import socket
import sys
import threading
import time
from collections.abc import Callable, Iterable
from pathlib import Path
from typing import Any, TextIO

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
# `hold` holds it while that file exists, `tools` replaces the catalogue, and
# `instructions` is sent as the initialize result's instructions, without
# changing the server's config.
# `mode` is "modern" for a 2026-07-28 server (server/discover, `_meta` on
# every request, no initialize), "silent" for an older server that ignores
# methods it does not know, or "deaf" for one that ignores stdin EOF and
# SIGTERM. Every method received is appended to `seen`, and the server's pid
# is written to `pid`.
# `channel` makes it a Claude Code channel server: it declares
# capabilities.experimental["claude/channel"], and every connection pushes
# one notifications/claude/channel for each `push-*` file that appears, with
# the file's JSON as its params.
CONTROL = Path(os.environ.get("FAKE_MCP_CONTROL") or "/nonexistent")
MODERN = "2026-07-28"


REVISIONS = {"2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"}
STRICT = os.environ.get("FAKE_MCP_STRICT") == "1"
REFUSE = os.environ.get("FAKE_MCP_REFUSE_INITIALIZE") == "1"
RECORD = os.environ.get("FAKE_MCP_RECORD")
if os.environ.get("FAKE_MCP_PIDFILE"):
    Path(os.environ["FAKE_MCP_PIDFILE"]).write_text(str(os.getpid()), encoding="utf-8")


def control(name: str) -> str | None:
    path = CONTROL / name
    return path.read_text(encoding="utf-8") if path.exists() else None


MODE = control("mode")
if MODE == "deaf":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
if CONTROL.exists():
    (CONTROL / "pid").write_text(str(os.getpid()), encoding="utf-8")


def record(method: Any) -> None:
    if CONTROL.exists():
        with (CONTROL / "seen").open("a", encoding="utf-8") as seen:
            seen.write(f"{method}\n")


def capabilities() -> dict[str, Any]:
    resources = control("resources")
    return {
        **({"tools": {}} if control("tools") != "[]" else {}),
        **({"resources": {}} if resources is not None else {}),
        **(
            {"experimental": {"claude/channel": {}}}
            if control("channel") is not None
            else {}
        ),
    }


def initialized(
    params: dict[str, Any],
) -> tuple[dict[str, Any] | None, dict[str, Any] | None]:
    """The answer to an initialize, under the opt-in modes above."""
    if REFUSE:
        return None, {"code": -32603, "message": "initialize refused"}
    if not STRICT:
        instructions = control("instructions")
        return {
            "protocolVersion": "2025-06-18",
            "capabilities": capabilities(),
            "serverInfo": {"name": "fake", "version": "1"},
            **({"instructions": instructions} if instructions else {}),
        }, None
    version = params.get("protocolVersion")
    if version not in REVISIONS:
        return None, {
            "code": -32602,
            "message": f"unsupported protocolVersion: {version!r}",
        }
    return {
        "protocolVersion": version,
        "capabilities": capabilities(),
        "serverInfo": {"name": "fake", "version": "1"},
    }, None


def pushes(write: Callable[[dict[str, Any]], None]) -> None:
    """Push each `push-*` control file once, as a channel notification."""
    sent = set()
    while True:
        for path in sorted(CONTROL.glob("push-*")):
            if path.name not in sent:
                sent.add(path.name)
                write(
                    {
                        "jsonrpc": "2.0",
                        "method": "notifications/claude/channel",
                        "params": json.loads(path.read_text(encoding="utf-8")),
                    }
                )
        time.sleep(0.1)


def serve(lines: Iterable[str], out: TextIO) -> None:
    """Answer one connection's requests, read from `lines` and written to `out`."""
    lock = threading.Lock()

    def write(body: dict[str, Any]) -> None:
        with lock:
            out.write(json.dumps(body) + chr(10))
            out.flush()

    def reply(id: Any, result: Any = None, error: Any = None) -> None:
        body = {"jsonrpc": "2.0", "id": id}
        body["error" if error else "result"] = error or result
        write(body)

    if control("channel") is not None:
        threading.Thread(target=pushes, args=(write,), daemon=True).start()
    for line in lines:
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
                    "capabilities": capabilities(),
                },
            )
        elif MODE == "modern" and (
            meta.get("io.modelcontextprotocol/protocolVersion") != MODERN
            or "io.modelcontextprotocol/clientCapabilities" not in meta
        ):
            reply(id, error={"code": -32602, "message": f"this server speaks {MODERN}"})
        elif MODE == "silent" and method not in (
            "initialize",
            "tools/list",
            "tools/call",
        ):
            continue
        elif method == "initialize":
            time.sleep(float(control("delay") or 0))
            while control("hold") is not None:
                time.sleep(0.05)
            params = message.get("params") or {}
            if RECORD:
                with Path(RECORD).open("a", encoding="utf-8") as record_file:
                    record_file.write(json.dumps(params) + chr(10))
            result, error = initialized(params)
            reply(id, result, error=error)
        elif method in ("resources/list", "resources/templates/list"):
            key = "resources" if method == "resources/list" else "resourceTemplates"
            reply(id, {key: []})
        elif method == "resources/read":
            uri = message["params"]["uri"]
            resources = json.loads(control("resources") or "{}")
            if uri in resources:
                reply(id, {"contents": [{"uri": uri, "text": resources[uri]}]})
            else:
                reply(id, error={"code": -32002, "message": "resource not found"})
        elif method == "tools/list" and "tools" not in capabilities():
            reply(id, error={"code": -32601, "message": "method not found"})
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
                                    "literal": os.environ.get("FAKE_LITERAL"),
                                    "referenced": os.environ.get("FAKE_REFERRED"),
                                    **(
                                        {"cwd": str(Path.cwd())}
                                        if os.environ.get("FAKE_REPORT_CWD")
                                        else {}
                                    ),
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


def listen(path: str) -> None:
    """Serve every connection to the unix socket at `path`."""
    server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    server.bind(path)
    server.listen()
    while True:
        connection, _ = server.accept()
        stream = connection.makefile("rw", encoding="utf-8")
        threading.Thread(target=serve, args=(stream, stream), daemon=True).start()


if sys.argv[1:2] == ["--socket"]:
    listen(sys.argv[2])
serve(sys.stdin, sys.stdout)

if os.environ.get("FAKE_MCP_CLOSED"):
    Path(os.environ["FAKE_MCP_CLOSED"]).write_text("closed", encoding="utf-8")
if MODE == "deaf":
    time.sleep(120)
