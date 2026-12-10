"""Per-service outbound routes, without urllib's process-wide proxy settings."""

import asyncio
import json
import socket
from collections.abc import Mapping
from typing import Literal, NamedTuple
lazy import ipaddress
lazy import urllib.parse


class ProxyError(OSError):
    pass


type Scheme = Literal["socks5", "socks5h", "http"]


class Route(NamedTuple):
    scheme: Scheme
    host: str
    port: int

    @classmethod
    def parse(cls, value: object) -> Route | None:
        """The route the daemon encoded: null for direct, else {"url": ...}."""
        if value is None:
            return None
        if not isinstance(value, Mapping):
            raise ValueError("invalid outbound proxy route")  # noqa: TRY004 -- callers catch ValueError for invalid route JSON.
        raw_url = value.get("url")
        if not isinstance(raw_url, str):
            raise ValueError("invalid outbound proxy route")  # noqa: TRY004 -- callers catch ValueError for invalid route JSON.
        try:
            url = urllib.parse.urlsplit(raw_url)
            host, port = url.hostname or "", url.port or 0
        except TypeError, KeyError, ValueError:
            raise ValueError("invalid outbound proxy route") from None
        match url.scheme:
            case "socks5" | "socks5h" | "http" as scheme if host and port:
                return cls(scheme, host, port)
        raise ValueError("invalid outbound proxy route")

    def json(self) -> str:
        host = f"[{self.host}]" if ":" in self.host else self.host
        return json.dumps({"url": f"{self.scheme}://{host}:{self.port}"})


def from_env(text: str | None) -> Route | None:
    return Route.parse(json.loads(text or "null"))


def _read(sock: socket.socket, size: int) -> bytes:
    data = b""
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise ProxyError("outbound proxy closed the connection")
        data += chunk
    return data


def _socks(sock: socket.socket, route: Route, host: str, port: int) -> None:
    sock.sendall(b"\x05\x01\x00")
    if _read(sock, 2) != b"\x05\x00":
        raise ProxyError("SOCKS5 proxy refused the connection")
    if route.scheme == "socks5":
        host = str(socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)[0][4][0])
    try:
        address = ipaddress.ip_address(host)
        target = bytes((1 if address.version == 4 else 4,)) + address.packed
    except ValueError:
        name = host.encode("idna")
        target = bytes((3, len(name))) + name
    sock.sendall(b"\x05\x01\x00" + target + port.to_bytes(2, "big"))
    reply = _read(sock, 4)
    if reply[:2] != b"\x05\x00":
        raise ProxyError("SOCKS5 proxy refused the destination")
    size = {1: 4, 4: 16}.get(reply[3]) or _read(sock, 1)[0]
    _read(sock, size + 2)


def _connect(sock: socket.socket, host: str, port: int) -> None:
    authority = f"[{host}]:{port}" if ":" in host else f"{host}:{port}"
    sock.sendall(f"CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n\r\n".encode())
    head = b""
    while not head.endswith(b"\r\n\r\n") and len(head) < 65536:
        head += _read(sock, 1)
    status = head.split(b" ", 2)
    if not head.startswith(b"HTTP/") or len(status) < 2 or status[1][:1] != b"2":
        raise ProxyError("HTTP proxy refused the CONNECT")


def open_socket(
    host: str, port: int, route: Route | None, timeout: float | None
) -> socket.socket:
    """A connected socket to host:port; socks5h and CONNECT leave DNS to the proxy."""
    if route is None:
        return socket.create_connection((host, port), timeout)
    sock = socket.create_connection((route.host, route.port), timeout)
    try:
        if route.scheme == "http":
            _connect(sock, host.encode("idna").decode(), port)
        else:
            _socks(sock, route, host, port)
    except ValueError:
        sock.close()
        raise ProxyError("invalid outbound destination") from None
    except BaseException:
        sock.close()
        raise
    return sock


async def open_connection(
    host: str,
    port: int,
    route: Route | None,
    *,
    tls: bool = False,
    timeout: float = 15,  # noqa: ASYNC109
    limit: int = 65536,
) -> tuple[asyncio.StreamReader, asyncio.StreamWriter]:
    async with asyncio.timeout(timeout):
        if route is None:
            return await asyncio.open_connection(
                host, port, ssl=tls or None, limit=limit
            )
        sock = await asyncio.to_thread(open_socket, host, port, route, timeout)
        sock.setblocking(False)  # noqa: FBT003
        return await asyncio.open_connection(
            sock=sock,
            ssl=tls or None,
            server_hostname=host if tls else None,
            limit=limit,
        )
