"""The v3 endpoints used by the Honcho extension, served over loopback."""

import json
import re
import threading
import time
from datetime import UTC, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, override
from urllib.parse import urlsplit


class Honcho:
    def __init__(self) -> None:
        self.messages: list[dict[str, Any]] = []
        self.offline = threading.Event()
        self.attempted = threading.Event()
        self._rows: dict[str, list[dict[str, Any]]] = {}
        self._joined: dict[str, dict[str, datetime]] = {}
        self._peers: set[str] = set()
        self.chats: list[tuple[str, Any, Any]] = []
        self.chat_delay: float = 0
        self._representation = ""
        self.lose_next_receipt = False
        self._lock = threading.Lock()
        owner = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self) -> None:
                path = urlsplit(self.path).path
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                if self.headers.get("Authorization") != "Bearer fixture-key":
                    status, answer = 401, {}
                else:
                    with owner._lock:
                        status, answer = owner._route(path, body)
                if path.endswith("/chat") and owner.chat_delay:
                    time.sleep(owner.chat_delay)  # noqa: AL030 -- fake server /chat delay
                payload = json.dumps(answer).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.end_headers()
                self.wfile.write(payload)

            @override
            def log_message(self, *args: Any, **kwargs: Any) -> None:
                pass

        self._server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self._server.server_port}"
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()
        self._thread.join()

    def _chat_route(self, peer: str, body: dict[str, Any]) -> tuple[int, Any]:
        remote = body.get("session_id")
        self.chats.append((peer, body["query"], remote))
        if remote is not None and peer not in self._joined.get(remote, {}):
            return 404, {}
        if peer == "person":
            return 200, {"content": self._representation}
        # A peer lookup can see every message that peer authored, even
        # across sessions. Accidental reuse across audiences is observable.
        contents = [row["content"] for row in self.messages if row["peer_id"] == peer]
        return 200, {"content": "Remembered: " + ", ".join(contents)}

    def _post_messages(
        self, session_id: str, rows: list[dict[str, Any]], body: dict[str, Any]
    ) -> tuple[int, Any]:
        self.attempted.set()
        if self.offline.is_set():
            return 429, {}
        posted = []
        for message in body["messages"]:
            if (
                message["peer_id"] not in self._peers
                or len(message["content"]) > 25_000
            ):
                return 422, {}
            row = {**message, "id": str(len(self.messages) + 1)}
            rows.append(row)
            self.messages.append(row)
            posted.append(row)
            if (
                row["peer_id"] == "person"
                and row["content"] == "I prefer narrow diffs."
                and datetime.fromisoformat(row["created_at"])
                >= self._joined[session_id]["person"]
            ):
                self._representation = "Prefers narrow diffs."
        if self.lose_next_receipt:
            self.lose_next_receipt = False
            return 503, {}
        return 201, posted

    def _create_session(self, body: dict[str, Any]) -> tuple[int, Any]:
        if not body["peers"] or not set(body["peers"]) <= self._peers:
            return 422, {}
        self._joined[body["id"]] = {
            peer: datetime.fromisoformat(membership["joined_at"])
            if membership.get("joined_at")
            else datetime.now(UTC)
            for peer, membership in body["peers"].items()
        }
        self._rows.setdefault(body["id"], [])
        return 200, {"id": body["id"]}

    def _list_messages(
        self, rows: list[dict[str, Any]], body: dict[str, Any]
    ) -> tuple[int, Any]:
        metadata = body["filters"]["metadata"]
        items = [
            row
            for row in rows
            if all(row["metadata"].get(k) == v for k, v in metadata.items())
        ]
        return 200, {"items": items[:2], "total": len(items)}

    def _route(self, path: str, body: dict[str, Any]) -> tuple[int, Any]:
        workspace = "/v3/workspaces/fixture"
        if path == "/v3/workspaces" and body["id"] == "fixture":
            return 200, {"id": body["id"]}
        if path == f"{workspace}/peers":
            self._peers.add(body["id"])
            return 200, {"id": body["id"]}
        if path == f"{workspace}/sessions":
            return self._create_session(body)
        if path == f"{workspace}/peers/person/representation" and body["search_query"]:
            return 200, {"representation": self._representation}
        chat = re.fullmatch(rf"{workspace}/peers/([a-zA-Z0-9_-]+)/chat", path)
        if chat and body["query"] and chat[1] in self._peers:
            return self._chat_route(chat[1], body)

        match = re.fullmatch(
            rf"{workspace}/sessions/([a-zA-Z0-9_-]+)/messages(/list)?", path
        )
        if not match or match[1] not in self._rows:
            return 404, {}
        rows = self._rows[match[1]]
        if match[2]:
            return self._list_messages(rows, body)
        return self._post_messages(match[1], rows, body)
