"""Streamable HTTP MCP server used by mcp_http_test.py.

By default it speaks 2025-06-18 with a session: it answers initialize with
JSON and a session id, pages tools/list over two SSE responses, answers
tools/call only after asking the client for its roots on the same stream,
and keeps a GET stream open that ``push`` writes server messages to. A call
with the message "drop" breaks its SSE response after the first events and
finishes it on the GET that resumes with Last-Event-ID. ``get=False`` answers
GET with 405. ``modern=True`` is a 2026-07-28 server instead: no session, no
initialize, server/discover, the request headers and ``_meta`` checked on
every request, and change notifications on a ``subscriptions/listen`` stream.
``oauth=AuthServer`` makes it a protected resource (RFC 9728): it publishes
its metadata at the well-known path, answers a request without a live token
from that server with 401 and a ``WWW-Authenticate`` challenge, and a call to
the ``admin`` tool without the ``admin`` scope with 403 insufficient_scope.
Every request it receives is kept in ``seen`` for the test to inspect.
"""

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import cast

SESSION = "fake-session-1"
MODERN = "2026-07-28"
SCHEMA = {
    "type": "object",
    "required": ["message"],
    "properties": {"message": {"type": "string"}},
}
TOOLS = [
    {"name": name, "description": f"{name} one message", "inputSchema": SCHEMA}
    for name in ("echo", "shout")
]


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(
        self,
        modern=False,
        get=True,
        tools=None,
        oauth=None,
        resources: dict[str, str] | None = None,
    ):
        super().__init__(("127.0.0.1", 0), Handler)
        self.oauth = oauth
        self.modern = modern
        self.get = get
        self.resources = resources
        self.tools = TOOLS if tools is None else tools
        self.seen = []
        self.answers = {}
        self.answered = threading.Condition()
        # Server messages waiting for the open GET or listen stream, and
        # the SSE events a dropped call has not delivered yet.
        self.outbox = []
        self.streams = 0
        self.replay = {}
        self.stopping = False
        self.expire_next_call = threading.Event()

    @property
    def capabilities(self) -> dict:
        return {
            **({"tools": {"listChanged": True}} if self.tools else {}),
            **({"resources": {}} if self.resources is not None else {}),
        }

    @property
    def url(self):
        return f"http://127.0.0.1:{self.server_address[1]}/mcp"

    def start(self):
        threading.Thread(target=self.serve_forever, daemon=True).start()
        return self

    def stop(self):
        with self.answered:
            self.stopping = True
            self.answered.notify_all()
        self.shutdown()
        self.server_close()

    def answer(self, id, timeout=10):
        with self.answered:
            self.answered.wait_for(lambda: id in self.answers, timeout)
            return self.answers.get(id)

    def wait_for_stream(self, timeout=10):
        with self.answered:
            return self.answered.wait_for(lambda: self.streams > 0, timeout)

    def push(self, message):
        """Sends a message on the open GET or subscriptions/listen stream."""
        with self.answered:
            self.outbox.append(message)
            self.answered.notify_all()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    @property
    def mcp_server(self) -> Server:
        return cast(Server, self.server)

    def log_message(self, format, *args):
        pass

    def record(self, message):
        self.mcp_server.seen.append(
            {
                "verb": self.command,
                "path": self.path,
                "session": self.headers.get("mcp-session-id"),
                "version": self.headers.get("mcp-protocol-version"),
                "token": self.headers.get("x-fake-token"),
                "literal": self.headers.get("x-fake-literal"),
                "method": self.headers.get("mcp-method"),
                "name": self.headers.get("mcp-name"),
                "param": self.headers.get("mcp-param-message"),
                "last_event": self.headers.get("last-event-id"),
                "authorization": self.headers.get("authorization"),
                "message": message,
            }
        )

    def metadata_url(self):
        return f"{self.mcp_server.url.rsplit('/mcp', 1)[0]}/.well-known/oauth-protected-resource/mcp"

    def refused(self, message=None):
        """Answers 401 or 403 when OAuth is on and the token cannot do
        this; False when the request may go on."""
        oauth = self.mcp_server.oauth
        if oauth is None:
            return False
        header = self.headers.get("authorization") or ""
        scopes = oauth.scopes(header.removeprefix("Bearer ")) if header else None
        if scopes is None:
            challenge = (
                f'Bearer resource_metadata="{self.metadata_url()}", scope="read"'
            )
            self.challenge(401, challenge)
            return True
        params = (message or {}).get("params") or {}
        if params.get("name") == "admin" and "admin" not in scopes:
            challenge = (
                'Bearer error="insufficient_scope", scope="admin", '
                f'resource_metadata="{self.metadata_url()}"'
            )
            self.challenge(403, challenge)
            return True
        return False

    def challenge(self, status, value):
        self.send_response(status)
        self.send_header("www-authenticate", value)
        self.send_header("content-length", "0")
        self.end_headers()

    def do_DELETE(self):
        self.record(None)
        if self.refused():
            return
        if self.mcp_server.modern:
            return self.empty(405)
        self.empty(200 if self.headers.get("mcp-session-id") else 400)

    def do_GET(self):
        oauth = self.mcp_server.oauth
        if oauth and self.path == "/.well-known/oauth-protected-resource/mcp":
            body = json.dumps(
                {
                    "resource": self.mcp_server.url,
                    "authorization_servers": [oauth.issuer],
                    "scopes_supported": ["read"],
                }
            ).encode()
            self.send_response(200)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(body)))
            self.end_headers()
            return self.wfile.write(body)
        self.record(None)
        if self.refused():
            return
        if self.mcp_server.modern or not self.mcp_server.get:
            return self.empty(405)
        if self.headers.get("mcp-session-id") != SESSION:
            return self.empty(400)
        last = self.headers.get("last-event-id") or ""
        if last.startswith("call-"):
            return self.resume(last)
        self.start_events()
        self.stream(prefix="listen")

    def resume(self, last):
        events = self.mcp_server.replay.pop(last.rsplit("-", 1)[0], None)
        if events is None:
            return self.empty(404)
        self.start_events()
        for event_id, message in events:
            self.event(message, event_id)

    def stream(self, prefix, tag=None):
        """Writes pushed messages until the server stops."""
        count = 0
        with self.mcp_server.answered:
            self.mcp_server.streams += 1
            self.mcp_server.answered.notify_all()
        while True:
            with self.mcp_server.answered:
                self.mcp_server.answered.wait_for(
                    lambda: self.mcp_server.outbox or self.mcp_server.stopping, 1
                )
                if self.mcp_server.stopping:
                    return
                messages, self.mcp_server.outbox[:] = list(self.mcp_server.outbox), []
            for message in messages:
                count += 1
                if tag is not None:
                    params = message.setdefault("params", {})
                    params.setdefault("_meta", {})[
                        "io.modelcontextprotocol/subscriptionId"
                    ] = tag
                try:
                    self.event(message, f"{prefix}-{count}")
                except OSError:
                    return

    def do_POST(self):
        length = int(self.headers.get("content-length") or 0)
        message = json.loads(self.rfile.read(length))
        self.record(message)
        if self.refused(message):
            return
        if self.mcp_server.modern:
            return self.modern(message)
        method, id = message.get("method"), message.get("id")
        if method is None:
            with self.mcp_server.answered:
                self.mcp_server.answers[id] = message
                self.mcp_server.answered.notify_all()
            return self.accepted()
        if id is None:
            if method == "notifications/cancelled":
                key = ("cancelled", message["params"]["requestId"])
                with self.mcp_server.answered:
                    self.mcp_server.answers[key] = message
                    self.mcp_server.answered.notify_all()
            return self.accepted()
        if method == "initialize":
            return self.json(
                id,
                {
                    "protocolVersion": "2025-06-18",
                    "capabilities": self.mcp_server.capabilities,
                    "serverInfo": {"name": "fake-http", "version": "1"},
                },
                session=SESSION,
            )
        if method == "tools/call" and self.mcp_server.expire_next_call.is_set():
            self.mcp_server.expire_next_call.clear()
            return self.empty(404)
        if self.headers.get("mcp-session-id") != SESSION:
            # What session-based SDK servers answer before initialize.
            return self.json(
                None,
                error={"code": -32000, "message": "Bad Request: No valid session"},
                status=400,
            )
        if method == "tools/list":
            return self.events([reply(id, self.page(message))])
        if method == "tools/call":
            return self.call(id, message["params"])
        return self.events([reply(id, error={"code": -32601, "message": "no"})])

    def page(self, message):
        cursor = (message.get("params") or {}).get("cursor")
        tools = self.mcp_server.tools
        if cursor is None and len(tools) > 1:
            return {"tools": tools[:1], "nextCursor": "page-2"}
        return {"tools": tools[1:] if cursor else tools}

    def call(self, id, params):
        self.start_events()
        message = params["arguments"].get("message")
        if message == "hang":
            # Answer nothing until the client cancels the request.
            self.mcp_server.answer(("cancelled", id), timeout=20)
            return
        if message == "drop":
            return self.drop(id, params)
        asked = f"roots-{id}"
        self.event(
            {
                "jsonrpc": "2.0",
                "method": "notifications/progress",
                "params": {"progressToken": 1, "progress": 0},
            }
        )
        self.event({"jsonrpc": "2.0", "id": asked, "method": "roots/list"})
        answer = self.mcp_server.answer(asked) or {}
        self.event(reply(id, echoed(params, answer.get("error", {}).get("code"))))

    def drop(self, id, params):
        """Primes the stream, sends a progress event, then closes the
        connection; the response waits for a GET with Last-Event-ID."""
        stream = f"call-{id}"
        progress = {
            "jsonrpc": "2.0",
            "method": "notifications/progress",
            "params": {"progressToken": 1, "progress": 1},
        }
        self.mcp_server.replay[stream] = [(f"{stream}-3", reply(id, echoed(params)))]
        self.wfile.write(f"id: {stream}-1\nretry: 100\ndata:\n\n".encode())
        self.event(progress, f"{stream}-2")
        self.wfile.flush()

    def modern(self, message):
        method, id = message.get("method"), message.get("id")
        params = message.get("params") or {}
        meta = params.get("_meta") or {}
        if (
            self.headers.get("mcp-protocol-version") != MODERN
            or meta.get("io.modelcontextprotocol/protocolVersion") != MODERN
        ):
            return self.json(
                id,
                error={
                    "code": -32022,
                    "message": "Unsupported protocol version",
                    "data": {"supported": [MODERN], "requested": None},
                },
                status=400,
            )
        if "io.modelcontextprotocol/clientCapabilities" not in meta:
            return self.json(
                id, error={"code": -32602, "message": "no capabilities"}, status=400
            )
        name = params.get("name") or params.get("uri")
        if self.headers.get("mcp-method") != method or (
            method in ("tools/call", "resources/read", "prompts/get")
            and self.headers.get("mcp-name") != name
        ):
            return self.json(
                id, error={"code": -32020, "message": "Header mismatch"}, status=400
            )
        if method == "server/discover":
            return self.json(
                id,
                {
                    "resultType": "complete",
                    "supportedVersions": [MODERN],
                    "capabilities": self.mcp_server.capabilities,
                    "_meta": {
                        "io.modelcontextprotocol/serverInfo": {
                            "name": "fake-modern",
                            "version": "1",
                        }
                    },
                },
            )
        if method in ("resources/list", "resources/templates/list"):
            key = "resources" if method == "resources/list" else "resourceTemplates"
            return self.json(id, {"resultType": "complete", key: []})
        if method == "resources/read":
            uri = message["params"]["uri"]
            resources = self.mcp_server.resources or {}
            if uri not in resources:
                return self.json(
                    id, error={"code": -32002, "message": "resource not found"}
                )
            return self.json(id, {"contents": [{"uri": uri, "text": resources[uri]}]})
        if method == "tools/list":
            page = self.page(message)
            page.update(resultType="complete", ttlMs=0, cacheScope="private")
            return self.json(id, page)
        if method == "tools/call":
            text = params["arguments"].get("message")
            if self.headers.get("mcp-param-message") != text:
                return self.json(
                    id,
                    error={"code": -32020, "message": "Mcp-Param-Message"},
                    status=400,
                )
            return self.json(id, {"resultType": "complete", **echoed(params)})
        if method == "subscriptions/listen":
            self.start_events()
            self.event(
                {
                    "jsonrpc": "2.0",
                    "method": "notifications/subscriptions/acknowledged",
                    "params": {
                        "_meta": {"io.modelcontextprotocol/subscriptionId": id},
                        "notifications": {"toolsListChanged": True},
                    },
                }
            )
            return self.stream(prefix="sub", tag=id)
        return self.json(
            id, error={"code": -32601, "message": "Method not found"}, status=404
        )

    def accepted(self):
        self.empty(202)

    def empty(self, status):
        self.send_response(status)
        self.send_header("content-length", "0")
        self.end_headers()

    def json(self, id, result=None, session=None, error=None, status=200):
        body = json.dumps(reply(id, result, error)).encode()
        self.send_response(status)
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

    def event(self, message, event_id=None):
        head = f"id: {event_id}\n".encode() if event_id else b""
        self.wfile.write(
            head + b"event: message\ndata: " + json.dumps(message).encode() + b"\n\n"
        )
        self.wfile.flush()

    def events(self, messages):
        self.start_events()
        for message in messages:
            self.event(message)


