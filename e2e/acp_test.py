"""ACP over real stdio pipes and daemon admission, execution, and history.

Session tests use private daemons because ACP selects the global default provider.
"""

import base64
import http.server
import json
import os
import signal
import sys
import threading
import time
import unittest
import urllib.error
from collections.abc import Mapping, Sequence
from pathlib import Path
from types import MappingProxyType
from typing import Any
from urllib.parse import quote

from _imagegen_support import png
from acp_fault_support import DaemonProxy
from acp_support import AcpClient, Exchange, answered
from fake_mcp_http_server import Server as HttpMcpServer
from harness import (
    Albedo,
    Provider,
    Reply,
    alive,
    current_daemon,
    exclusive,
    exclusive_class,
    latest_user,
    mcp_call,
    mcp_operations,
    operation_id,
    python,
    release_fifo,
    stored_with,
    text,
    wait_until,
)
from provider_events import responses_events

PROTOCOL = 1
# The literal env value an editor supplies for the overlay server. It must reach
# the server and never reach a file under ALBEDO_HOME or the daemon log.
SECRET = "acp-secret-value"
SERVER = Path(__file__).with_name("fake_mcp_server.py")


def tool_names(request: dict[str, Any]) -> list[str | None]:
    return [
        tool.get("name") or tool.get("function", {}).get("name")
        for tool in request.get("tools", [])
    ]


def overlay_operation(request: dict[str, Any]) -> str:
    """The overlay server's first operation in the request's MCP context."""
    return next(name for name in mcp_operations(request) if name.startswith("overlay/"))


def user_messages(request: dict[str, Any]) -> str:
    """The user turns of a request as JSON, so a check can find each block's fields."""
    items = request.get("messages", request.get("input", []))
    return json.dumps([item for item in items if item.get("role") == "user"])


def chunks(updates: list[dict[str, Any]], kind: str) -> list[dict[str, Any]]:
    return [update for update in updates if update["sessionUpdate"] == kind]


def turn_updates(updates: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Exclude session snapshots that can arrive independently of turn output."""
    return [
        update
        for update in updates
        if update["sessionUpdate"]
        not in ("available_commands_update", "session_info_update", "plan")
    ]


def chunk_text(updates: list[dict[str, Any]], kind: str) -> str:
    return "".join(update["content"]["text"] for update in chunks(updates, kind))


def text_block(value: str) -> dict[str, str]:
    return {"type": "text", "text": value}


def link_block(uri: str, name: str) -> dict[str, str]:
    return {"type": "resource_link", "uri": uri, "name": name}


def position(client: AcpClient, message: dict[str, Any]) -> int:
    """Where a message object sits in the adapter's stdout, by identity."""
    return next(
        index for index, item in enumerate(client.messages()) if item is message
    )


def gate_code(started: Path, gate: Path) -> str:
    """A python cell that announces it started, then blocks until the gate is
    released."""
    return (
        "import pathlib\n"
        f"pathlib.Path({str(started)!r}).touch()\n"
        f"open({str(gate)!r}, 'rb').read(1)\n"
    )


def chat_event(delta: dict[str, Any], finish: str | None = None) -> dict[str, Any]:
    return {
        "id": "fixture",
        "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
    }


def tool_call(index: int, call_id: str, code: str) -> dict[str, Any]:
    return {
        "index": index,
        "id": call_id,
        "type": "function",
        "function": {
            "name": "python",
            "arguments": json.dumps({"code": code, "timeout_ms": 60000}),
        },
    }


def two_tool_calls(first: str, second: str) -> Reply:
    """One assistant message that makes two python tool calls at once."""
    events = [
        chat_event({"tool_calls": [tool_call(0, "call-a", first)]}),
        chat_event({"tool_calls": [tool_call(1, "call-b", second)]}),
        chat_event({}, "tool_calls"),
    ]
    return Reply("text", "", events=events)


def text_then_tool(value: str, code: str) -> Reply:
    """One assistant message that says ``value`` and then makes a python tool call."""
    events = [
        chat_event({"content": value}),
        chat_event({"tool_calls": [tool_call(0, "call-a", code)]}),
        chat_event({}, "tool_calls"),
    ]
    return Reply("text", "", events=events)


def prompt_message(request_id: Any, session: str, value: str) -> dict[str, Any]:
    return {
        "jsonrpc": "2.0",
        "id": request_id,
        "method": "session/prompt",
        "params": {"sessionId": session, "prompt": [text_block(value)]},
    }


def cancel_message(session: str) -> dict[str, Any]:
    return {
        "jsonrpc": "2.0",
        "method": "session/cancel",
        "params": {"sessionId": session},
    }


def wait_until_file(path: Path, timeout: float) -> str:
    """Read a file once it exists, for a server that writes it as it starts."""
    return wait_until(
        lambda: path.exists() and path.stat().st_size and path.read_text(),
        timeout,
        f"{path} was not written",
    )


def overlay_server(root: Path) -> Path:
    """An absolute executable that records its cwd and env, then runs the fake MCP
    server."""
    record = root / "overlay-record.json"
    script = root / "overlay-server"
    script.write_text(
        f"#!{sys.executable}\n"
        "import json, os, sys\n"
        "with open(%r, 'w') as file:\n"
        "    json.dump({'cwd': os.getcwd(), 'secret': os.environ.get('FAKE_SECRET'),\n"
        "               'ambient': os.environ.get('ALBEDO_MCP_AMBIENT')}, file)\n"
        "os.execv(sys.executable, [sys.executable, %r])\n" % (str(record), str(SERVER))
    )
    script.chmod(0o755)
    return script


class AcpCase(unittest.TestCase):
    """Shared helpers: an adapter per test, and the JSON-RPC results it returns."""

    def setUp(self) -> None:
        self.daemon = current_daemon()

    def connect(self, env: dict[str, str] | None = None) -> AcpClient:
        client = AcpClient(self.daemon.env if env is None else env)
        self.addCleanup(client.kill)
        return client

    def initialize(self, client: AcpClient) -> dict[str, Any]:
        return self.result(
            client.request(
                "initialize", {"protocolVersion": PROTOCOL, "clientCapabilities": {}}
            )
        )

    def result(self, exchange: Exchange) -> dict[str, Any]:
        self.assertNotIn("error", exchange.response, exchange.response)
        return exchange.response["result"]

    def assertError(
        self,
        exchange: Exchange,
        code: int,
        reason: str | None = None,
        *,
        codes: Sequence[int] | None = None,
    ) -> dict[str, Any]:
        response = exchange.response
        self.assertNotIn("result", response, response)
        self.assertIn(response["error"]["code"], codes or (code,), response)
        if reason is not None:
            self.assertEqual(
                response["error"].get("data", {}).get("reason"), reason, response
            )
        return response["error"]


class AcpSessionCase(AcpCase):
    """A daemon of its own, a scripted model, and a workspace for one scenario."""

    albedo_options: Mapping[str, Any] = MappingProxyType({})

    def setUp(self) -> None:
        super().setUp()
        self.script = lambda request: text("ok")
        self.provider = Provider(lambda request: self.script(request))
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, **self.albedo_options)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.workspace = self.app.workspace

    def new_session(
        self,
        client: AcpClient,
        *,
        servers: Sequence[dict[str, Any]] = (),
        cwd: Path | str | None = None,
    ) -> str:
        result = self.result(
            client.request(
                "session/new",
                {"cwd": str(cwd or self.workspace), "mcpServers": list(servers)},
            )
        )
        return result["sessionId"]

    def send_prompt(
        self, client: AcpClient, session: str, *blocks: dict[str, Any]
    ) -> Any:
        return client.send(
            "session/prompt", {"sessionId": session, "prompt": list(blocks)}
        )

    def prompt(
        self, client: AcpClient, session: str, *blocks: dict[str, Any]
    ) -> Exchange:
        return client.response(self.send_prompt(client, session, *blocks), timeout=60)

    def stop_reason(self, exchange: Exchange) -> str:
        return self.result(exchange)["stopReason"]

    def snapshot(self, session: str) -> dict[str, Any]:
        with self.app.api(f"/sessions/{session}?tail=0") as response:
            return json.load(response)

    def acp_state(self, session: str) -> dict[str, Any]:
        return self.snapshot(session)["acp"]

    def session_ids(self) -> set[str]:
        with self.app.api("/sessions?scope=all") as response:
            return {item["id"] for item in json.load(response)["items"]}

    def history_json(self, session: str) -> str:
        return json.dumps(self.app.history(session))

    def wait_requests(self, count: int) -> None:
        wait_until(
            lambda: len(self.provider.requests) >= count,
            30,
            f"model request {count}",
        )

    def wait_detached(self, session: str, timeout: float = 15) -> dict[str, Any]:
        return self.wait_for_state(session, "detached", timeout)

    def wait_for_state(
        self, session: str, attachment: str, timeout: float
    ) -> dict[str, Any]:
        deadline = time.monotonic() + timeout
        state = None
        while time.monotonic() < deadline:
            state = self.acp_state(session)
            if state["attachment"] == attachment:
                return state
            time.sleep(0.1)
        self.fail(f"attachment is {state}, expected {attachment}")

    def hang_then(self, final: str) -> None:
        """The first model request never answers; later ones answer ``final``."""
        self.script = lambda request: (
            text("stalled", hang=True)
            if len(self.provider.requests) == 1
            else text(final)
        )

    def gate_turn(self, final: str, name: str = "gate") -> tuple[Path, Path]:
        """A turn whose python tool blocks until the test releases the gate."""
        gate = self.workspace / name
        started = self.workspace / (name + "-started")
        os.mkfifo(gate)
        code = gate_code(started, gate)
        self.script = lambda request: (
            python(code) if not answered(request) else text(final)
        )
        return gate, started

    def release(self, gate: Path) -> None:
        wait_until(lambda: release_fifo(gate), 30, "the gated tool to start")

    def interrupt(self, session: str) -> None:
        """Stop the session's running turn from outside the adapter, as another client
        would."""
        captured = self.snapshot(session)
        self.app.api(
            f"/sessions/{session}/interrupt",
            {
                "run_id": captured["status"]["run_id"],
                "through_input_order": captured["input_order"],
            },
        ).close()

    def overlay(self, client: AcpClient) -> tuple[str, Path]:
        closed = self.app.root / "overlay-closed"
        script = overlay_server(self.app.root)
        servers = [
            {
                "name": "overlay",
                "command": str(script),
                "args": [],
                "env": [
                    {"name": "FAKE_SECRET", "value": SECRET},
                    {"name": "FAKE_MCP_CLOSED", "value": str(closed)},
                    {
                        "name": "FAKE_MCP_PIDFILE",
                        "value": str(self.app.root / "overlay-pid"),
                    },
                ],
            }
        ]
        session = self.new_session(client, servers=servers)
        self.overlay_servers = servers
        return session, self.app.root / "overlay-record.json"

    def call_overlay_tool(self) -> None:
        self.script = lambda request: (
            mcp_call(overlay_operation(request), message="fail")
            if not answered(request)
            else text("done")
        )

    def start_gated_prompt(
        self, client: AcpClient, session: str, final: str, name: str = "gate"
    ) -> tuple[Path, Any]:
        gate, started = self.gate_turn(final, name)
        prompt_id = self.send_prompt(client, session, text_block("work"))
        wait_until(started.exists, 30, "the tool to start")
        client.wait_for(
            lambda: any(
                update["sessionUpdate"] == "tool_call"
                for update in client.updates(session)
            ),
            30,
            "the tool call update",
        )
        return gate, prompt_id


