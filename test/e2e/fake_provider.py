"""A scripted fake model provider that serves both OpenAI streaming protocols.

A provider's script receives each decoded request and returns ``text(...)``,
``python(...)``, ``error(...)``, or a custom ``Reply``; ``Provider(catalog=...)``
also serves a models catalog. Every provider is a route on one shared local
server. The e2e harness uses it through ``harness``; run on its own it serves
one script for a private daemon (a manual check, a UI review)::

    python3 test/e2e/fake_provider.py script.py [--port N]

``script.py`` defines ``script(request)`` and may define ``catalog``. The base
URL printed is what the daemon's provider ``baseUrl`` takes.
"""

from __future__ import annotations

from collections.abc import Iterable
from dataclasses import dataclass, field
import argparse
import http.server
import importlib.util
import itertools
import json
import threading
import time

from provider_events import chat_events, responses_events


@dataclass
class Reply:
    """A scripted assistant response and optional transport behavior."""

    kind: str
    value: str = ""
    status: int = 200
    reasoning: str | None = None
    usage: dict | None = field(
        default_factory=lambda: {"input_tokens": 10, "output_tokens": 20}
    )
    delay: float = 0
    # hang sends the response headers and then nothing; silent sends nothing.
    hang: bool = False
    silent: bool = False
    tool_name: str = "python"
    timeout_ms: int | None = None
    tool_arguments: dict | None = None
    call_id: str | None = None
    events: Iterable[dict] | None = None


def text(
    value: str,
    *,
    reasoning: str | None = None,
    usage: dict | None = None,
    delay: float = 0,
    hang: bool = False,
) -> Reply:
    return Reply(
        "text",
        value,
        reasoning=reasoning,
        usage=usage or {"input_tokens": 10, "output_tokens": 20},
        delay=delay,
        hang=hang,
    )


def python(
    code: str,
    *,
    reasoning: str | None = None,
    tool_name: str = "python",
    timeout_ms: int | None = None,
) -> Reply:
    return Reply(
        "python",
        code,
        reasoning=reasoning,
        tool_name=tool_name,
        timeout_ms=timeout_ms,
    )


def error(status: int, body: str = "fixture error") -> Reply:
    return Reply("error", body, status=status)


# Guards the provider registry and the shared provider server.
_config_lock = threading.RLock()


_providers = {}
_provider_ids = itertools.count(1)
_server = None


def _provider_server(port: int = 0):
    global _server
    if _server is None:

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format, *args):
                pass

            def do_GET(self):
                if provider := self.provider():
                    provider._get(self)

            def do_POST(self):
                if provider := self.provider():
                    provider._post(self)

            def provider(self):
                with _config_lock:
                    provider = _providers.get(self.path.split("/", 3)[2])
                if provider is None:
                    self.send_error(404)
                return provider

        _server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
        _server.daemon_threads = True
        threading.Thread(target=_server.serve_forever, daemon=True).start()
    return _server


def title_input(request):
    """Recognize the title task envelope without matching its instruction prose."""
    if request.get("tools"):
        return None
    inputs = request.get("messages", request.get("input", []))
    for item in inputs:
        if item.get("role") != "user":
            continue
        content = item.get("content", "")
        if isinstance(content, list):
            content = "".join(part.get("text", "") for part in content)
        try:
            value = json.loads(content)
        except (ValueError, TypeError):
            continue
        if isinstance(value, dict) and value.get("task") == "session_title":
            if (
                set(value) != {"task", "message"}
                or not isinstance(value["message"], str)
                or request.get("tools")
            ):
                raise AssertionError("invalid title request")
            return value
    return None


class Provider:
    """Threaded fake provider that records requests and emits protocol SSE."""

    def __init__(self, script, *, chunk_size: int = 20, catalog=None, port: int = 0):
        self.catalog = catalog
        self.script = script
        self.chunk_size = chunk_size
        self.requests: list[dict] = []
        self.title_requests: list[dict] = []
        self.title_script = lambda request: error(
            400, "title generation not configured"
        )
        self._lock = threading.Lock()
        self._closed = threading.Event()
        self.route = str(next(_provider_ids))
        with _config_lock:
            _providers[self.route] = self
            self.server = _provider_server(port)
        self.url = f"http://127.0.0.1:{self.server.server_port}/t/{self.route}"

    def _get(owner, self):
        payload = json.dumps(owner.catalog).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(payload)

    def _post(owner, self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        record = {
            "path": self.path,
            "authorization": self.headers.get("Authorization"),
            "headers": {key.lower(): value for key, value in self.headers.items()},
            "model": request.get("model"),
            "request": request,
        }
        title = title_input(request)
        with owner._lock:
            recorded = owner.title_requests if title is not None else owner.requests
            recorded.append(record)
            index = len(recorded) - 1
        reply = (
            owner.title_script(request) if title is not None else owner.script(request)
        )
        if isinstance(reply, (list, tuple)):
            reply = reply[min(index, len(reply) - 1)]
        if reply.silent:
            owner._closed.wait(60)
            return
        if reply.kind == "error":
            payload = json.dumps({"error": {"message": reply.value}}).encode()
            self.send_response(reply.status)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            self.wfile.write(payload)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def emit(value):
            if reply.delay:
                time.sleep(reply.delay)
            self.wfile.write(("data: " + json.dumps(value) + "\n\n").encode())
            self.wfile.flush()

        try:
            if reply.hang:
                owner._closed.wait(60)
                return
            if reply.events is not None:
                for event in reply.events:
                    emit(event)
                self.wfile.write(b"data: [DONE]\n\n")
                self.wfile.flush()
                return
            call_id = reply.call_id or f"fixture-call-{index + 1}"
            arguments = json.dumps(
                reply.tool_arguments
                if reply.tool_arguments is not None
                else {
                    "code": reply.value,
                    "timeout_ms": reply.timeout_ms or 60000,
                }
            )
            events = (
                chat_events(reply, arguments, call_id, owner.chunk_size)
                if self.path.endswith("chat/completions")
                else responses_events(reply, arguments, call_id, owner.chunk_size)
            )
            for event in events:
                emit(event)
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass

    def close(self):
        # The runner releases routes after stopping this test's sessions.
        pass

    def release(self):
        self._closed.set()
        with _config_lock:
            _providers.pop(self.route, None)
        with self._lock:
            self.requests.clear()
            self.script = lambda _: text("fixture closed")


def close():
    """Stop the shared server and forget every provider."""
    global _server
    if _server is not None:
        _server.shutdown()
        _server.server_close()
        _server = None
    with _config_lock:
        _providers.clear()


def main():
    parser = argparse.ArgumentParser(
        description="Serve a scripted fake model provider."
    )
    parser.add_argument(
        "script", help="a Python file defining script(request) and, optionally, catalog"
    )
    parser.add_argument("--port", type=int, default=0)
    arguments = parser.parse_args()
    spec = importlib.util.spec_from_file_location("provider_script", arguments.script)
    assert spec and spec.loader
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    provider = Provider(
        module.script, catalog=getattr(module, "catalog", None), port=arguments.port
    )
    print(provider.url, flush=True)
    threading.Event().wait()


if __name__ == "__main__":
    main()
