"""Channel servers through the daemon: only a session that subscribed hears
one, its listener survives a daemon restart, and unsubscribing ends it."""

import json
import sys
import time
import unittest
from collections.abc import Callable
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, Reply, cell_output, exclusive, text, wait_until

SERVER = Path(__file__).with_name("fake_mcp_server.py")


# exclusive: fixture configures global MCP servers and restarts the daemon
@exclusive
class McpChannelTests(unittest.TestCase):
    def setUp(self) -> None:
        self.cells: list[str] = []

        def script(request: dict[str, Any]) -> Reply:
            # A cell answers the person's prompt; anything else (the cell's
            # own output, a channel event) gets a plain reply.
            last = request["input"][-1]
            if self.cells and last.get("role") == "user" and "run:" in last["content"]:
                return Reply("python", tool_arguments={"code": self.cells.pop(0)})
            return text("done")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            control = app.root / "control"
            control.mkdir()
            (control / "channel").write_text("")
            path = app.home / "extensions.json"
            settings: dict[str, Any] = (
                json.loads(path.read_text())
                if path.exists()
                else {"models": {"refreshHours": 0}}
            )
            settings["mcp"] = {
                "channelDebounceMs": 0,
                "servers": {
                    "fake": {
                        "type": "stdio",
                        "command": sys.executable,
                        "args": [str(SERVER)],
                        "env": {"FAKE_MCP_CONTROL": str(control)},
                        "channel": True,
                    },
                    # Configured, but its settings offer no channel.
                    "quiet": {
                        "type": "stdio",
                        "command": sys.executable,
                        "args": [str(SERVER)],
                    },
                },
            }
            path.write_text(json.dumps(settings))

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.control = self.app.root / "control"
        self.listener = self.session()
        self.bystander = self.session()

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

    def run_cell(self, session: str, code: str) -> str:
        """Run one cell in `session` and return what it printed."""
        self.cells.append(code)
        before = len(self.provider.requests)
        self.app.prompt(session, "run: the next cell").close()
        self.app.idle(session, timeout=60)
        output = None
        for entry in self.provider.requests[before:]:
            for item in entry["request"]["input"]:
                if item.get("type") == "function_call_output":
                    output = item["output"]
        if output is None:
            self.fail("no function_call_output recorded for cell")
        return cell_output(output)

    def status(self) -> str:
        return self.run_cell(
            self.listener,
            "print([(s.server, s.status) for s in await mcp.channels.subscriptions()])",
        )

    def connections(self) -> int:
        """How many times a client opened the fake server."""
        seen = self.control / "seen"
        if not seen.exists():
            return 0
        return seen.read_text().splitlines().count("initialize")

    def push(self, name: str, content: str) -> None:
        params = {"content": content, "meta": {"chat_id": "42", "bad-key": "x"}}
        (self.control / f"push-{name}").write_text(json.dumps(params))

    def shown(self, session: str) -> str:
        """Everything `session`'s history holds, as text to search."""
        return json.dumps(self.app.history(session))

    def heard(self, content: str) -> Callable[[], bool]:
        return lambda: content in self.shown(self.listener)

    def model_read(self, content: str) -> list[str]:
        """The inputs carrying `content` that the model was sent, once each."""
        found: list[str] = []
        for entry in self.provider.requests:
            for item in entry["request"]["input"]:
                body = item.get("content")
                if isinstance(body, str) and content in body and body not in found:
                    found.append(body)
        return found

    def test_only_a_subscribed_session_hears_a_channel_until_it_unsubscribes(
        self,
    ) -> None:
        # A channel server alone delivers nothing and opens nothing.
        self.push("ignored", "before anyone subscribed")
        time.sleep(3)
        self.assertEqual(self.connections(), 0)

        refused = self.run_cell(
            self.listener,
            "try:\n"
            '    await mcp.channels.subscribe("quiet")\n'
            "except McpError as error:\n"
            "    print(error)",
        )
        self.assertIn("not a configured channel", refused)
        subscribed = self.run_cell(
            self.listener,
            'print((await mcp.channels.subscribe("fake")).server)',
        )
        self.assertEqual(subscribed.strip(), "fake")
        wait_until(
            lambda: "('fake', 'listening')" in self.status(),
            30,
            "the listener never opened",
        )

        idle = len(self.provider.requests)
        self.push("first", "deploy finished")
        wait_until(self.heard("deploy finished"), 30, "the event never arrived")
        self.app.idle(self.listener, timeout=60)
        [event] = self.model_read("deploy finished")
        # The header names the server and keeps only identifier meta keys.
        self.assertIn('[mcp:fake chat_id="42"]\ndeploy finished', event)
        self.assertIn('from="mcp"', event)
        # One message woke one session: the bystander selects MCP too.
        self.assertNotIn("[mcp:fake", self.shown(self.bystander))
        self.assertEqual(len(self.provider.requests) - idle, 1)

        # The subscription and its listener come back with the daemon, and
        # the events after a restart are stored beside the ones before it.
        for index in range(5):
            self.push(f"early-{index}", f"before restart {index}")
        wait_until(self.heard("before restart 4"), 30, "events were lost")
        self.app.restart()
        for index in range(5):
            self.push(f"late-{index}", f"after restart {index}")
        for index in range(5):
            wait_until(
                self.heard(f"after restart {index}"),
                60,
                f"event {index} after the restart was lost",
            )
        self.assertNotIn("[mcp:fake", self.shown(self.bystander))

        self.app.idle(self.listener, timeout=60)
        removed = self.run_cell(
            self.listener, 'print(await mcp.channels.unsubscribe("fake"))'
        )
        self.assertEqual(removed.strip(), "True")
        time.sleep(3)
        self.push("after", "nobody listens now")
        time.sleep(4)
        self.assertFalse(self.heard("nobody listens now")())


if __name__ == "__main__":
    unittest.main()
