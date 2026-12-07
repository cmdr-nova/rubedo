"""An MCP server over streamable HTTP configured in settings: the daemon
resolves its headers from the environment and stored secrets, offers its
tools through the catalogue, and ends its session when the extension is
disabled.

The client's wire (handshakes, headers, paging, server requests during a
call, cancellation, the GET stream, resumption, stateless servers) is
apps/albedo/test/albedo/composition/mcp_conformance_test.gleam, which drives
the client against this module's fake server.
"""

import json
import time
import unittest
from collections.abc import Callable
from typing import Any, ClassVar

from fake_mcp_http_server import MODERN, SESSION, Server
from harness import (
    Albedo,
    Provider,
    Reply,
    cell_output,
    exclusive,
    mcp_call,
    mcp_operations,
    python,
    text,
)


class HttpFixture(unittest.TestCase):
    """One fake server configured as "web" and a session that can call its
    echo tool with ``self.message``."""

    server_options: ClassVar[dict[str, Any]] = {}

    def setUp(self) -> None:
        self.cell: str | None = None
        self.message = "hi"
        self.calls = 1
        self.server = Server(**self.server_options).start()
        self.addCleanup(self.server.stop)

        def script(request: dict[str, Any]) -> Reply:
            answered = (
                sum(
                    item.get("type") == "function_call_output"
                    for item in request["input"]
                )
                >= self.calls
            )
            if self.cell and not answered:
                return python(self.cell)
            if "web/echo" in mcp_operations(request) and not answered:
                return mcp_call("web/echo", message=self.message)
            return text("done")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            app.env["ALBEDO_MCP_TOKEN"] = "configured-token"
            self.configure(app, call_timeout=15000)
            app.store_secrets(
                "mcp", {"web": {"headers": {"x-fake-token": "stored-token"}}}
            )

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def configure(self, app: Albedo, call_timeout: int) -> None:
        path = app.home / "extensions.json"
        settings = json.loads(path.read_text()) if path.exists() else {}
        settings.setdefault("models", {"refreshHours": 0})
        settings["mcp"] = {
            "servers": {
                "web": {
                    "type": "http",
                    "url": self.server.url,
                    "headers": {
                        "x-fake-token": {"env": "ALBEDO_MCP_TOKEN"},
                        "x-fake-literal": "configured-literal",
                    },
                    "startupTimeoutMs": 10000,
                    "callTimeoutMs": call_timeout,
                }
            }
        }
        path.write_text(json.dumps(settings))

    def output(self, requests: list[dict[str, Any]]) -> str:
        return cell_output(
            [
                item["output"]
                for item in requests[-1]["input"]
                if item.get("type") == "function_call_output"
            ][-1]
        )

    def echoed(self, requests: list[dict[str, Any]]) -> dict[str, Any]:
        return json.loads(json.loads(self.output(requests))["content"][0]["text"])

    def tools(self, requests: list[dict[str, Any]]) -> list[str]:
        """The operations the first request lists; none is a model tool."""
        self.assertEqual([tool["name"] for tool in requests[0]["tools"]], ["python"])
        return mcp_operations(requests[0])

    def set_mcp(self, enabled: bool) -> dict[str, Any]:
        route = f"/sessions/{self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        self.app.api(
            route,
            {"selection": {"extensions": {"mcp": enabled}}},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()
        with self.app.api(
            f"/sessions/{self.session}/reload", {"target": "session"}
        ) as response:
            return json.load(response)

    def turn(self, prompt: str) -> list[dict[str, Any]]:
        before = len(self.provider.requests)
        self.app.prompt(self.session, prompt).close()
        self.app.idle(self.session, timeout=60)
        return [entry["request"] for entry in self.provider.requests[before:]]

    def seen(self, verb: str) -> list[dict[str, Any]]:
        return [entry for entry in self.server.seen if entry["verb"] == verb]

    def wait_until(
        self, check: Callable[[], Any], message: str, timeout: float = 10
    ) -> None:
        deadline = time.monotonic() + timeout
        while not check():
            self.assertLess(time.monotonic(), deadline, message)
            time.sleep(0.05)

    def push_changed_tools(self, tools: list[dict[str, Any]]) -> list[str]:
        """Changes the server's tools, says so on its stream, and waits for
        the session to advertise them."""
        self.assertTrue(self.server.wait_for_stream(), "no stream was opened")
        self.server.tools = tools
        self.server.push(
            {"jsonrpc": "2.0", "method": "notifications/tools/list_changed"}
        )
        deadline = time.monotonic() + 20
        advertised: list[str] = []
        while len(advertised) != len(tools):
            self.assertLess(time.monotonic(), deadline, "the session never refreshed")
            time.sleep(0.2)
            advertised = self.tools(self.turn("has it changed?"))
        self.assertIn(
            "capabilities changed", json.dumps(self.app.history(self.session))
        )
        return advertised


# exclusive: fixture configures global MCP servers and credentials
@exclusive
class McpHttpTests(HttpFixture):
    def test_session_pages_and_a_server_request_during_a_call(self) -> None:
        self.assertEqual(self.set_mcp(True)["session"]["state"], "applied")
        requests = self.turn("use the http server")
        advertised = self.tools(requests)
        self.assertEqual(len(advertised), 2, advertised)
        self.assertTrue(advertised[0] == "web/echo")
        self.assertTrue(advertised[1] == "web/shout")
        self.assertEqual(
            self.echoed(requests), {"echoed": "hi", "tool": "echo", "roots": -32601}
        )

        # The server/discover probe is refused the way session-based SDK
        # servers refuse a request before initialize, so albedo falls back.
        posts = self.seen("POST")
        methods = [entry["message"].get("method") for entry in posts]
        self.assertEqual(
            methods[:3], ["server/discover", "initialize", "notifications/initialized"]
        )
        self.assertEqual(posts[0]["version"], MODERN)
        self.assertIsNone(posts[1]["session"])
        for entry in posts:
            self.assertEqual(entry["token"], "stored-token")
            self.assertEqual(entry["literal"], "configured-literal")
        for entry in posts[2:]:
            self.assertEqual(entry["session"], SESSION)
            self.assertEqual(entry["version"], "2025-06-18")
        self.wait_until(lambda: self.seen("GET"), "the GET stream never opened")
        self.assertEqual(self.seen("GET")[0]["session"], SESSION)

        self.assertEqual(self.set_mcp(False)["session"]["state"], "applied")
        self.wait_until(lambda: self.seen("DELETE"), "closing never ended the session")
        self.assertEqual(self.seen("DELETE")[0]["session"], SESSION)
