"""Configured MCP servers stay out of model tools and are reached from Python."""

import json
import sys
import unittest
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, Reply, exclusive, text

SERVER = Path(__file__).with_name("fake_mcp_server.py")
SCHEMA = {
    "type": "object",
    "required": ["message"],
    "properties": {"message": {"type": "string"}},
}
# Thirty tools of about 700 bytes each: well over the 16 KiB default budget.
BIG_TOOLS = [
    {
        "name": "find_page",
        "description": "Find a workspace page by its title.",
        "inputSchema": SCHEMA,
    },
    *(
        {
            "name": f"filler_{index}",
            "description": f"Filler operation {index}. " + "lorem ipsum " * 55,
            "inputSchema": SCHEMA,
        }
        for index in range(29)
    ),
]
BIG_INSTRUCTIONS = "A large workspace\nof pages."


# exclusive: fixture configures global MCP servers and the daemon environment
@exclusive
class McpDisclosureTests(unittest.TestCase):
    def setUp(self):
        self.cell = None

        def script(request):
            answered = any(
                item.get("type") == "function_call_output" for item in request["input"]
            )
            if self.cell and not answered:
                return Reply("python", tool_arguments={"code": self.cell})
            return text("done")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

        def prepare(app):
            for name in ("small", "big"):
                (app.root / name).mkdir()
                app.env[f"ALBEDO_MCP_{name.upper()}"] = str(app.root / name)
            (app.root / "big" / "tools").write_text(json.dumps(BIG_TOOLS))
            (app.root / "big" / "instructions").write_text(BIG_INSTRUCTIONS)
            self.configure(app, {})

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def configure(self, app, classes, **section):
        path = app.home / "extensions.json"
        settings: dict[str, Any] = (
            json.loads(path.read_text())
            if path.exists()
            else {"models": {"refreshHours": 0}}
        )
        servers: dict[str, dict[str, Any]] = {}
        for name in ("small", "big"):
            servers[name] = {
                "type": "stdio",
                "command": sys.executable,
                "args": [str(SERVER)],
                "env": {"FAKE_MCP_CONTROL": {"env": f"ALBEDO_MCP_{name.upper()}"}},
            }
            if name in classes:
                servers[name]["tools"] = classes[name]  # legacy key must be ignored
        settings["mcp"] = {"servers": servers, **section}
        path.write_text(json.dumps(settings))

    def set_mcp(self):
        route = f"/sessions/{self.session}?view=configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        self.app.api(
            route,
            {"selection": {"extensions": {"mcp": True}}},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()
        with self.app.api(
            f"/sessions/{self.session}/reload", {"target": "session"}
        ) as response:
            return json.load(response)["session"]

    def turn(self, prompt):
        before = len(self.provider.requests)
        self.app.prompt(self.session, prompt).close()
        self.app.idle(self.session, timeout=60)
        return [entry["request"] for entry in self.provider.requests[before:]]

    def advertised(self, request):
        return {
            tool["name"] for tool in request["tools"] if tool["name"].startswith("mcp_")
        }

    def index(self, request):
        """The context's JSON line for each server."""
        entries = {}
        for line in request["instructions"].splitlines():
            if line.startswith("{"):
                entry = json.loads(line)
                entries[entry["server"]] = entry
        return entries

    def test_every_server_is_indexed_and_reached_from_python(self):
        self.assertEqual(self.set_mcp()["state"], "applied")
        self.cell = (
            'hits = await mcp.search("find a page by title")\n'
            "print(hits[0].name)\n"
            'r = await mcp.call(hits[0].name, message="found by search")\n'
            "print(r.content[0].text)"
        )
        requests = self.turn("find the page")
        self.assertEqual(self.advertised(requests[0]), set())
        index = self.index(requests[0])
        self.assertEqual(set(index), {"small", "big"})
        self.assertEqual(index["small"]["operations"], ["echo"])
        self.assertEqual(len(index["big"]["operations"]), 30)
        self.assertIn("find_page", index["big"]["operations"])
        self.assertEqual(index["big"]["description"], "A large workspace of pages.")
        self.assertNotIn("tools", index["small"])
        self.assertIn("await mcp.search(", requests[0]["instructions"])
        output = next(
            item["output"]
            for item in requests[1]["input"]
            if item.get("type") == "function_call_output"
        )
        self.assertIn("big/find_page", output)
        self.assertIn("found by search", output)

    def test_known_resource_uris_are_readable_without_listed_resources_or_tools(self):
        uris = ["docs://private/page", "skill://demo/SKILL.md"]
        for name in ("small", "big"):
            control = self.app.root / name
            (control / "tools").write_text("[]")
            (control / "resources").write_text(
                json.dumps({uri: f"{name}: {uri}" for uri in uris})
            )
        self.assertEqual(self.set_mcp()["state"], "applied")
        self.cell = "\n".join(
            f"print((await mcp.call('{name}/read_resource', uri={uri!r})).contents[0].text)"
            for name in ("small", "big")
            for uri in uris
        )
        requests = self.turn("read the known resources")
        output = next(
            item["output"]
            for item in requests[-1]["input"]
            if item.get("type") == "function_call_output"
        )
        for name in ("small", "big"):
            self.assertEqual(
                self.index(requests[0])[name]["operations"], ["read_resource"]
            )
            for uri in uris:
                self.assertIn(f"{name}: {uri}", output)
        with self.app.api(
            f"/extensions/skills/loads?session_id={self.session}"
        ) as response:
            self.assertEqual(json.load(response)["items"], [])

    def test_saved_legacy_tools_setting_is_ignored(self):
        self.configure(self.app, {"small": "native"})
        self.assertEqual(self.set_mcp()["state"], "applied")
        requests = self.turn("find the page")
        self.assertEqual(self.advertised(requests[0]), set())


if __name__ == "__main__":
    unittest.main()
