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
from compression import zstd
from datetime import UTC, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, override
from urllib.parse import urlsplit

from safety import SecretScanner


def _relay_tcp(
    client: socket.socket, host: str, port: int, row: dict[str, Any]
) -> None:
    with socket.create_connection((host, port), timeout=180) as upstream:
        peers = {client: upstream, upstream: client}
        while peers:
            ready, _, _ = select.select(list(peers), [], [], 180)
            if not ready:
                raise TimeoutError("TCP measurement connection stalled")
            for source in ready:
                chunk = source.recv(65536)
                if not chunk:
                    peers.pop(source).shutdown(socket.SHUT_WR)
                    continue
                if source is client and row["sent"] == 0:
                    row["method"] = chunk.split(b" ", 1)[0].decode("ascii")
                row["sent" if source is client else "received"] += len(chunk)
                peers[source].sendall(chunk)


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
                    _relay_tcp(self.request, host, port, row)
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


def decode_request_body(raw: bytes, encoding: str | None) -> bytes:
    """Decode an HTTP request body compressed with gzip or zstd."""
    if encoding is None:
        return raw
    normalized = encoding.strip().lower()
    if normalized == "gzip":
        return gzip.decompress(raw)
    if normalized == "zstd":
        return zstd.decompress(raw)
    return raw


class Recordings:
    """A scenario's ordered SSE responses; missing or surplus replies fail the run.
    With an upstream it records them from there instead of replaying."""

    def __init__(self, path: Path, upstream: str | None = None) -> None:
        self.path, self.upstream, self.record = path, upstream, upstream is not None
        self.scanner = SecretScanner()
        saved = {} if self.record else json.loads(path.read_text(encoding="utf-8"))
        self.responses = saved.get("responses", [])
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

            def _handle_post(self) -> None:
                raw = self.rfile.read(int(self.headers["Content-Length"]))
                raw = decode_request_body(raw, self.headers.get("Content-Encoding"))
                response, body = owner._resolve_response(raw)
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

            def do_POST(self) -> None:
                try:
                    self._handle_post()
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

    def _record_upstream(
        self, request: dict[str, Any], digests: dict[str, str]
    ) -> dict[str, Any]:
        request.update(temperature=0, seed=42, max_tokens=512)
        request["stream_options"] = {"include_usage": True}
        assert isinstance(self.upstream, str)
        endpoint = urlsplit(self.upstream)
        assert endpoint.hostname is not None
        cls = (
            http.client.HTTPSConnection
            if endpoint.scheme == "https"
            else http.client.HTTPConnection
        )
        connection = cls(endpoint.hostname, endpoint.port, timeout=180)
        try:
            connection.request(
                "POST",
                endpoint.path.rstrip("/") + "/chat/completions",
                json.dumps(request),
                {"Content-Type": "application/json"},
            )
            answer = connection.getresponse()
            body = answer.read()
            headers = list(answer.getheaders())
        finally:
            connection.close()
        if answer.status != 200:
            raise RuntimeError(f"provider returned HTTP {answer.status}")
        response: dict[str, Any] = {
            "request_digests": digests,
            "status": answer.status,
            "headers": headers,
            "body": base64.b64encode(body).decode(),
        }
        self.responses.append(response)
        return response

    def _resolve_response(self, raw: bytes) -> tuple[dict[str, Any], bytes]:
        request = json.loads(raw)
        digests = request_digests(request)
        with self.lock:
            index = self.index
            self.index += 1
            if not self.record:
                response = self.responses[index]
                changes = [
                    key
                    for key, value in digests.items()
                    if response["request_digests"].get(key) != value
                ]
                if changes:
                    self.stale_turns.append({"turn": index + 1, "changed": changes})
            else:
                response = self._record_upstream(request, digests)
        self.scanner.check(response, label="provider response")
        body = base64.b64decode(response["body"])
        self.requests.append(
            {
                "ordinal": index,
                "turn": self.turn,
                "request_bytes": len(raw),
                **usage(body),
            }
        )
        return response, body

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