@exclusive_class
class AcpCreationTests(AcpSessionCase):
    """Validation of session/new: nothing is created when the request is refused."""

    def test_mixed_editor_servers_survive_reopen(self) -> None:
        configured = {
            "transport": "stdio",
            "command": sys.executable,
            "arguments": [str(SERVER)],
        }
        for group, patch in (
            ("mcp", {"definitions": {"shared": configured}}),
            ("extensions", {"defaults": {"mcp": True}}),
        ):
            route = f"/settings/{group}"
            with self.app.api(route) as response:
                etag = response.headers["ETag"]
            self.app.api(
                route, patch, method="PATCH", headers={"If-Match": etag}
            ).close()
        remote = HttpMcpServer(get=False).start()
        self.addCleanup(remote.stop)
        canary = "acp-http-literal-credential"
        query = "acp-http-private-query"
        headers = [
            {"name": "Authorization", "value": "Bearer " + canary},
            {"name": "X-Fake-Literal", "value": "${ALBEDO_MCP_TOKEN}"},
        ]
        servers = [
            {
                "type": "http",
                "name": "remote",
                "url": remote.url + "?token=" + query,
                "headers": headers,
            },
            {
                "type": "http",
                "name": "shared",
                "url": "invalid-shadowed-url",
                "headers": [],
            },
            {
                "type": "sse",
                "name": "legacy",
                "url": remote.url,
                "headers": [],
            },
            {
                "name": "editor",
                "command": sys.executable,
                "args": [str(SERVER)],
                "env": [],
            },
        ]
        client = self.connect()
        self.initialize(client)
        session = self.new_session(client, servers=servers)

        def call(editor: AcpClient, token: str, *, expired: bool = False) -> None:
            first_request = len(self.provider.requests) + 1
            self.script = lambda request: (
                mcp_call("remote/echo", message="hello")
                if len(self.provider.requests) == first_request
                else text("done")
            )
            first = len(remote.seen)
            self.assertEqual(
                self.stop_reason(self.prompt(editor, session, text_block("hello"))),
                "end_turn",
            )
            calls = [
                request
                for request in remote.seen[first:]
                if (request["message"] or {}).get("method") == "tools/call"
            ]
            self.assertEqual(len(calls), 1)
            self.assertEqual(calls[0]["authorization"], "Bearer " + token)
            self.assertEqual(calls[0]["literal"], "${ALBEDO_MCP_TOKEN}")
            self.assertEqual(calls[0]["path"], "/mcp?token=" + query)
            if expired:
                self.assertIn(
                    "MCP request failed",
                    json.dumps(self.provider.requests[-1]["request"]),
                )

        def resume(editor: AcpClient, method: str) -> None:
            self.result(
                editor.request(
                    method,
                    {
                        "cwd": str(self.workspace),
                        "sessionId": session,
                        "mcpServers": servers,
                    },
                )
            )

        def initializations() -> int:
            return sum(
                (request["message"] or {}).get("method") == "initialize"
                for request in remote.seen
            )

        call(client, canary)
        operations = mcp_operations(self.provider.requests[0]["request"])
        self.assertIn("shared/echo", operations)
        self.assertIn("editor/echo", operations)
        self.assertIn("remote/echo", operations)
        self.assertNotIn("legacy/echo", operations)

        opened = initializations()
        client.close()
        self.wait_detached(session)
        reopened = self.connect()
        self.initialize(reopened)
        headers.reverse()
        headers[1]["name"] = "authorization"
        resume(reopened, "session/load")
        self.assertEqual(initializations(), opened)
        call(reopened, canary)

        rotated = "acp-http-rotated-credential"
        headers[1]["value"] = "Bearer " + rotated
        resume(reopened, "session/resume")
        self.assertGreater(initializations(), opened)
        call(reopened, rotated)
        opened = initializations()
        remote.expire_next_call.set()
        call(reopened, rotated, expired=True)
        call(reopened, rotated)
        self.assertGreater(initializations(), opened)
        self.app.idle(session)
        self.assertIn("unsupported sse transport", client.stderr())
        self.assertTrue(
            any(
                request["verb"] == "DELETE"
                and request["authorization"] == "Bearer " + canary
                for request in remote.seen
            )
        )
        for private in (canary, rotated, query):
            self.assertEqual(stored_with(self.app.home, private), [])
            self.assertNotIn(private, client.stderr() + reopened.stderr())
            self.assertNotIn(private, json.dumps(self.provider.requests))


