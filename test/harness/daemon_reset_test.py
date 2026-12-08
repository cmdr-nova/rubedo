"""Catches a daemon connection reset surfacing as ``ResponseNotReady``.

``_Response.close`` read headers that ``begin()`` never set, which replaced the
reset, so the ``OSError`` retry in the listener-restart test failed. That reset
only lands inside a restart window, so E2E reaches it rarely; this drives the
real connection against a socket that resets every request.
"""

import contextlib
import socket
import struct
import sys
import threading
from collections.abc import Generator
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "e2e"))
import harness  # noqa: E402


@contextlib.contextmanager
def reset_server() -> Generator[int]:
    """Yields the port of a listener that resets each connection."""
    with socket.socket() as server:
        server.bind(("127.0.0.1", 0))
        server.listen()

        def reset_each_request() -> None:
            while True:
                try:
                    peer, _ = server.accept()
                except OSError:
                    return
                peer.recv(4096)
                peer.setsockopt(
                    socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0)
                )
                peer.close()

        threading.Thread(target=reset_each_request, daemon=True).start()
        yield server.getsockname()[1]


def test_a_reset_before_the_status_line_is_raised_as_the_reset() -> None:
    with reset_server() as port:
        connection = harness._Connection(port, "token")
        try:
            connection.request("GET", "/server")
            with pytest.raises(ConnectionError):
                connection.getresponse()
        finally:
            connection.close()
