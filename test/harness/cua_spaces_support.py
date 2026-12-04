"""A fake cua-spacesd for the cua.spaces tests: gRPC-Web over HTTP/1.1 on loopback."""

from __future__ import annotations

import collections
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, cast

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python"))
from albedo_plugins import cua_spaces as spaces  # noqa: E402

REFLECTION = spaces.REFLECTION.lstrip("/")


class _Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self) -> None:
        if self.headers.get("transfer-encoding", "").lower() == "chunked":
            body = b""
            while size := int(self.rfile.readline().split(b";")[0], 16):
                body += self.rfile.read(size)
                self.rfile.readline()
            self.rfile.readline()
        else:
            body = self.rfile.read(int(self.headers.get("content-length", 0)))
        messages, _ = spaces.grpc_frames(body)
        server = cast(FakeSpacesd, self.server)
        path = self.path.strip("/")
        payloads = server.answer(path, messages[0] if messages else b"")
        if payloads is None:
            self.close_connection = True  # read the request, answer nothing
            return
        out = b"".join(map(spaces.grpc_frame, payloads))
        out += spaces.grpc_frame(b"grpc-status: 0\r\n", trailer=True)
        self.send_response(200)
        self.send_header("content-type", "application/grpc-web+proto")
        self.send_header("content-length", str(len(out)))
        self.end_headers()
        self.wfile.write(out)
        self.close_connection = path in server.close_after

    def log_message(self, format: str, *args: Any) -> None:
        pass


class FakeSpacesd(ThreadingHTTPServer):
    """Answers each RPC path with the payloads set in `answers` (one empty message
    otherwise), keeps the last request and a count per path, and answers
    reflection with the serialized FileDescriptorProtos in `files`. A path in
    `drop` has its next requests read and left unanswered, the connection closed;
    a path in `close_after` closes the connection after its answer."""

    def __init__(self, files: list[bytes] | None = None) -> None:
        super().__init__(("127.0.0.1", 0), _Handler)
        self.files = files or []
        self.lock = threading.Lock()
        self.answers: dict[str, list[bytes]] = {}
        self.received: dict[str, bytes] = {}
        self.calls: collections.Counter[str] = collections.Counter()
        self.drop: collections.Counter[str] = collections.Counter()
        self.close_after: set[str] = set()
        threading.Thread(target=self.serve_forever, daemon=True).start()

    @property
    def url(self) -> str:
        return f"http://127.0.0.1:{self.server_address[1]}"

    def answer(self, path: str, request: bytes) -> list[bytes] | None:
        with self.lock:
            self.received[path] = request
            self.calls[path] += 1
            if self.drop[path]:
                self.drop[path] -= 1
                return None
            if path == REFLECTION:
                found = {"file_descriptor_proto": self.files}
                return [
                    spaces.BOOTSTRAP.encode(
                        ".grpc.reflection.v1.ServerReflectionResponse",
                        {"file_descriptor_response": found},
                    )
                ]
            return self.answers.get(path, [b""])

    def close(self) -> None:
        self.shutdown()
        self.server_close()