@exclusive_class
class AcpTurnTests(AcpSessionCase):
    """J1: the updates of mixed turns, live and as session/load replays them."""

    def setUp(self) -> None:
        def prepare(app: Albedo) -> None:
            app.provider.catalog = {
                "data": [{"id": "fixture-model"}, {"id": "other-model"}]
            }
            app.providers = {
                name: {
                    "extension": "openai",
                    "baseUrl": app.provider.url,
                    "apiKey": "fixture-key",
                    "model": "fixture-model",
                    "protocol": "chat_completions",
                }
                for name in ("first", "second")
            }

        self.albedo_options = {"prepare": prepare}
        super().setUp()

    def scripted(self, *replies: Reply) -> int:
        """The next turn's model requests answer ``replies`` in order, the last
        repeating."""
        start = len(self.provider.requests)
        self.script = lambda request: replies[
            min(len(self.provider.requests) - start, len(replies)) - 1
        ]
        return start

    def turn(
        self, client: AcpClient, session: str, *blocks: dict[str, Any]
    ) -> tuple[Exchange, list[dict[str, Any]], list[dict[str, Any]]]:
        """Run one prompt; return its new updates and its final tool updates."""
        before = len(client.updates(session))
        response = self.prompt(client, session, *blocks)
        self.assertEqual(self.stop_reason(response), "end_turn")
        new = client.updates(session)[before:]
        finals = [
            update
            for update in new
            if update["sessionUpdate"] == "tool_call_update"
            and update["status"] in ("completed", "failed")
        ]
        return response, new, finals

    def test_mixed_turns_stream_in_order_and_load_replays_them(self) -> None:
        (self.workspace / "notes.txt").write_text("disk text\n")
        (self.workspace / "binary").write_bytes(bytes([0, 255]))
        linked = self.workspace / "with space" / "a+b 100%20.txt"
        linked.parent.mkdir()
        linked.write_text("notes")
        link_uri = "file://" + quote(str(linked), safe="/+")
        hits = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                hits.append(self.path)
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"fetched")

            def log_message(self, *args: Any, **kwargs: Any) -> None:
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        remote_uri = f"http://127.0.0.1:{server.server_port}/fetch-me"

        marker = "ACP_SKILL_INSTRUCTIONS"
        skill = self.workspace / ".agents" / "skills" / "compact" / "SKILL.md"
        skill.parent.mkdir(parents=True)
        skill.write_text(f"---\nname: compact\ndescription: example\n---\n{marker}\n")

        # An editor that advertises fs callbacks gets no fs/* requests: the
        # file tools use the disk like any other session.
        client = self.connect()
        self.result(
            client.request(
                "initialize",
                {
                    "protocolVersion": PROTOCOL,
                    "clientCapabilities": {
                        "fs": {"readTextFile": True, "writeTextFile": True}
                    },
                },
            )
        )
        session = self.new_session(client)

        # Turn 1: every block kind; two concurrent tool calls; thinking and text.
        image = base64.b64encode(png(3, 2)).decode()
        blob = base64.b64encode(b"\x00\xffresource").decode()
        image_uri = "file:///no-such-acp-image.png"
        text_uri = "file:///no-such-acp-context.txt"
        blob_uri = "file:///no-such-acp-context.bin"
        start = self.scripted(
            two_tool_calls(
                "print(files.read('notes.txt'))",
                "files.write('created.txt', 'one\\n')",
            ),
            text("both", reasoning="weighing options"),
        )
        response, updates, live = self.turn(
            client,
            session,
            text_block("review"),
            {"type": "image", "mimeType": "image/png", "data": image, "uri": image_uri},
            {
                "type": "resource",
                "resource": {
                    "uri": text_uri,
                    "mimeType": "text/plain",
                    "text": "embedded-only text",
                    "_meta": {"editor": "value"},
                },
            },
            {
                "type": "resource",
                "resource": {
                    "uri": blob_uri,
                    "mimeType": "application/octet-stream",
                    "blob": blob,
                },
            },
            {**link_block(link_uri, linked.name), "description": "editor notes"},
            link_block(remote_uri, "fetch-me"),
            text_block("trailing question"),
        )
        # Nothing of the turn arrives after its response; the adapter writes in
        # order, so this answer comes after any late update.
        after = position(client, response.response) + 1
        self.result(client.request("session/list", {"cwd": str(self.workspace)}))
        late = [
            message["params"]["update"]
            for message in client.messages()[after:]
            if message.get("method") == "session/update"
        ]
        self.assertEqual(turn_updates(late), [])

        request = self.provider.requests[start]["request"]
        user = next(
            message for message in request["messages"] if message["role"] == "user"
        )
        self.assertIn(
            {
                "type": "image_url",
                "image_url": {"url": "data:image/png;base64," + image},
            },
            user["content"],
        )
        sent = user_messages(request)
        for value in (
            "review",
            text_uri,
            "embedded-only text",
            blob_uri,
            blob,
            str(linked),
            link_uri,
            "editor notes",
            remote_uri,
            "trailing question",
        ):
            self.assertIn(value, sent)
        self.assertLess(sent.index("embedded-only text"), sent.index(blob))
        self.assertLess(sent.index(blob), sent.index("trailing question"))
        self.assertEqual(hits, [])

        self.assertEqual(chunk_text(updates, "agent_thought_chunk"), "weighing options")
        self.assertEqual(chunk_text(updates, "agent_message_chunk"), "both")
        calls = [
            update
            for update in updates
            if update["sessionUpdate"] in ("tool_call", "tool_call_update")
        ]
        announced = [
            update["toolCallId"]
            for update in calls
            if update["sessionUpdate"] == "tool_call"
        ]
        self.assertEqual(len(set(announced)), 2)
        self.assertEqual(len(announced), 2)
        for call in set(announced):
            mine = [update for update in calls if update["toolCallId"] == call]
            self.assertEqual(mine[0]["sessionUpdate"], "tool_call")
            self.assertEqual(mine[0]["name"], "python")
        self.assertEqual({update["toolCallId"] for update in live}, set(announced))
        self.assertEqual({update["status"] for update in live}, {"completed"})
        self.assertIn("disk text", json.dumps(live))
        self.assertEqual((self.workspace / "created.txt").read_text(), "one\n")
        self.assertEqual(client.requests_from_adapter(), [])

        # Turn 2: the same text before and after a tool call is two messages.
        self.scripted(
            text_then_tool("same", "files.edit('created.txt', 'one', 'two')"),
            text("same"),
        )
        _, updates, finals = self.turn(client, session, text_block("twice"))
        live += finals
        self.assertEqual(chunk_text(updates, "agent_message_chunk"), "samesame")
        message_ids = {
            update["messageId"] for update in chunks(updates, "agent_message_chunk")
        }
        self.assertGreaterEqual(len(message_ids), 2)
        diffs = [
            (part["path"], part["oldText"], part["newText"])
            for update in live
            for part in update["content"]
            if part["type"] == "diff"
        ]
        created = str(self.workspace / "created.txt")
        self.assertIn((created, None, "one\n"), diffs)
        self.assertIn((created, "one\n", "two\n"), diffs)

        # Turns 3 to 5: a tool-only turn whose output is truncated, a write to a
        # binary file (no diff), and a failed tool whose result is a reference.
        programs = [
            "print(" + repr("x" * (300 * 1024)) + ")",
            "files.write('binary', 'text')",
            "raise ValueError('tool-failure' + 'x' * (300 * 1024))",
        ]
        for code in programs:
            self.scripted(python(code), text(""))
            _, updates, finals = self.turn(client, session, text_block("run"))
            self.assertEqual(len(finals), 1, updates)
            live += finals
            for update in updates:
                self.assertLessEqual(
                    len(json.dumps(update, separators=(",", ":")).encode()),
                    256 * 1024,
                )
        truncated, binary, failed = live[-3:]
        self.assertIn(
            "[albedo: tool output truncated to fit 256 KiB]", json.dumps(truncated)
        )
        self.assertFalse(any(part["type"] == "diff" for part in binary["content"]))
        self.assertTrue(
            any(
                Path(location["path"]).name == "binary"
                for location in binary["locations"]
            )
        )
        self.assertEqual(failed["status"], "failed")
        self.assertIn("tool-failure", json.dumps(failed))
        failure = next(
            row
            for row in self.app.history(session)["items"]
            if row["kind"] == "tool_result" and row["tool"]["status"] == "failed"
        )
        self.assertTrue(
            any(
                part["kind"] == "reference" and part["reference"]["field"] == "result"
                for part in failure["content"]
            ),
            failure,
        )

        # Live comes from actor events and replay from durable history: they
        # must agree. User blocks replay their URIs, never their payloads.
        client.close()
        self.wait_detached(session)
        replay = self.connect()
        self.initialize(replay)
        self.result(
            replay.request(
                "session/load",
                {"sessionId": session, "cwd": str(self.workspace), "mcpServers": []},
            )
        )
        loaded = [
            update
            for update in replay.updates(session)
            if update["sessionUpdate"] == "tool_call_update"
            and update["status"] in ("completed", "failed")
        ]
        self.assertEqual(loaded, live)
        replayed = chunk_text(replay.updates(session), "user_message_chunk")
        for value in ("review", image_uri, text_uri, blob_uri, "trailing question"):
            self.assertIn(value, replayed)
        for payload in (image, "embedded-only text", blob):
            self.assertNotIn(payload, replayed)
        self.scripted(text("noted"))
        self.turn(replay, session, text_block("follow up"))
        follow_up = user_messages(self.provider.requests[-1]["request"])
        for payload in (image, "embedded-only text", blob):
            self.assertIn(payload, follow_up)

        # A load during a running turn replays history through its prompt,
        # then observes the rest of the turn live; a successor prompt sent
        # meanwhile waits for it.
        gate = self.workspace / "load-gate"
        started = self.workspace / "load-gate-started"
        os.mkfifo(gate)
        code = gate_code(started, gate)
        self.script = lambda request: (
            python(code)
            if request["messages"][-1].get("role") == "user"
            and latest_user(request) == "work"
            else text("after-load")
        )
        self.send_prompt(replay, session, text_block("work"))
        wait_until(started.exists, 30, "the gated tool to start")
        replay.close()
        self.wait_detached(session)
        loader = self.connect()
        self.initialize(loader)
        self.result(
            loader.request(
                "session/load",
                {"sessionId": session, "cwd": str(self.workspace), "mcpServers": []},
            )
        )
        self.assertTrue(
            chunk_text(loader.updates(session), "user_message_chunk").endswith(
                "follow upwork"
            )
        )
        replayed_text = chunk_text(loader.updates(session), "agent_message_chunk")
        successor = self.send_prompt(loader, session, text_block("after load"))
        self.release(gate)
        self.assertEqual(self.stop_reason(loader.response(successor)), "end_turn")
        self.assertEqual(
            chunk_text(loader.updates(session), "agent_message_chunk"),
            replayed_text + "after-load" * 2,
        )

        # The editor's model choice is the session's alone and survives
        # reattachment; an unknown choice is refused.
        selection = {
            "sessionId": session,
            "configId": "model",
            "value": "second/other-model",
        }
        self.assertError(
            loader.request(
                "session/set_config_option", {**selection, "value": "missing/model"}
            ),
            -32602,
        )
        changed = self.result(loader.request("session/set_config_option", selection))
        self.assertEqual(
            changed["configOptions"][0]["currentValue"], selection["value"]
        )
        self.scripted(text("switched"))
        self.turn(loader, session, text_block("use the selected model"))
        self.assertEqual(self.provider.requests[-1]["model"], "other-model")
        self.assertEqual(self.snapshot(session)["provider_profile"], "second")
        untouched = self.new_session(loader)
        self.assertEqual(self.snapshot(untouched)["model"], "fixture-model")
        for method in ("session/resume", "session/load"):
            reattached = self.result(
                loader.request(
                    method,
                    {
                        "sessionId": session,
                        "cwd": str(self.workspace),
                        "mcpServers": [],
                    },
                )
            )
            self.assertEqual(
                reattached["configOptions"][0]["currentValue"], selection["value"]
            )

        # A workspace skill is a slash command and a $mention; only the exact
        # command or an unquoted mention activates it.
        loader.wait_for(
            lambda: any(
                command["name"] == "skill:compact"
                for update in loader.updates(session)
                for command in update.get("availableCommands", [])
            ),
            timeout=15,
            message="the session skill",
        )
        for message, active in [
            ("/skill:compact\ncheck the prefix", True),
            ("/skill:compact-other", False),
            ("use $compact", True),
            ("use `$compact`", False),
        ]:
            before = len(self.provider.requests)
            self.turn(loader, session, text_block(message))
            submitted = latest_user(self.provider.requests[before]["request"])
            self.assertEqual(marker in submitted, active, message)
            if active and message.startswith("/"):
                self.assertIn("check the prefix", submitted)


