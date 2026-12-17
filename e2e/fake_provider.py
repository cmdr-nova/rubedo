"""A scripted fake model provider for real-daemon tests.

A provider's script receives each decoded request and returns ``text(...)``,
``python(...)``, ``error(...)``, or a custom ``Reply``; ``Provider(catalog=...)``
also serves a models catalog. The path a request arrives on names its format,
as it does on a real server: ``/chat/completions``, ``/messages`` (Anthropic
Messages), ``/models/<id>:streamGenerateContent`` (Gemini), and OpenAI
Responses on any other path. A ``Reply`` is written in that format, so one
script serves every route an adapter picks. ``Reply(events=...)`` sends its
events as given, for anything a ``Reply`` cannot say: a second tool call, an
error or a cut inside the stream, a provider's own fields. Every provider is a
route on one shared local server. The e2e harness uses it through ``harness``;
run on its own it serves one script for a private daemon (a manual check, a UI
review)::

    python3 e2e/fake_provider.py script.py [--port N]

``script.py`` defines ``script(request)`` and may define ``catalog``. The base
URL printed is what the daemon's provider ``baseUrl`` takes. Antigravity Cloud
Code Assist envelopes are also supported. Bedrock binary streams and Mistral
thinking chunks are unsupported.
"""

import argparse
import http.server
import importlib.util
import itertools
import json
import re
import select
import threading
import time
from collections.abc import Callable, Iterable
from dataclasses import dataclass, field, replace
from typing import Any, Literal, Self, override

from scenario_support.provider_events import (
    chat_events,
    gemini_events,
    messages_events,
    responses_events,
)

# Gemini names the model in the path.
GEMINI_PATH = re.compile(r"/models/([^/:]+):streamGenerateContent$")
EVENTS = {
    "chat": chat_events,
    "responses": responses_events,
    "messages": messages_events,
    "gemini": gemini_events,
}
# What a reply reports when a script says nothing of usage: not a measurement
# of anything. `Provider(usage="proportional")` reports measured sizes instead.
FLAT_USAGE = {"input_tokens": 10, "output_tokens": 20}


class DefaultUsage(dict[str, int]):
    """Flat counts that a proportional provider may replace."""

    def __init__(self) -> None:
        super().__init__(FLAT_USAGE)


# A provider's tokenizer reads English and code at about this many bytes a
# token; the proportional usage uses it for both the request and the reply.
BYTES_PER_TOKEN = 3.5

# Chat Completions ends on this sentinel. Scripted Responses streams have
# always carried it too. Messages and Gemini streams have no sentinel, and
# Gemini's reducer reads every payload as a chunk.
DONE_FORMATS = {"chat", "responses"}


def gemini_model(path: str) -> str | None:
    """The model a Gemini path names, or None on any other path."""
    match = GEMINI_PATH.search(path.partition("?")[0])
    return match.group(1) if match else None


def wire_format(
    path: str,
) -> Literal["chat", "messages", "gemini", "responses"]:
    """The stream format of the endpoint a request reached."""
    route = path.partition("?")[0]
    if route.endswith("chat/completions"):
        return "chat"
    if route.endswith("/messages"):
        return "messages"
    if gemini_model(path):
        return "gemini"
    return "responses"


@dataclass
class Reply:
    """A scripted assistant response and optional transport behavior."""

    kind: str
    value: str = ""
    status: int = 200
    reasoning: str | None = None
    usage: dict[str, Any] | None = field(default_factory=DefaultUsage)
    delay: float = 0
    # hang sends the response headers and then nothing; silent sends nothing.
    hang: bool = False
    disconnected: threading.Event | None = None
    silent: bool = False
    tool_name: str = "python"
    timeout_ms: int | None = None
    tool_arguments: dict[str, Any] | None = None
    call_id: str | None = None
    events: Iterable[dict[str, Any]] | None = None
    error_body: dict[str, Any] | None = None


