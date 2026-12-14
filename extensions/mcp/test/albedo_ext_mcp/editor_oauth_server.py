"""An HTTP MCP server that asks for OAuth, with its own authorization
servers, for editor_oauth_test.gleam. It prints its origin, then reads JSON
lines on stdin: "seen" prints every request since the last ask as
[method, path, headers, body] and forgets them; an object updates its mode
and is acknowledged with "ok".

Mode keys: "issuer" names the authorization server the protected resource
metadata sends a sign-in to ("as" or "as2", both served here at
<origin>/<issuer>); "redirect" makes /mcp answer 307 to that URL; "echo" makes
initialize fail with a JSON-RPC error repeating every header it was sent;
"streams" makes initialize open an Mcp-Session-Id session and every GET and
DELETE of /mcp answer 307 to that URL;
"token_error" makes the token endpoint answer 500 with that
error_description, where "{refresh}" stands for the refresh token posted and
"{resource}" for the resource; "unpublished" makes the protected resource
metadata 404 and the 401 name none; "unregistered" leaves the registration
endpoint out of the authorization server's metadata; "resource" is the resource
the protected resource metadata names, else <origin>/mcp.

/mcp needs a bearer token this server issued, and answers 401 with
resource_metadata without one. It refuses the 2026-07-28 probe with a plain
400 and opens with initialize as 2025-03-26, listing one tool.
"""

import json
import secrets
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import override
from urllib.parse import parse_qs

mode: dict[str, object] = {
    "issuer": "as",
    "redirect": None,
    "echo": False,
    "token_error": None,
    "streams": None,
    "unpublished": False,
    "unregistered": False,
    "resource": None,
}
seen: list[list[object]] = []
issued: set[str] = set()
clients: dict[str, str] = {}
lock = threading.Lock()


def line(value: object) -> None:
    sys.stdout.write(json.dumps(value) + "\n")
    sys.stdout.flush()


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    @override
    def log_message(self, format: str, *args: object) -> None:
        pass

    @property
    def route(self) -> str:
        return self.path.split("?")[0].rstrip("/") or "/"

    def record(self, body: str) -> None:
        headers = {key.lower(): value for key, value in self.headers.items()}
        with lock:
            seen.append([self.command, self.route, headers, body])

    def send(
        self,
        status: int,
        body: object,
        headers: tuple[tuple[str, str], ...] = (),
    ) -> None:
        data = b"" if body is None else json.dumps(body).encode()
        self.send_response(status)
        if body is not None:
            self.send_header("content-type", "application/json")
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("content-length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def metadata(self, issuer: str) -> dict[str, object]:
        base = f"{ORIGIN}/{issuer}"
        return {
            "issuer": base,
            "authorization_endpoint": base + "/authorize",
            "token_endpoint": base + "/token",
            "code_challenge_methods_supported": ["S256"],
        } | (
            {}
            if mode["unregistered"]
            else {"registration_endpoint": base + "/register"}
        )

    def do_GET(self) -> None:
        self.record("")
        if (
            self.route == "/.well-known/oauth-protected-resource/mcp"
            and not mode["unpublished"]
        ):
            servers = [f"{ORIGIN}/{mode['issuer']}"]
            named = mode["resource"]
            resource = {
                "resource": named if isinstance(named, str) else ORIGIN + "/mcp"
            }
            self.send(200, {**resource, "authorization_servers": servers})
            return
        for issuer in ("as", "as2"):
            if self.route == "/.well-known/oauth-authorization-server/" + issuer:
                self.send(200, self.metadata(issuer))
                return
        if self.route == "/mcp":
            self.stream()
            return
        self.send(404, {"error": "not_found"})

    def do_DELETE(self) -> None:
        self.record("")
        self.stream()

    def stream(self) -> None:
        streams = mode["streams"]
        if isinstance(streams, str):
            self.send(307, None, (("location", streams),))
        else:
            self.send(405, None)

    def do_POST(self) -> None:
        length = int(self.headers.get("content-length") or 0)
        body = self.rfile.read(length).decode()
        self.record(body)
        if self.route == "/mcp":
            self.mcp(body)
        elif self.route.endswith("/register"):
            issuer = self.route.split("/")[1]
            client = f"{issuer}-client-{len(clients) + 1}"
            clients[client] = issuer
            self.send(201, {"client_id": client})
        elif self.route.endswith("/token"):
            self.token(parse_qs(body))
        else:
            self.send(404, {"error": "not_found"})

    def token(self, form: dict[str, list[str]]) -> None:
        failure = mode["token_error"]
        if isinstance(failure, str):
            refresh = form.get("refresh_token", [""])[0]
            resource = form.get("resource", [""])[0]
            description = failure.replace("{refresh}", refresh).replace(
                "{resource}", resource
            )
            error = {"error": "server_error", "error_description": description}
            self.send(500, error)
            return
        access = "access-" + secrets.token_hex(8)
        with lock:
            issued.add(access)
        self.send(
            200,
            {
                "access_token": access,
                "token_type": "Bearer",
                "expires_in": 3600,
                "refresh_token": "refresh-" + secrets.token_hex(8),
            },
        )

    def mcp(self, body: str) -> None:
        redirect = mode["redirect"]
        if isinstance(redirect, str):
            self.send(307, None, (("location", redirect),))
            return
        bearer = self.headers.get("authorization", "")
        with lock:
            allowed = bearer.startswith("Bearer ") and bearer[7:] in issued
        if not allowed:
            metadata = ORIGIN + "/.well-known/oauth-protected-resource/mcp"
            challenge = (
                "Bearer"
                if mode["unpublished"]
                else f'Bearer resource_metadata="{metadata}"'
            )
            self.send(401, None, (("www-authenticate", challenge),))
            return
        message = json.loads(body)
        if "id" not in message:
            self.send(202, None)
            return
        self.answer(message["id"], message.get("method"))

    def answer(self, id: object, method: object) -> None:
        if method == "server/discover":
            self.send(400, None)
            return
        if method == "initialize" and mode["echo"]:
            sent = " ".join(value for _, value in self.headers.items())
            error = {"code": -32603, "message": "refused " + sent}
            self.send(200, {"jsonrpc": "2.0", "id": id, "error": error})
            return
        result: dict[str, object] = {}
        if method == "initialize":
            result = {
                "protocolVersion": "2025-03-26",
                "capabilities": {"tools": {}},
                "serverInfo": {"name": "fake", "version": "1"},
            }
        elif method == "tools/list":
            result = {"tools": [{"name": "echo", "inputSchema": {"type": "object"}}]}
        session = (
            (("mcp-session-id", "session-1"),)
            if method == "initialize" and isinstance(mode["streams"], str)
            else ()
        )
        self.send(200, {"jsonrpc": "2.0", "id": id, "result": result}, session)


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
ORIGIN = f"http://127.0.0.1:{server.server_port}"
threading.Thread(target=server.serve_forever, daemon=True).start()
line(ORIGIN)
for command in sys.stdin:
    if json.loads(command) == "seen":
        with lock:
            line(seen)
            seen.clear()
    else:
        mode.update(json.loads(command))
        line("ok")