@exclusive_class
class AcpCancelTests(AcpSessionCase):
    """Cancellation of a running turn and the successor rule."""

    def test_cancel_ends_the_turn_and_other_clients_only_read_and_stop(self) -> None:
        """J2: session/cancel ends a running turn as cancelled and a successor
        prompt completes; another client cannot submit to the ACP session but
        can read it and interrupt it, which the editor sees as cancelled."""
        client = self.connect()
        self.initialize(client)
        session = self.new_session(client)
        _, pending = self.start_gated_prompt(client, session, "never")
        client.notify("session/cancel", {"sessionId": session})
        self.assertEqual(self.stop_reason(client.response(pending)), "cancelled")
        self.app.idle(session)
        requested = len(self.provider.requests)
        self.script = lambda request: (
            text("stalled", hang=True)
            if len(self.provider.requests) == requested + 1
            else text("after")
        )
        stalled = self.send_prompt(client, session, text_block("stall"))
        self.wait_requests(requested + 1)
        with self.assertRaises(urllib.error.HTTPError) as refused:
            self.app.prompt(session, "from another client")
        self.assertEqual(refused.exception.code, 409)
        self.assertIn("acp_owned", refused.exception.read().decode())
        self.assertIsNotNone(self.app.history(session))
        self.interrupt(session)
        self.assertEqual(self.stop_reason(client.response(stalled)), "cancelled")
        self.app.idle(session)
        self.assertEqual(
            self.stop_reason(self.prompt(client, session, text_block("successor"))),
            "end_turn",
        )
        self.assertEqual(
            latest_user(self.provider.requests[-1]["request"]), "successor"
        )


