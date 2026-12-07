"""A configured unix socket MCP server through the daemon: sessions connect to
one running server instead of each starting its own."""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    cell_output,
    exclusive,
    mcp_call,
    mcp_operations,
    text,
    wait_until,
)

SERVER = Path(__file__).with_name("fake_mcp_server.py")


# exclusive: fixture configures global MCP servers
@exclusive
class McpSocketTests(unittest.TestCase):
    def setUp(self) -> None:
        def script(request: dict[str, Any]) -> Reply:
            answered = any(
                item.get("type") == "function_call_output" for item in request["input"]
            )
            if "local/echo" in mcp_operations(request) and not answered:
                return mcp_call("local/echo", message="over the socket")
            return text("done")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)
        # A socket path has to fit sun_path, which a scratch root may not.
        self.directory = tempfile.TemporaryDirectory(prefix="mcp-", dir="/tmp")
        self.addCleanup(self.directory.cleanup)
        self.path = os.path.join(self.directory.name, "s.sock")
        self.control = Path(self.directory.name) / "control"
        self.control.mkdir()

        def prepare(app: Albedo) -> None:
            path = app.home / "extensions.json"
            settings: dict[str, Any] = (
                json.loads(path.read_text())
                if path.exists()
                else {"models": {"refreshHours": 0}}
            )
            settings["mcp"] = {
                "servers": {"local": {"type": "socket", "socket": self.path}}
            }
            path.write_text(json.dumps(settings))

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def serve(self) -> subprocess.Popen[bytes]:
        server = subprocess.Popen(
            [sys.executable, str(SERVER), "--socket", self.path],
            env={**os.environ, "FAKE_MCP_CONTROL": str(self.control)},
        )
        self.addCleanup(server.wait)
        self.addCleanup(server.kill)
        wait_until(lambda: os.path.exists(self.path), 10, "the server never listened")
        return server

    def session(self) -> str:
        session = self.app.session()
        route = f"/sessions/{session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        self.app.api(
            route,
            {"selection": {"extensions": {"mcp": True}}},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()
        return session

    def turn(self, session: str) -> list[dict[str, Any]]:
        before = len(self.provider.requests)
        self.app.prompt(session, "call the tool").close()
        self.app.idle(session, timeout=60)
        return [entry["request"] for entry in self.provider.requests[before:]]

    def echoed(self, requests: list[dict[str, Any]]) -> dict[str, Any]:
        outputs = [
            item["output"]
            for request in requests
            for item in request["input"]
            if item.get("type") == "function_call_output"
        ]
        return json.loads(json.loads(cell_output(outputs[-1]))["content"][0]["text"])

    def test_two_sessions_call_one_running_server(self) -> None:
        server = self.serve()
        first, second = self.session(), self.session()
        self.assertEqual(self.echoed(self.turn(first))["echoed"], "over the socket")
        self.assertEqual(self.echoed(self.turn(second))["echoed"], "over the socket")
        # Both sessions reached the one process the test started.
        self.assertIsNone(server.poll())
        self.assertEqual((self.control / "pid").read_text(), str(server.pid))
        seen = (self.control / "seen").read_text().splitlines()
        self.assertGreaterEqual(seen.count("tools/call"), 2)

    def test_a_server_that_starts_later_is_found_by_the_next_session(self) -> None:
        # Nothing listens yet: the session opens without the server.
        absent = self.session()
        requests = self.turn(absent)
        self.assertNotIn("local/echo", mcp_operations(requests[0]))
        self.serve()
        late = self.session()
        self.assertEqual(self.echoed(self.turn(late))["echoed"], "over the socket")


if __name__ == "__main__":
    unittest.main()
