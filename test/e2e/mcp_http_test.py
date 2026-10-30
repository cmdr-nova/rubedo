"""MCP over streamable HTTP: session ids, SSE responses, pagination, and a
request the server sends the client in the middle of a call."""

import json
import time
import unittest

from fake_mcp_http_server import SESSION, Server
from harness import Albedo, Provider, Reply, exclusive, text


# exclusive: fixture configures global MCP servers and credentials
@exclusive
class McpHttpTests(unittest.TestCase):
    def setUp(self):
        self.server = Server().start()
        self.addCleanup(self.server.stop)

        def script(request):
            tools = sorted(tool["name"] for tool in request.get("tools", []))
            answered = any(
                item.get("type") == "function_call_output" for item in request["input"]
            )
            echo = next(
                (name for name in tools if name.startswith("mcp_web_echo_")), None
            )
            if echo and not answered:
                return Reply("python", tool_name=echo, tool_arguments={"message": "hi"})
            return text("done")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

        def prepare(app):
            path = app.home / "extensions.json"
            settings = json.loads(path.read_text()) if path.exists() else {}
            settings.setdefault("models", {"refreshHours": 0})
            settings["mcp"] = {
                "servers": {
                    "web": {
                        "type": "http",
                        "url": self.server.url,
                        "startupTimeoutMs": 10000,
                        "callTimeoutMs": 15000,
                    }
                }
            }
            path.write_text(json.dumps(settings))
            app.store_secrets(
                "mcp", {"web": {"headers": {"x-fake-token": "stored-token"}}}
            )

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def set_mcp(self, enabled):
        route = f"/sessions/{self.session}?view=configuration"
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

    def turn(self, prompt):
        before = len(self.provider.requests)
        self.app.prompt(self.session, prompt).close()
        self.app.idle(self.session, timeout=60)
        return [entry["request"] for entry in self.provider.requests[before:]]

    def test_session_pages_and_a_server_request_during_a_call(self):
        self.assertEqual(self.set_mcp(True)["session"]["state"], "applied")
        requests = self.turn("use the http server")
        advertised = sorted(
            tool["name"]
            for tool in requests[0]["tools"]
            if tool["name"].startswith("mcp_")
        )
        self.assertEqual(len(advertised), 2, advertised)
        self.assertTrue(advertised[0].startswith("mcp_web_echo_"))
        self.assertTrue(advertised[1].startswith("mcp_web_shout_"))
        output = next(
            item["output"]
            for item in requests[-1]["input"]
            if item.get("type") == "function_call_output"
        )
        self.assertEqual(
            json.loads(json.loads(output)["content"][0]["text"]),
            {"echoed": "hi", "tool": "echo", "roots": -32601},
        )

        posts = [entry for entry in self.server.seen if entry["verb"] == "POST"]
        methods = [entry["message"].get("method") for entry in posts]
        self.assertEqual(methods[:2], ["initialize", "notifications/initialized"])
        self.assertIsNone(posts[0]["session"])
        for entry in posts:
            self.assertEqual(entry["token"], "stored-token")
        for entry in posts[1:]:
            self.assertEqual(entry["session"], SESSION)
            self.assertEqual(entry["version"], "2025-06-18")

        self.assertEqual(self.set_mcp(False)["session"]["state"], "applied")
        deadline = time.monotonic() + 10
        while not any(entry["verb"] == "DELETE" for entry in self.server.seen):
            self.assertLess(
                time.monotonic(), deadline, "closing never ended the session"
            )
            time.sleep(0.05)
        deleted = next(entry for entry in self.server.seen if entry["verb"] == "DELETE")
        self.assertEqual(deleted["session"], SESSION)