def text(
    value: str,
    *,
    reasoning: str | None = None,
    usage: dict[str, Any] | None = None,
    delay: float = 0,
    hang: bool = False,
) -> Reply:
    return Reply(
        "text",
        value,
        reasoning=reasoning,
        usage=DefaultUsage() if usage is None else usage,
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


def proportional_usage(request_bytes: int, reply: Reply) -> dict[str, int]:
    """The usage a provider would report for a request of `request_bytes` and
    the text, reasoning and tool arguments `reply` writes. A reply that sends
    its own events reports whatever they carry, so it is left as it is."""
    written = len(reply.value.encode()) + len((reply.reasoning or "").encode())
    if reply.tool_arguments is not None:
        written += len(json.dumps(reply.tool_arguments).encode())
    return {
        "input_tokens": max(1, round(request_bytes / BYTES_PER_TOKEN)),
        "output_tokens": max(1, round(written / BYTES_PER_TOKEN)),
    }


# Guards the provider registry and the shared provider server.
_config_lock = threading.RLock()


@dataclass
class _State:
    server: http.server.ThreadingHTTPServer | None = None


_providers: dict[str, Provider] = {}
_provider_ids = itertools.count(1)
_STATE = _State()


def _provider_server(port: int = 0) -> http.server.ThreadingHTTPServer:
    if _STATE.server is None:

        class Handler(http.server.BaseHTTPRequestHandler):
            @override
            def log_message(self, *args: Any, **kwargs: Any) -> None:
                pass

            def do_GET(self) -> None:
                if provider := self.provider():
                    provider._get(self)

            def do_POST(self) -> None:
                if provider := self.provider():
                    provider._post(self)

            def provider(self) -> Provider | None:
                with _config_lock:
                    provider = _providers.get(self.path.split("/", 3)[2])
                if provider is None:
                    self.send_error(404)
                return provider

        class Server(http.server.ThreadingHTTPServer):
            request_queue_size = 128

        server = Server(("127.0.0.1", port), Handler)
        server.daemon_threads = True
        threading.Thread(target=server.serve_forever, daemon=True).start()
        _STATE.server = server
    return _STATE.server


def count_path(path: str) -> bool:
    """Whether `path` asks a provider's count endpoint rather than a model."""
    return path.endswith(
        ("/responses/input_tokens", "/messages/count_tokens", ":countTokens")
    )


def title_input(request: dict[str, Any]) -> dict[str, Any] | None:
    """Recognize the title task envelope without matching its instruction prose."""
    if request.get("tools"):
        return None
    inputs = request.get("messages", request.get("input", request.get("contents", [])))
    for item in inputs:
        if item.get("role") != "user":
            continue
        content = item.get("content", item.get("parts", ""))
        if isinstance(content, list):
            content = "".join(part.get("text", "") for part in content)
        try:
            value = json.loads(content)
        except ValueError, TypeError:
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

    def __init__(
        self,
        script: Callable[..., Any],
        *,
        chunk_size: int = 20,
        catalog: Any = None,
        port: int = 0,
        count: Callable[..., Any] | None = None,
        usage: Literal["flat", "proportional"] = "flat",
    ) -> None:
        self.catalog = catalog
        self.script = script
        # "flat" leaves a reply that names no usage at 10 in / 20 out, whatever
        # it answers. "proportional" reports the sizes a provider would: input
        # from the request's bytes and output from the reply's. A reply that
        # names its own usage, or sends its own events, keeps what it says.
        self.usage = usage
        # Answers a count endpoint with the input tokens of the request it is
        # given; None leaves the count paths at 404, as a gateway answers.
        self.count = count
        self.counts: list[dict[str, Any]] = []
        self.chunk_size = chunk_size
        self.requests: list[dict[str, Any]] = []
        self.title_requests: list[dict[str, Any]] = []
        self.title_script: Callable[..., Any] = lambda request: error(
            400, "title generation not configured"
        )
        self._lock = threading.Lock()
        self._closed = threading.Event()
        self.route = str(next(_provider_ids))
        with _config_lock:
            _providers[self.route] = self
            self.server = _provider_server(port)
        self.url = f"http://127.0.0.1:{self.server.server_port}/t/{self.route}"

    def _count(
        self, handler: http.server.BaseHTTPRequestHandler, request: dict[str, Any]
    ) -> None:
        with self._lock:
            self.counts.append({"path": handler.path, "request": request})
        if self.count is None:
            handler.send_error(404)
            return
        tokens = self.count(request)
        field = (
            "totalTokens" if handler.path.endswith(":countTokens") else "input_tokens"
        )
        payload = json.dumps({field: tokens}).encode()
        handler.send_response(200)
        handler.send_header("Content-Type", "application/json")
        handler.end_headers()
        handler.wfile.write(payload)

    def _get(self, handler: http.server.BaseHTTPRequestHandler) -> None:
        payload = json.dumps(self.catalog).encode()
        handler.send_response(200)
        handler.send_header("Content-Type", "application/json")
        handler.end_headers()
        handler.wfile.write(payload)

    def _wait_for_disconnect(
        self, handler: http.server.BaseHTTPRequestHandler, reply: Reply
    ) -> None:
        if reply.disconnected is None:
            self._closed.wait(60)
            return
        if select.select([handler.connection], [], [], 15)[0]:
            try:
                if handler.connection.recv(1) == b"":
                    reply.disconnected.set()
            except ConnectionResetError:
                reply.disconnected.set()

    def _stream_reply(
        self,
        handler: http.server.BaseHTTPRequestHandler,
        wire: str,
        index: int,
        reply: Reply,
    ) -> None:
        handler.send_response(200)
        handler.send_header("Content-Type", "text/event-stream")
        handler.end_headers()
        try:
            if reply.hang:
                self._wait_for_disconnect(handler, reply)
                return
            events = reply.events
            if events is None:
                call_id = reply.call_id or f"fixture-call-{index + 1}"
                arguments = json.dumps(
                    reply.tool_arguments
                    if reply.tool_arguments is not None
                    else {
                        "code": reply.value,
                        "timeout_ms": reply.timeout_ms or 60000,
                    }
                )
                events = EVENTS[wire](reply, arguments, call_id, self.chunk_size)
            for event in events:
                if reply.delay:
                    time.sleep(reply.delay)  # noqa: AL030 -- fake provider SSE delay
                # Anthropic names each event, and repeats the name as its type.
                named = wire == "messages" and "type" in event
                name = f"event: {event['type']}\n" if named else ""
                handler.wfile.write(
                    (name + "data: " + json.dumps(event) + "\n\n").encode()
                )
                handler.wfile.flush()
            if wire in DONE_FORMATS:
                handler.wfile.write(b"data: [DONE]\n\n")
                handler.wfile.flush()
        except BrokenPipeError, ConnectionResetError:
            pass

    def _post(self, handler: http.server.BaseHTTPRequestHandler) -> None:
        raw = handler.rfile.read(int(handler.headers["Content-Length"]))
        request = json.loads(raw)
        if count_path(handler.path):
            self._count(handler, request)
            return
        wire = wire_format(handler.path)
        record = {
            "path": handler.path,
            "authorization": handler.headers.get("Authorization"),
            "headers": {key.lower(): value for key, value in handler.headers.items()},
            "model": gemini_model(handler.path) or request.get("model"),
            "request": request,
        }
        title = title_input(request)
        with self._lock:
            recorded = self.title_requests if title is not None else self.requests
            recorded.append(record)
            index = len(recorded) - 1
        reply = (
            self.title_script(request) if title is not None else self.script(request)
        )
        if isinstance(reply, (list, tuple)):
            reply = reply[min(index, len(reply) - 1)]
        if self.usage == "proportional" and isinstance(reply.usage, DefaultUsage):
            reply = replace(reply, usage=proportional_usage(len(raw), reply))
        if reply.silent:
            self._closed.wait(60)
            return
        if reply.kind == "error":
            payload = json.dumps(
                reply.error_body
                if reply.error_body is not None
                else {"error": {"message": reply.value}}
            ).encode()
            handler.send_response(reply.status)
            handler.send_header("Content-Type", "application/json")
            handler.end_headers()
            handler.wfile.write(payload)
            return
        self._stream_reply(handler, wire, index, reply)

    def __enter__(self) -> Self:
        return self

    def __exit__(self, *_exc: object) -> None:
        self.release()

    def release(self) -> None:
        """Forget the route; a late request gets the closed reply."""
        self._closed.set()
        with _config_lock:
            _providers.pop(self.route, None)
        with self._lock:
            self.requests.clear()
            self.script = lambda _: text("fixture closed")


def close() -> None:
    """Stop the shared server and forget every provider."""
    if _STATE.server is not None:
        _STATE.server.shutdown()
        _STATE.server.server_close()
        _STATE.server = None
    with _config_lock:
        _providers.clear()


def main() -> None:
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