def echoed(params, roots=None):
    text = json.dumps(
        {
            "echoed": params["arguments"].get("message"),
            "tool": params["name"],
            "roots": roots,
        }
    )
    return {"content": [{"type": "text", "text": text}]}


def reply(id, result=None, error=None):
    body = {"jsonrpc": "2.0", "id": id}
    body["error" if error else "result"] = error or result
    return body


def serve(arguments):
    """Runs one server for a test in another process (the Gleam MCP client
    conformance suite): prints its URL, then answers one JSON command per
    stdin line with one JSON line. Commands: {"push": message},
    {"tools": [...]}, {"seen": null}, {"answer": id}, {"streams": null},
    {"expire": null}. EOF stops it."""
    import argparse
    import sys

    parser = argparse.ArgumentParser()
    parser.add_argument("--modern", action="store_true")
    parser.add_argument("--no-get", action="store_true")
    parser.add_argument("--tools")
    parser.add_argument("--resources")
    options = parser.parse_args(arguments)
    server = Server(
        modern=options.modern,
        get=not options.no_get,
        tools=json.loads(options.tools) if options.tools else None,
        resources=json.loads(options.resources) if options.resources else None,
    ).start()
    print(json.dumps(server.url), flush=True)
    for line in sys.stdin:
        command = json.loads(line)
        if "push" in command:
            server.push(command["push"])
            answer = None
        elif "tools" in command:
            server.tools = command["tools"]
            answer = None
        elif "seen" in command:
            answer = server.seen
        elif "answer" in command:
            answer = server.answer(command["answer"])
        elif "streams" in command:
            answer = server.wait_for_stream()
        elif "expire" in command:
            server.expire_next_call.set()
            answer = None
        else:
            answer = {"error": "unknown command"}
        print(json.dumps(answer), flush=True)
    server.stop()


if __name__ == "__main__":
    import sys

    serve(sys.argv[1:])
