"""Streamable HTTP MCP server used by mcp_http_test.py.

It answers initialize with JSON and a session id, pages tools/list over two
SSE responses, and answers tools/call only after asking the client for its
roots on the same stream and hearing back. Every request it receives is kept
in ``seen`` for the test to inspect.
"""

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SESSION = "fake-session-1"
TOOLS = [
    {
        "name": name,
        "description": f"{name} one message",
        "inputSchema": {
            "type": "object",
            "required": ["message"],
            "properties": {"message": {"type": "string"}},
        },
    }
    for name in ("echo", "shout")
]


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.seen = []
        self.answers = {}
        self.answered = threading.Condition()

    @property
    def url(self):
        return f"http://127.0.0.1:{self.server_address[1]}/mcp"

    def start(self):
        threading.Thread(target=self.serve_forever, daemon=True).start()
        return self

    def stop(self):
        self.shutdown()
        self.server_close()

    def answer(self, id, timeout=10):
        with self.answered:
            self.answered.wait_for(lambda: id in self.answers, timeout)
            return self.answers.get(id)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server: Server

    def log_message(self, format, *args):
        pass

    def record(self, message):
        self.server.seen.append(
            {
                "verb": self.command,
                "session": self.headers.get("mcp-session-id"),
                "version": self.headers.get("mcp-protocol-version"),
                "token": self.headers.get("x-fake-token"),
                "message": message,
            }
        )

    def do_DELETE(self):
        self.record(None)
        self.send_response(200 if self.headers.get("mcp-session-id") else 400)
        self.send_header("content-length", "0")
        self.end_headers()

    def do_POST(self):
        length = int(self.headers.get("content-length") or 0)
        message = json.loads(self.rfile.read(length))
        self.record(message)
        method, id = message.get("method"), message.get("id")
        if method is None:
            with self.server.answered:
                self.server.answers[id] = message
                self.server.answered.notify_all()
            return self.accepted()
        if id is None:
            if method == "notifications/cancelled":
                key = ("cancelled", message["params"]["requestId"])
                with self.server.answered:
                    self.server.answers[key] = message
                    self.server.answered.notify_all()
            return self.accepted()
        if method == "initialize":
            return self.json(
                id,
                {
                    "protocolVersion": "2025-06-18",
                    "capabilities": {"tools": {"listChanged": True}},
                    "serverInfo": {"name": "fake-http", "version": "1"},
                },
                session=SESSION,
            )
        if self.headers.get("mcp-session-id") != SESSION:
            return self.empty(400)
        if method == "tools/list":
            cursor = (message.get("params") or {}).get("cursor")
            page = (
                {"tools": TOOLS[:1], "nextCursor": "page-2"}
                if cursor is None
                else {"tools": TOOLS[1:]}
            )
            return self.events([reply(id, page)])
        if method == "tools/call":
            return self.call(id, message["params"])
        return self.events([reply(id, error={"code": -32601, "message": "no"})])

    def call(self, id, params):
        self.start_events()
        if params["arguments"].get("message") == "hang":
            # Answer nothing until the client cancels the request.
            self.server.answer(("cancelled", id), timeout=20)
            return
        asked = f"roots-{id}"
        self.event(
            {
                "jsonrpc": "2.0",
                "method": "notifications/progress",
                "params": {"progressToken": 1, "progress": 0},
            }
        )
        self.event({"jsonrpc": "2.0", "id": asked, "method": "roots/list"})
        answer = self.server.answer(asked) or {}
        text = json.dumps(
            {
                "echoed": params["arguments"].get("message"),
                "tool": params["name"],
                "roots": answer.get("error", {}).get("code"),
            }
        )
        self.event(reply(id, {"content": [{"type": "text", "text": text}]}))

    def accepted(self):
        self.empty(202)

    def empty(self, status):
        self.send_response(status)
        self.send_header("content-length", "0")
        self.end_headers()

    def json(self, id, result, session=None):
        body = json.dumps(reply(id, result)).encode()
        self.send_response(200)
        self.send_header("content-type", "application/json")
        self.send_header("content-length", str(len(body)))
        if session:
            self.send_header("mcp-session-id", session)
        self.end_headers()
        self.wfile.write(body)

    def start_events(self):
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.send_header("connection", "close")
        self.end_headers()
        self.close_connection = True

    def event(self, message):
        self.wfile.write(
            b"event: message\ndata: " + json.dumps(message).encode() + b"\n\n"
        )
        self.wfile.flush()

    def events(self, messages):
        self.start_events()
        for message in messages:
            self.event(message)


def reply(id, result=None, error=None):
    body = {"jsonrpc": "2.0", "id": id}
    body["error" if error else "result"] = error or result
    return body
