"""The `albedo acp` adapter over real stdio pipes against a real daemon.

Two journeys only the assembled system has: mixed turns streamed over the
daemon's HTTP and event stream and replayed by session/load, including a load
by a second adapter while the first one's turn still runs; and an editor's MCP
server, which the daemon starts as a process, living as long as its session.
The adapter's protocol rules are cli/internal/acp's tests against a fake
daemon; the daemon's ownership, block, and overlay rules are
apps/albedo/test/albedo/acp. Session tests use private daemons because ACP
selects the global default provider.
"""

import base64
import http.server
import json
import os
import sys
import threading
import time
import unittest
from collections.abc import Mapping, Sequence
from pathlib import Path
from types import MappingProxyType
from typing import Any
from urllib.parse import quote

from _imagegen_support import png
from acp_support import AcpClient, Exchange, answered
from harness import (
    Albedo,
    Provider,
    Reply,
    alive,
    current_daemon,
    exclusive_class,
    latest_user,
    mcp_call,
    mcp_operations,
    python,
    release_fifo,
    stored_with,
    text,
    wait_until,
)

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

    def release(self, gate: Path) -> None:
        wait_until(lambda: release_fifo(gate), 30, "the gated tool to start")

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