@exclusive_class
class AcpAttachmentTests(AcpSessionCase):
    """Disconnects, the single attachment, resume from a second adapter, and other
    clients."""

    def test_a_turn_outlives_its_adapter_and_resumes_mid_turn(self) -> None:
        """J3: an adapter whose stdin closes mid-turn detaches and the turn runs
        on; a second adapter resuming during that turn receives only later
        updates and no synthesized prompt response; an adapter stopped by
        SIGTERM releases its attachment and its turn finishes too."""
        first = self.connect()
        self.initialize(first)
        session = self.new_session(first)
        gate, _ = self.start_gated_prompt(first, session, "after resume")
        first.close()
        self.wait_detached(session)
        self.assertNotEqual(self.snapshot(session)["status"]["phase"], "idle")
        self.assertIn(session, self.session_ids())

        second = self.connect()
        self.initialize(second)
        resumed = second.request(
            "session/resume",
            {"sessionId": session, "cwd": str(self.workspace), "mcpServers": []},
        )
        self.result(resumed)
        self.assertEqual(resumed.notifications, [])
        time.sleep(0.5)
        # The tool started before the attach, so nothing of it is replayed while it
        # runs.
        self.assertEqual(turn_updates(second.updates(session)), [])
        self.release(gate)
        second.wait_for(
            lambda: any(
                update["sessionUpdate"] == "tool_call_update"
                and update["status"] == "completed"
                for update in second.updates(session)
            ),
            30,
            "the inherited tool to complete",
        )
        second.wait_for(
            lambda: (
                chunk_text(second.updates(session), "agent_message_chunk")
                == "after resume"
            ),
            30,
            "the inherited turn's text",
        )
        self.app.idle(session)
        # The second adapter never received a prompt response: none was synthesized.
        answered_ids = {
            message["id"]
            for message in second.messages()
            if "id" in message and "method" not in message
        }
        self.assertEqual(answered_ids, {1, 2})

        gate, started = self.gate_turn("finished after sigterm", "sigterm-gate")
        # The session already holds a tool result, so this turn counts its own.
        results = len(self.provider.requests)
        self.script = lambda request: (
            python(gate_code(started, gate))
            if len(self.provider.requests) == results + 1
            else text("finished after sigterm")
        )
        self.send_prompt(second, session, text_block("work again"))
        wait_until(started.exists, 30, "the second tool to start")
        second.signal(signal.SIGTERM)
        second.wait_exit()
        self.wait_detached(session)
        self.release(gate)
        self.app.idle(session)
        self.assertIn("finished after sigterm", self.history_json(session))


