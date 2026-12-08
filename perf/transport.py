"""Count TCP payload bytes without changing requests; replay recorded or
generated SSE."""

import base64
import gzip
import hashlib
import http.client
import json
import re
import select
import socket
import socketserver
import threading
from datetime import UTC, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, override
from urllib.parse import urlsplit

from safety import SecretScanner


class TCPProxy:
    """One ledger entry per connection, including HTTP headers and chunk framing."""

    def __init__(self, host: str, port: int) -> None:
        self.rows: list[dict[str, Any]] = []
        self.errors: list[str] = []
        owner = self

        class Handler(socketserver.BaseRequestHandler):
            @override
            def handle(self) -> None:
                row: dict[str, Any] = {"sent": 0, "received": 0}
                owner.rows.append(row)
                try:
                    with socket.create_connection(
                        (host, port), timeout=180
                    ) as upstream:
                        peers = {self.request: upstream, upstream: self.request}
                        while peers:
                            ready, _, _ = select.select(list(peers), [], [], 180)
                            if not ready:
                                raise TimeoutError("TCP measurement connection stalled")
                            for source in ready:
                                chunk = source.recv(65536)
                                if not chunk:
                                    peers.pop(source).shutdown(socket.SHUT_WR)
                                    continue
                                if source is self.request and row["sent"] == 0:
                                    row["method"] = chunk.split(b" ", 1)[0].decode(
                                        "ascii"
                                    )
                                row[
                                    "sent" if source is self.request else "received"
                                ] += len(chunk)
                                peers[source].sendall(chunk)
                except ConnectionResetError, BrokenPipeError:
                    # SSE readers close after their first complete page.
                    pass
                except Exception as error:  # noqa: BLE001
                    owner.errors.append(str(error))

        class Server(socketserver.ThreadingTCPServer):
            allow_reuse_address = True
            daemon_threads = True

        self.server = Server(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def totals(self) -> dict[str, int]:
        return {key: sum(row[key] for row in self.rows) for key in ("sent", "received")}

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        if self.errors:
            raise RuntimeError(self.errors)


def usage(body: bytes) -> dict[str, int]:
    result = {"prompt_tokens": 0, "cached_tokens": 0}
    for line in body.splitlines():
        if not line.startswith(b"data: ") or line == b"data: [DONE]":
            continue
        item = json.loads(line[6:])
        counts = item.get("usage") or {}
        if counts:
            result["prompt_tokens"] = counts.get("prompt_tokens", 0)
            result["cached_tokens"] = counts.get("prompt_tokens_details", {}).get(
                "cached_tokens", 0
            )
    return result


def request_digests(request: dict[str, Any]) -> dict[str, str]:
    def digest(value: Any) -> str:
        # Paths, UUIDs and timestamps identify this run, not a request shape.
        text = json.dumps(value, sort_keys=True, separators=(",", ":"))
        # Wherever the scratch root and snapshot live (host, container).
        text = re.sub(
            r"[^\s\"<>\\]*/e2e-\d+/perf-[^/\s\"<>\\]+(?:/workspace-[^/\s\"<>\\]+)?",
            "<fixture>",
            text,
        )
        text = re.sub(r"[^\s\"<>\\]*/albedo/priv/", "<snapshot>/albedo/priv/", text)
        text = re.sub(r"[0-9a-f]{8}-[0-9a-f-]{27,}", "<id>", text)
        return hashlib.sha256(text.encode()).hexdigest()

    messages = request.get("messages", [])
    return {
        "system_prompt": digest(
            [
                item.get("content")
                for item in messages
                if item.get("role") in ("system", "developer")
            ]
        ),
        "tool_schemas": digest(request.get("tools", [])),
        "message_shapes": digest(
            [
                {
                    key: (value if key in ("role", "type") else type(value).__name__)
                    for key, value in item.items()
                }
                for item in messages
            ]
        ),
    }


class Recordings:
    """A scenario's ordered SSE responses; missing or surplus replies fail the run.
    With an upstream it records them from there instead of replaying."""

    def __init__(self, path: Path, upstream: str | None = None) -> None:
        self.path, self.upstream, self.record = path, upstream, upstream is not None
        self.scanner = SecretScanner()
        saved = {} if self.record else json.loads(path.read_text(encoding="utf-8"))
        self.responses = saved.get("responses", [])
        self.synthetic = saved.get("synthetic", False)
        self.recorded_at = saved.get("recorded_at", datetime.now(UTC).isoformat())
        self.stale_turns: list[dict[str, Any]] = []
        self.index = 0
        self.turn = 0
        self.requests: list[dict[str, Any]] = []
        self.errors: list[str] = []
        self.lock = threading.Lock()
        owner = self

        class Handler(BaseHTTPRequestHandler):
            @override
            def log_message(self, format: str, *args: Any) -> None:
                pass

            def do_GET(self) -> None:
                body = json.dumps(
                    {"object": "list", "data": [{"id": owner.model}]}
                ).encode()
                self.send_response_only(200)
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(body)

            def do_POST(self) -> None:
                try:
                    raw = self.rfile.read(int(self.headers["Content-Length"]))
                    if self.headers.get("Content-Encoding") == "gzip":
                        raw = gzip.decompress(raw)
                    request = json.loads(raw)
                    digests = request_digests(request)
                    with owner.lock:
                        index = owner.index
                        owner.index += 1
                        if not owner.record:
                            response = owner.responses[index]
                            changes = (
                                []
                                if owner.synthetic
                                else [
                                    key
                                    for key, value in digests.items()
                                    if response["request_digests"].get(key) != value
                                ]
                            )
                            if changes:
                                owner.stale_turns.append(
                                    {"turn": index + 1, "changed": changes}
                                )
                        else:
                            request.update(temperature=0, seed=42, max_tokens=512)
                            request["stream_options"] = {"include_usage": True}
                            assert isinstance(owner.upstream, str)
                            endpoint = urlsplit(owner.upstream)
                            assert endpoint.hostname is not None
                            cls = (
                                http.client.HTTPSConnection
                                if endpoint.scheme == "https"
                                else http.client.HTTPConnection
                            )
                            connection = cls(
                                endpoint.hostname, endpoint.port, timeout=180
                            )
                            try:
                                connection.request(
                                    "POST",
                                    endpoint.path.rstrip("/") + "/chat/completions",
                                    json.dumps(request),
                                    {"Content-Type": "application/json"},
                                )
                                answer = connection.getresponse()
                                body = answer.read()
                                if answer.status != 200:
                                    raise RuntimeError(
                                        f"provider returned HTTP {answer.status}"
                                    )
                                response: dict[str, Any] = {
                                    "request_digests": digests,
                                    "status": answer.status,
                                    "headers": list(answer.getheaders()),
                                    "body": base64.b64encode(body).decode(),
                                }
                                owner.responses.append(response)
                            finally:
                                connection.close()
                    owner.scanner.check(response, label="provider response")
                    body = base64.b64decode(response["body"])
                    owner.requests.append(
                        {
                            "ordinal": index,
                            "turn": owner.turn,
                            "request_bytes": len(raw),
                            **usage(body),
                        }
                    )
                    self.send_response_only(response["status"])
                    for key, value in response["headers"]:
                        if key.lower() not in (
                            "content-length",
                            "transfer-encoding",
                            "connection",
                        ):
                            self.send_header(key, value)
                    self.send_header("Content-Length", str(len(body)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    # Preserve every SSE byte, with bounded streaming writes.
                    for offset in range(0, len(body), 1024):
                        self.wfile.write(body[offset : offset + 1024])
                        self.wfile.flush()
                except Exception as error:  # noqa: BLE001
                    owner.errors.append(str(error))
                    # A non-retryable status stops the product transport from
                    # repeating an unavailable or quota-limited measurement.
                    self.send_error(400, str(error))

        self.model = self.discover_model() if self.record else saved["model"]
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.proxy = TCPProxy("127.0.0.1", self.server.server_address[1])
        self.url = self.proxy.url + "/v1"

    def discover_model(self) -> str:
        assert isinstance(self.upstream, str)
        endpoint = urlsplit(self.upstream)
        assert endpoint.hostname is not None
        cls = (
            http.client.HTTPSConnection
            if endpoint.scheme == "https"
            else http.client.HTTPConnection
        )
        connection = cls(endpoint.hostname, endpoint.port, timeout=30)
        try:
            connection.request(
                "GET",
                endpoint.path.rstrip("/") + "/models",
            )
            response = connection.getresponse()
            if response.status != 200:
                raise RuntimeError(f"model discovery: HTTP {response.status}")
            return json.loads(response.read())["data"][0]["id"]
        finally:
            connection.close()

    def close(self, *, complete: bool = True) -> None:
        """Stop serving. Only a scenario that completed is checked for unused
        responses and recorded; a failed one keeps its own error."""
        self.proxy.close()
        self.server.shutdown()
        self.server.server_close()
        self.thread.join()
        if self.errors:
            raise RuntimeError(self.errors)
        if not complete:
            return
        if not self.record and self.index != len(self.responses):
            raise AssertionError(
                f"{self.path}: consumed {self.index}/{len(self.responses)} responses"
            )
        if self.record:
            self.scanner.write_json(
                self.path,
                {
                    "recorded_at": self.recorded_at,
                    "model": self.model,
                    "sampling": {"temperature": 0, "seed": 42, "max_tokens": 512},
                    "responses": self.responses,
                },
            )
