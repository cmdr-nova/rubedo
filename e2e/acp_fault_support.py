"""A daemon proxy for ACP stdio tests that lose individual HTTP responses."""

from __future__ import annotations

import http.client
import http.server
import json
import tempfile
import threading
from contextlib import closing
from pathlib import Path


class DaemonProxy:
    def __init__(self, daemon, *, capture_attachment=False):
        self._lock = threading.Lock()
        self._fault = None
        self.requests = []
        self.attachments = {}
        self.failed = 0
        self._home = tempfile.TemporaryDirectory(prefix="acp-proxy-")
        proxy = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                pass

            def forward(self):
                body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
                with proxy._lock:
                    proxy.requests.append((self.command, self.path))
                    if (
                        capture_attachment
                        and self.command == "PUT"
                        and (token := self.headers.get("Albedo-Attachment-Token"))
                    ):
                        proxy.attachments[self.path] = token
                    fault = proxy._fault
                    fail = False
                    if fault and (self.command, self.path) == tuple(fault[:2]):
                        if fault[2]:
                            fault[2] -= 1
                        else:
                            fail = True
                            proxy._fault = None
                            proxy.failed += 1
                if fail and fault is not None and not fault[3]:
                    self.send_error(503, "injected read failure")
                    return
                with closing(
                    http.client.HTTPConnection(
                        "127.0.0.1", daemon.connection["port"], timeout=20
                    )
                ) as upstream:
                    upstream.request(self.command, self.path, body, dict(self.headers))
                    response = upstream.getresponse()
                    if fail:
                        response.read()
                        self.send_response(200)
                        self.send_header("Content-Length", "1")
                        self.end_headers()
                        self.wfile.write(b"{")
                        return
                    self.send_response(response.status)
                    for key, value in response.getheaders():
                        if key.lower() not in ("transfer-encoding", "connection"):
                            self.send_header(key, value)
                    self.send_header("Connection", "close")
                    self.end_headers()
                    try:
                        while chunk := response.read1(65536):
                            self.wfile.write(chunk)
                            self.wfile.flush()
                    except (
                        BrokenPipeError,
                        ConnectionResetError,
                        http.client.IncompleteRead,
                    ):
                        pass

            do_GET = forward
            do_POST = forward
            do_PUT = forward
            do_PATCH = forward
            do_DELETE = forward

        self._server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._server.daemon_threads = True
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()
        connection = dict(daemon.connection, port=self._server.server_port)
        Path(self._home.name, "daemon.json").write_text(json.dumps(connection))
        self.env = dict(daemon.env, ALBEDO_HOME=self._home.name)

    def fail(self, method, path, *, skip=0, after_write=False):
        """Fail one matching response, optionally after forwarding its write."""
        with self._lock:
            self._fault = [method, path, skip, after_write]

    def close(self):
        self._server.shutdown()
        self._server.server_close()
        self._thread.join()
        self._home.cleanup()