@exclusive_class
class AcpResourceTests(AcpSessionCase):
    """J6: the skill catalog, title and plan an attachment reports."""

    def attach(
        self,
        client: AcpClient,
        method: str,
        session: str | None = None,
        cwd: Path | str | None = None,
    ) -> str:
        params = {"cwd": str(cwd or self.workspace), "mcpServers": []}
        if session:
            params["sessionId"] = session
        exchange = client.request(method, params)
        self.result(exchange)
        session = session or exchange.response["result"]["sessionId"]
        self.assertFalse(
            any(
                note["params"].get("sessionId") == session
                and note["params"]["update"]["sessionUpdate"]
                in ("available_commands_update", "session_info_update", "plan")
                for note in exchange.notifications
            )
        )
        return session

    def snapshots(
        self, client: AcpClient, session: str, kind: str, field: str
    ) -> list[Any]:
        return [update[field] for update in chunks(client.updates(session), kind)]

    @exclusive
    def test_catalog_title_and_plan_follow_their_resources(self) -> None:
        """J6: a session-stream invalidation reaches the adapter, which rereads
        the skill catalog, the title or the checklist plan of that attachment
        only. Skills follow a recomposition (added, edited, removed) and a
        session's first prompt; the title follows changes while idle; the plan
        follows committed checklist rows. A resume or load starts from the
        current title and plan, with no snapshot in its response."""
        route = "/settings/extensions"
        with self.app.api(route) as response:
            etag = response.headers["ETag"]
        self.app.api(
            route,
            {"defaults": {"checklist": True}},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()
        proxy = DaemonProxy(self.daemon, capture_attachment=True)
        self.addCleanup(proxy.close)
        client = self.connect(proxy.env)
        self.initialize(client)
        session = self.attach(client, "session/new")
        # A session in another workspace sees none of these changes.
        other_cwd = self.workspace / "other"
        other_cwd.mkdir()
        other = self.attach(client, "session/new", cwd=other_cwd)
        # A session whose skill changes before its first prompt.
        fresh_cwd = self.workspace / "fresh"
        fresh_skill = fresh_cwd / ".agents" / "skills" / "discovery-skill" / "SKILL.md"
        fresh_skill.parent.mkdir(parents=True)

        def write_skill(path: Path, name: str, description: str) -> None:
            path.write_text(
                f"---\nname: {name}\ndescription: {description}\n---\nReview.\n"
            )

        write_skill(fresh_skill, "discovery-skill", "Original description")
        fresh = self.attach(client, "session/new", cwd=fresh_cwd)

        def commands(session_id: str) -> list[Any]:
            return self.snapshots(
                client, session_id, "available_commands_update", "availableCommands"
            )

        def titles(client: AcpClient, session: str) -> list[Any]:
            return self.snapshots(client, session, "session_info_update", "title")

        def plans(client: AcpClient, session: str) -> list[Any]:
            return self.snapshots(client, session, "plan", "entries")

        def described(session_id: str, name: str) -> list[list[str]]:
            return [
                [
                    command["description"]
                    for command in update
                    if command["name"] == name
                ]
                for update in commands(session_id)
            ]

        baseline = client.wait_for(lambda: commands(session))[0]
        other_baseline = client.wait_for(lambda: commands(other))[0]

        # Skills: a named compaction strategy reapplies the composition.
        skill = self.workspace / ".agents" / "skills" / "live-skill" / "SKILL.md"
        skill.parent.mkdir(parents=True)
        headers = {"Albedo-Attachment-Token": proxy.attachments[f"/sessions/{session}"]}

        def recompose() -> None:
            self.app.compact(session, {"strategy": "rolling"}, headers=headers)

        for description in ("First description", "Edited description"):
            write_skill(skill, "live-skill", description)
            recompose()
            client.wait_for(
                lambda description=description: (
                    described(session, "live-skill")[-1] == [description]
                )
            )
        recompose()
        skill.unlink()
        recompose()
        client.wait_for(lambda: commands(session)[-1] == baseline)
        self.assertEqual(
            described(session, "live-skill"),
            [[], ["First description"], ["Edited description"], []],
        )
        client.wait_for(
            lambda: described(fresh, "discovery-skill") == [["Original description"]]
        )
        write_skill(fresh_skill, "discovery-skill", "Updated description")
        self.assertEqual(
            self.stop_reason(self.prompt(client, fresh, text_block("start a turn"))),
            "end_turn",
        )
        client.wait_for(
            lambda: described(fresh, "discovery-skill")[-1] == ["Updated description"]
        )

        # Title: changes while idle, including back to the automatic name.
        untitled = self.snapshot(session)["name"]
        self.assertEqual(client.wait_for(lambda: titles(client, session)), [untitled])
        other_title = client.wait_for(lambda: titles(client, other))
        for title in ("First title", "First title", None, "Saved title"):
            self.app.patch_session(session, {"name": title})
            client.wait_for(
                lambda title=title: (
                    titles(client, session)[-1]
                    == (title if title is not None else untitled)
                )
            )
        titled = [untitled, "First title", untitled, "Saved title"]
        self.assertEqual(titles(client, session), titled)

        # Plan: snapshots of committed checklist rows, the first one empty.
        def entry(content: str, status: str) -> dict[str, str]:
            return {"content": content, "priority": "medium", "status": status}

        self.assertEqual(client.wait_for(lambda: plans(client, session)), [[]])
        self.assertEqual(client.wait_for(lambda: plans(client, other)), [[]])
        gate, started = self.gate_turn("first step")
        self.script = lambda request: (
            python(
                "item = await checklist.add('Review output')\n"
                + gate_code(started, gate)
            )
            if not answered(request)
            else text("first step")
        )
        prompt = self.send_prompt(client, session, text_block("make a plan"))
        try:
            wait_until(started.exists, 30, "the checklist write and gate")
            pending = [entry("Review output", "pending")]
            client.wait_for(lambda: plans(client, session)[-1] == pending)
        finally:
            self.release(gate)
        self.assertEqual(self.stop_reason(client.response(prompt)), "end_turn")
        self.script = lambda request: (
            python(
                "await checklist.check(item['id'])\n"
                "await checklist.check(item['id'])\n"
                "await checklist.add('Submit results')"
            )
            if latest_user(request) == "continue"
            and request["messages"][-1].get("role") == "user"
            else text("reviewed")
        )
        self.assertEqual(
            self.stop_reason(self.prompt(client, session, text_block("continue"))),
            "end_turn",
        )
        final = [
            entry("Review output", "completed"),
            entry("Submit results", "pending"),
        ]
        client.wait_for(lambda: plans(client, session)[-1] == final)
        emitted = plans(client, session)
        self.assertIn(emitted, [[[], pending, final], [[], pending, final[:1], final]])

        # Nothing of this reached the other attachment.
        self.assertEqual(commands(other), [other_baseline])
        self.assertEqual(titles(client, other), other_title)
        self.assertEqual(plans(client, other), [[]])

        # A resume and a load start from the current title and plan.
        self.result(client.request("session/close", {"sessionId": session}))
        self.app.patch_session(session, {"name": "Changed before resume"})
        resumed = self.connect()
        self.initialize(resumed)
        self.attach(resumed, "session/resume", session)
        self.assertEqual(
            resumed.wait_for(lambda: titles(resumed, session)),
            ["Changed before resume"],
        )
        self.result(resumed.request("session/close", {"sessionId": session}))
        self.app.patch_session(session, {"name": "Changed before load"})
        loaded = self.connect()
        self.initialize(loaded)
        self.attach(loaded, "session/load", session)
        self.assertEqual(
            loaded.wait_for(lambda: titles(loaded, session)),
            ["Changed before load"],
        )
        self.assertEqual(loaded.wait_for(lambda: plans(loaded, session)), [final])
        self.app.patch_session(session, {"name": "Changed after load"})
        loaded.wait_for(lambda: titles(loaded, session)[-1] == "Changed after load")
        self.assertEqual(titles(client, session), titled)


@exclusive_class
class AcpMcpTests(AcpSessionCase):
    """The per-session MCP overlay: what the server sees, and what is never stored."""

    def test_overlay_server_lifetime_follows_the_session(self) -> None:
        """J5: the overlay server runs in the workspace with the literal env and
        its tool reaches the model; a reattachment with the same servers keeps
        the same process, a reattachment whose server cannot start keeps it
        too, and forgetting the session ends it. The secret is never stored."""
        self.call_overlay_tool()
        client = self.connect()
        self.initialize(client)
        session, record_path = self.overlay(client)
        record = json.loads(wait_until_file(record_path, 30))
        self.assertEqual(record["cwd"], str(self.workspace))
        self.assertEqual(record["secret"], SECRET)
        self.assertIsNone(record["ambient"])
        self.assertEqual(
            self.stop_reason(
                self.prompt(client, session, text_block("use the overlay"))
            ),
            "end_turn",
        )
        request = self.provider.requests[0]["request"]
        self.assertEqual(tool_names(request), ["python"])
        self.assertIn("overlay/echo", mcp_operations(request))
        # The call reached the server, which answered with its error.
        # The daemon reports an MCP error to the model without the server's text.
        self.assertIn(
            "MCP request failed", json.dumps(self.provider.requests[1]["request"])
        )
        pid = int(wait_until_file(self.app.root / "overlay-pid", 30))
        self.assertTrue(alive(pid))

        # The server's state lives in the session composition, not in the
        # attachment, so a reattachment with the same servers keeps it.
        client.close()
        self.wait_detached(session)
        second = self.connect()
        self.initialize(second)

        def resume(servers: Sequence[dict[str, Any]]) -> Exchange:
            return second.request(
                "session/resume",
                {
                    "sessionId": session,
                    "cwd": str(self.workspace),
                    "mcpServers": servers,
                },
            )

        broken = [{**self.overlay_servers[0], "command": "/nonexistent/editor-mcp"}]
        self.assertError(resume(broken), -32602, "mcp_overlay_failed")
        self.result(resume(self.overlay_servers))
        self.assertTrue(alive(pid), "the overlay server ended on reattachment")
        self.assertEqual(
            self.stop_reason(self.prompt(second, session, text_block("use it again"))),
            "end_turn",
        )
        self.assertEqual(int((self.app.root / "overlay-pid").read_text()), pid)
        self.app.idle(session)
        self.assertEqual(stored_with(self.app.home, SECRET), [])

        outcome = self.app.delete_tree(session)
        assert outcome is not None
        self.assertEqual(outcome["state"], "complete")
        wait_until(
            lambda: not alive(pid),
            30,
            "the overlay server outlived its forgotten session",
        )
        self.assertTrue((self.app.root / "overlay-closed").exists())


@exclusive
class AcpRestartTests(AcpSessionCase):
    """Restart: an interrupted prompt is never replayed, and resume attaches again."""

    def test_restart_keeps_threads_and_overlays_but_never_replays(self) -> None:
        """J4, one crash: an idle editor continues the same thread without
        resuming; a prompt the crash interrupted never runs again, its turn is
        abandoned and the prompt queued behind it is cancelled; the old token
        holds nothing; resuming its session replays nothing and takes a new
        prompt; an overlay is absent after the restart until the editor
        resupplies it."""
        interrupted = "INTERRUPTED-PROMPT"
        queued = "QUEUED-PROMPT"
        self.script = lambda request: (
            text("stalled", hang=True)
            if latest_user(request) == interrupted
            else text(latest_user(request))
        )
        idle = self.connect()
        self.initialize(idle)
        thread = self.new_session(idle)
        self.assertEqual(
            self.stop_reason(self.prompt(idle, thread, text_block("before restart"))),
            "end_turn",
        )

        proxy = DaemonProxy(self.daemon, capture_attachment=True)
        self.addCleanup(proxy.close)
        stalling = self.connect(proxy.env)
        self.initialize(stalling)
        stalled = self.new_session(stalling)
        self.send_prompt(stalling, stalled, text_block(interrupted))
        self.wait_requests(2)
        # A second prompt waits behind the stalled turn. The adapter allows
        # one active prompt, so it goes to the daemon with the editor's token.
        token = proxy.attachments[f"/sessions/{stalled}"]
        (running,) = [
            path.rsplit("/", 1)[1]
            for path in proxy.attachments
            if path.startswith(f"/sessions/{stalled}/inputs/")
        ]
        waiting = operation_id()
        prompt_input = {"kind": "acp_prompt", "blocks": [text_block(queued)]}
        self.app.api(
            f"/sessions/{stalled}/inputs/{waiting}",
            prompt_input,
            method="PUT",
            headers={"Albedo-Attachment-Token": token},
        ).close()
        stalling.close()

        def resume(
            editor: AcpClient, session: str, servers: Sequence[dict[str, Any]]
        ) -> dict[str, Any]:
            return self.result(
                editor.request(
                    "session/resume",
                    {
                        "sessionId": session,
                        "cwd": str(self.workspace),
                        "mcpServers": servers,
                    },
                )
            )

        def visible(editor: AcpClient, session: str) -> list[str]:
            first = len(self.provider.requests)
            self.assertEqual(
                self.stop_reason(self.prompt(editor, session, text_block("check"))),
                "end_turn",
            )
            return mcp_operations(self.provider.requests[first]["request"])

        editor = self.connect()
        self.initialize(editor)
        overlaid, _ = self.overlay(editor)
        self.assertIn("overlay/echo", visible(editor, overlaid))
        editor.close()
        self.wait_detached(overlaid)
        restarted_at = len(self.provider.requests)
        # A crash, so the stalled turn cannot hold up a graceful stop.
        self.app.restart(crash=True)

        self.assertEqual(
            self.stop_reason(self.prompt(idle, thread, text_block("fresh prompt"))),
            "end_turn",
        )
        self.assertEqual(
            chunk_text(idle.updates(thread), "agent_message_chunk"),
            "before restartfresh prompt",
        )

        # The restart abandons the stalled turn and cancels the prompt that
        # waited behind it; the editor's old token no longer holds anything.
        def receipt(input_id: str) -> dict[str, Any]:
            with self.app.api(f"/sessions/{stalled}/inputs/{input_id}") as response:
                return json.load(response)

        self.assertEqual(receipt(running)["turn"]["state"], "abandoned")
        self.assertEqual(receipt(waiting)["delivery"], "cancelled")
        self.assertEqual(self.acp_state(stalled)["attachment"], "detached")
        with self.assertRaises(urllib.error.HTTPError) as lost:
            self.app.api(
                f"/sessions/{stalled}/inputs/{operation_id()}",
                prompt_input,
                method="PUT",
                headers={"Albedo-Attachment-Token": token},
            )
        self.assertEqual(lost.exception.code, 409)
        self.assertEqual(json.load(lost.exception)["code"], "attachment_lost")

        second = self.connect()
        self.initialize(second)
        resumed = second.request(
            "session/resume",
            {"sessionId": stalled, "cwd": str(self.workspace), "mcpServers": []},
        )
        self.result(resumed)
        self.assertEqual(resumed.notifications, [])
        self.assertEqual(self.acp_state(stalled)["attachment"], "attached")
        self.assertEqual(turn_updates(second.updates(stalled)), [])
        self.assertEqual(
            self.stop_reason(self.prompt(second, stalled, text_block("after restart"))),
            "end_turn",
        )
        self.assertEqual(
            chunk_text(second.updates(stalled), "agent_message_chunk"),
            "after restart",
        )

        reopened = self.connect()
        self.initialize(reopened)
        resume(reopened, overlaid, [])
        self.assertNotIn("overlay/echo", visible(reopened, overlaid))
        resume(reopened, overlaid, self.overlay_servers)
        self.assertIn("overlay/echo", visible(reopened, overlaid))
        # Checked last, so a late replay would have had the whole scenario to run.
        later = [
            latest_user(request["request"])
            for request in self.provider.requests[restarted_at:]
        ]
        self.assertNotIn(interrupted, later)
        self.assertNotIn(queued, json.dumps(self.provider.requests))


@exclusive_class
class AcpMultipleOutputTests(AcpSessionCase):
    """Live replacement identities must not collapse different output items."""

    albedo_options: Mapping[str, Any] = MappingProxyType({"protocol": "responses"})

    def test_hidden_provider_record_does_not_claim_the_streamed_reply(self) -> None:
        reply = "The real reply follows hidden provider state."
        events = list(responses_events(text(reply), "", "", 8))
        for event in events:
            if event["type"] == "response.output_text.delta":
                event["output_index"] = 1
        events[-1]["response"]["output"].insert(
            0,
            {
                "id": "hidden-reasoning",
                "type": "reasoning",
                "summary": [],
                "encrypted_content": "opaque-provider-state",
            },
        )
        self.script = lambda request: Reply("text", "", events=events)
        client = self.connect()
        self.initialize(client)
        session = self.new_session(client)
        self.assertEqual(
            self.stop_reason(self.prompt(client, session, text_block("reply"))),
            "end_turn",
        )
        self.assertEqual(
            chunk_text(client.updates(session), "agent_message_chunk"), reply
        )

    def test_multiple_messages_in_one_response_are_not_duplicated(self) -> None:
        output = []
        events = []
        for index, value in enumerate(["same", "same"]):
            item = {
                "id": f"message-{index}",
                "type": "message",
                "role": "assistant",
                "status": "completed",
                "content": [{"type": "output_text", "text": value, "annotations": []}],
            }
            events.append(
                {
                    "type": "response.output_text.delta",
                    "output_index": index,
                    "content_index": 0,
                    "delta": value,
                }
            )
            output.append(item)
        events.append(
            {
                "type": "response.completed",
                "response": {"id": "fixture", "status": "completed", "output": output},
            }
        )
        self.script = lambda request: Reply("text", "", events=events)
        client = self.connect()
        self.initialize(client)
        session = self.new_session(client)
        self.assertEqual(
            self.stop_reason(self.prompt(client, session, text_block("two messages"))),
            "end_turn",
        )
        self.assertEqual(
            chunk_text(client.updates(session), "agent_message_chunk"), "samesame"
        )


@exclusive_class
class AcpCompactionTests(AcpSessionCase):
    """Editor-driven compaction and its ACP update."""

    albedo_options: Mapping[str, Any] = MappingProxyType({"protocol": "responses"})

    def initialize_with_compaction(self, client: AcpClient) -> dict[str, Any]:
        return self.result(
            client.request(
                "initialize",
                {
                    "protocolVersion": PROTOCOL,
                    "clientCapabilities": {"session": {"compaction": {}}},
                },
            )
        )

    @exclusive
    def test_strategy_is_session_scoped_and_compact_reports_an_update(self) -> None:
        """J8: the compaction strategy is a session option the editor sets and
        clears, and /compact compacts the session and reports a completed
        compaction_update to an editor that advertised the capability."""
        client = self.connect()
        self.initialize_with_compaction(client)
        created = self.result(
            client.request(
                "session/new", {"cwd": str(self.workspace), "mcpServers": []}
            )
        )
        session = created["sessionId"]

        def strategy(options: list[dict[str, Any]]) -> dict[str, Any]:
            return next(
                option for option in options if option["id"] == "compactionStrategy"
            )

        choices = [
            choice["value"]
            for choice in strategy(created["configOptions"])["options"]
            if choice["value"] != "auto"
        ]
        self.assertTrue(choices, created["configOptions"])
        for value in (choices[0], "auto"):
            changed = self.result(
                client.request(
                    "session/set_config_option",
                    {
                        "sessionId": session,
                        "configId": "compactionStrategy",
                        "value": value,
                    },
                )
            )
            self.assertEqual(strategy(changed["configOptions"])["currentValue"], value)

        client.wait_for(
            lambda: any(
                u["sessionUpdate"] == "available_commands_update"
                for u in client.updates(session)
            ),
            timeout=15,
            message="the compact command advertisement",
        )
        commands = [
            u
            for u in client.updates(session)
            if u["sessionUpdate"] == "available_commands_update"
        ]
        self.assertEqual(commands[-1]["availableCommands"][0]["name"], "compact")
        for value in ("one", "two", "three", "four"):
            self.prompt(client, session, text_block(value))
        exchange = self.prompt(client, session, text_block("/compact"))
        self.assertEqual(self.stop_reason(exchange), "end_turn")
        client.wait_for(
            lambda: any(
                u["sessionUpdate"] == "compaction_update" and u["status"] == "completed"
                for u in client.updates(session)
            ),
            timeout=30,
            message="a completed compaction update",
        )


class AcpLifecycleTests(AcpSessionCase):
    """ACP session lifecycle methods use the daemon's ownership rules, and an
    editor's configuration probe disappears on disconnect without discarding
    accepted work. Lease expiry after a killed adapter is the attachments
    model's (acp_attachments_test)."""

    def setUp(self) -> None:
        def prepare(app: Albedo) -> None:
            app.env["ALBEDO_TEST_TIME_SCALE"] = "10"

        self.albedo_options = {"prepare": prepare}
        super().setUp()

    @exclusive
    def test_close_delete_and_unused_probe_on_disconnect(self) -> None:
        client = self.connect()
        self.initialize(client)
        closed = self.new_session(client)
        self.assertEqual(
            self.result(client.request("session/close", {"sessionId": closed})), {}
        )
        self.assertEqual(self.acp_state(closed)["attachment"], "detached")
        self.assertIn(closed, self.session_ids())
        deleted = self.new_session(client)
        self.assertEqual(
            self.result(client.request("session/delete", {"sessionId": deleted})), {}
        )
        self.assertNotIn(deleted, self.session_ids())

        attached_session = self.new_session(client)
        ordinary_session = self.app.session()
        used = self.connect()
        self.initialize(used)
        used_session = self.new_session(used)
        self.assertEqual(
            self.stop_reason(self.prompt(used, used_session, text_block("keep me"))),
            "end_turn",
        )
        wait_until(
            lambda: len(self.provider.title_requests) == 1,
            10,
            "accepted ACP prompt starts title generation",
        )
        used.close()
        probe = self.connect()
        self.initialize(probe)
        session = self.new_session(probe)
        self.assertIn(session, self.session_ids())
        probe.close()
        wait_until(
            lambda: session not in self.session_ids(),
            20,
            "unused ACP session removed",
        )
        self.assertTrue(
            {attached_session, ordinary_session, used_session} <= self.session_ids()
        )
        self.assertEqual(
            len(self.provider.title_requests),
            1,
            "ACP probes must not start title requests",
        )
        self.assertIn("keep me", self.history_json(used_session))
        self.assertEqual(self.acp_state(attached_session)["attachment"], "attached")
