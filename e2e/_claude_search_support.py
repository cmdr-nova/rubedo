"""A private TLS Messages fixture for Claude's fixed subscription endpoint."""

import json
import ssl
import threading
from collections.abc import Iterable
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

from network_support import TunnelProxy

TLS = Path(__file__).parent / "fixtures" / "claude_search"
ACCOUNT = "91620b13-a407-4d23-8ce0-ad339ffc4a19"


class HostedSearch:
    def __init__(self, events: Iterable[dict[str, Any]]) -> None:
        fixture = self
        self.requests: list[tuple[str, Any]] = []
        stream = "".join(
            f"event: {event['type']}\ndata: {json.dumps(event)}\n\n" for event in events
        ).encode()

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args: Any, **kwargs: Any) -> None:
                pass

            def do_GET(self) -> None:
                if self.path != "/api/oauth/profile":
                    self.send_error(404)
                    return
                profile = json.dumps({"account": {"uuid": ACCOUNT}}).encode()
                self.reply("application/json", profile)

            def do_POST(self) -> None:
                size = int(self.headers["Content-Length"])
                fixture.requests.append((self.path, json.loads(self.rfile.read(size))))
                self.reply("text/event-stream", stream)

            def reply(self, mime: str, payload: bytes) -> None:
                self.send_response(200)
                self.send_header("Content-Type", mime)
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(TLS / "server.pem")
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.socket = context.wrap_socket(self.server.socket, server_side=True)
        self.thread = threading.Thread(target=self.server.serve_forever)
        self.thread.start()
        self.proxy = TunnelProxy(
            targets={"api.anthropic.com": self.server.server_address}
        )

    def prepare(self, app: Any) -> None:
        # Only this daemon trusts the fixture CA. The tunnel has no remote targets.
        app.env["ERL_FLAGS"] += (
            f" -public_key cacerts_path '{json.dumps(str(TLS / 'ca.pem'))}'"
        )
        app.write_extensions(
            {
                "network": {
                    "proxies": {"local": self.proxy.url},
                    "services": {"claude": "local"},
                },
                "claude": {"searchModel": "claude-haiku-4-5"},
                "web-search": {"off": ["antigravity", "codex", "exa", "perplexity"]},
            }
        )
        app.store_secrets(
            "accounts",
            {
                "anthropic": [
                    {
                        "type": "oauth",
                        "access": "fixture-access",
                        "refresh": "fixture-refresh",
                        "expires": 4102444800000,
                        "accountId": ACCOUNT,
                        "accountUuid": ACCOUNT,
                    }
                ]
            },
        )

    def close(self) -> None:
        self.proxy.close()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
