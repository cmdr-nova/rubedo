"""HTTP clients that use the selected outbound route."""

import http.client
import ssl
import urllib.request
from functools import partial
from typing import TypedDict, Unpack, override

from albedo_proxy import Route, open_socket

_DEFAULT_TIMEOUT = sentinel("_DEFAULT_TIMEOUT")


class _ConnectionOptions(TypedDict, total=False):
    timeout: float | None
    source_address: tuple[str, int] | None
    blocksize: int
    max_response_headers: int | None


class _TLSOptions(_ConnectionOptions, total=False):
    context: ssl.SSLContext | None


class HTTPConnection(http.client.HTTPConnection):
    def __init__(
        self,
        host: str,
        port: int | None = None,
        timeout: float | None | _DEFAULT_TIMEOUT = _DEFAULT_TIMEOUT,
        source_address: tuple[str, int] | None = None,
        blocksize: int = 8192,
        *,
        route: Route | None,
        max_response_headers: int | None = None,
    ) -> None:
        options: _ConnectionOptions = {
            "source_address": source_address,
            "blocksize": blocksize,
            "max_response_headers": max_response_headers,
        }
        if timeout is not _DEFAULT_TIMEOUT:
            options["timeout"] = timeout
        super().__init__(host, port, **options)
        self.route = route

    @override
    def connect(self) -> None:
        self.sock = open_socket(self.host, self.port, self.route, self.timeout)


class HTTPSConnection(HTTPConnection, http.client.HTTPSConnection):
    _context: ssl.SSLContext

    def __init__(
        self,
        host: str,
        port: int | None = None,
        *,
        route: Route | None,
        **options: Unpack[_TLSOptions],
    ) -> None:
        http.client.HTTPSConnection.__init__(self, host, port, **options)
        self.route = route

    @override
    def connect(self) -> None:
        super().connect()
        self.sock = self._context.wrap_socket(self.sock, server_hostname=self.host)


class _Handler(urllib.request.HTTPHandler, urllib.request.HTTPSHandler):
    def __init__(self, route: Route | None) -> None:
        super().__init__()
        self.route = route

    @override
    def http_open(self, req: urllib.request.Request) -> http.client.HTTPResponse:
        return self.do_open(partial(HTTPConnection, route=self.route), req)

    @override
    def https_open(self, req: urllib.request.Request) -> http.client.HTTPResponse:
        return self.do_open(partial(HTTPSConnection, route=self.route), req)


def http_request(
    url: str,
    *,
    data: bytes | None = None,
    headers: dict[str, str] | None = None,
    method: str | None = None,
) -> urllib.request.Request:
    """Build an HTTP/HTTPS Request after enforcing an http(s) scheme."""
    scheme, sep, rest = url.partition("://")
    lower = scheme.lower()
    if sep and lower == "https":
        return urllib.request.Request(
            "https://" + rest, data=data, headers=headers or {}, method=method
        )
    if sep and lower == "http":
        return urllib.request.Request(
            "http://" + rest, data=data, headers=headers or {}, method=method
        )
    raise ValueError(f"unsupported URL scheme: {url}")


def urlopen(
    request: urllib.request.Request, route: Route | None, timeout: float
) -> http.client.HTTPResponse:
    """Run `urlopen` through `route` with redirects, ignoring `*_proxy` variables."""
    opener = urllib.request.build_opener(
        urllib.request.ProxyHandler({}), _Handler(route)
    )
    return opener.open(request, timeout=timeout)
