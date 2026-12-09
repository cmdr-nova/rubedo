"""A local tunnel proxy for outbound-routing scenarios that never resolves names."""

import contextlib
import json
import select
import socket
import socketserver
import struct
import threading
import urllib.parse
from typing import Any, override


def patch_network(app: Any, values: dict[str, Any]) -> Any:
    """Saves fields of the declared `network` settings section; None clears one."""
    route = "/settings/extension_settings"
    with app.api(route) as response:
        response.read()
        etag = response.headers["ETag"]
    body = {"values": {"network": values}}
    with app.api(route, body, method="PATCH", headers={"If-Match": etag}) as response:
        return json.load(response)


def _read(sock: socket.socket, size: int) -> bytes:
    data = bytearray()
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise EOFError
        data.extend(chunk)
    return bytes(data)


class TunnelProxy:
    """A SOCKS5 or HTTP CONNECT proxy without auth that records each requested
    (host, port) and tunnels it to the loopback origin `targets` maps the host
    to. It refuses a host it has no target for, and every host while `reject`."""

    def __init__(
        self, protocol: str = "socks5", *, targets: dict[Any, Any] | None = None
    ) -> None:
        self.protocol = protocol
        self.targets: dict[Any, Any] = targets or {}
        self.reject = False
        self.requests: list[tuple[str | None, int | None]] = []
        self._condition = threading.Condition()
        self._closed = threading.Event()
        proxy = self

        class Handler(socketserver.BaseRequestHandler):
            @override
            def handle(self) -> None:
                self.request.settimeout(10)
                with contextlib.suppress(OSError, EOFError, ValueError):
                    proxy._handle(self.request)

        self._server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Handler)
        self._server.daemon_threads = True
        port = self._server.server_address[1]
        scheme = "socks5h" if protocol == "socks5" else "http"
        self.url = f"{scheme}://127.0.0.1:{port}"
        self._thread = threading.Thread(
            target=self._server.serve_forever, kwargs={"poll_interval": 0.05}
        )
        self._thread.start()

    def wait_for_requests(
        self, count: int, timeout: float = 10
    ) -> list[tuple[str | None, int | None]]:
        with self._condition:
            if not self._condition.wait_for(
                lambda: len(self.requests) >= count, timeout
            ):
                raise AssertionError(
                    f"proxy saw {len(self.requests)} of {count} tunnels"
                )
            return list(self.requests)

    def _socks(self, client: socket.socket) -> tuple[str, int]:
        version, count = _read(client, 2)
        if version != 5 or 0 not in _read(client, count):
            raise ValueError("not an unauthenticated SOCKS5 greeting")
        client.sendall(b"\x05\x00")
        version, command, _reserved, kind = _read(client, 4)
        if version != 5 or command != 1:
            raise ValueError("not SOCKS CONNECT")
        if kind == 3:
            host = _read(client, _read(client, 1)[0]).decode()
        else:
            family, size = (socket.AF_INET, 4) if kind == 1 else (socket.AF_INET6, 16)
            host = socket.inet_ntop(family, _read(client, size))
        return host, struct.unpack("!H", _read(client, 2))[0]

    def _connect(self, client: socket.socket) -> tuple[str | None, int | None]:
        head = bytearray()
        while not head.endswith(b"\r\n\r\n"):
            head.extend(_read(client, 1))
        method, authority, _version = head.decode("latin-1").split("\r\n")[0].split(" ")
        if method != "CONNECT":
            raise ValueError("not HTTP CONNECT")
        destination = urllib.parse.urlsplit("//" + authority)
        return destination.hostname, destination.port

    def _reply(self, client: socket.socket, success: bool) -> None:
        if self.protocol == "socks5":
            client.sendall(bytes([5, 0 if success else 5, 0, 1]) + bytes(6))
        else:
            status = "200 Connection Established" if success else "502 Bad Gateway"
            client.sendall(f"HTTP/1.1 {status}\r\n\r\n".encode())

    def _handle(self, client: socket.socket) -> None:
        host, port = (
            self._socks(client) if self.protocol == "socks5" else self._connect(client)
        )
        with self._condition:
            self.requests.append((host, port))
            self._condition.notify_all()
        target = self.targets.get(host)
        if self.reject or target is None:
            self._reply(client, False)
            return
        with socket.create_connection(target, timeout=10) as origin:
            self._reply(client, True)
            while not self._closed.is_set():
                readable, _, _ = select.select([client, origin], [], [], 0.1)
                for source in readable:
                    chunk = source.recv(65536)
                    if not chunk:
                        return
                    (origin if source is client else client).sendall(chunk)

    def close(self) -> None:
        self._closed.set()
        self._server.shutdown()
        self._server.server_close()
        self._thread.join()
