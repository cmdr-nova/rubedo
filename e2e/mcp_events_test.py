"""Events through the daemon: a subscription is polled for an idle session,
its filter runs in the session's kernel so only what it keeps starts a turn,
and a restarted kernel rebuilds the filter from the source the daemon saved."""

import datetime
import json
import unittest
from typing import Any

from fake_mcp_http_server import Server
from harness import Albedo, Provider, Reply, cell_output, exclusive, text, wait_until


# exclusive: fixture configures global MCP servers
@exclusive
class McpEventsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.cells: list[str] = []
        self.server = Server(modern=True, events=True).start()
        self.server.events_next_poll_ms = 1000
        self.addCleanup(self.server.stop)

        def script(request: dict[str, Any]) -> Reply:
            last = request["input"][-1]
            if self.cells and last.get("role") == "user" and "run:" in last["content"]:
                return Reply("python", tool_arguments={"code": self.cells.pop(0)})
            return text("done")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            path = app.home / "extensions.json"
            settings: dict[str, Any] = (
                json.loads(path.read_text())
                if path.exists()
                else {"models": {"refreshHours": 0}}
            )
            settings["mcp"] = {
                "servers": {"web": {"type": "http", "url": self.server.url}}
            }
            path.write_text(json.dumps(settings))

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()
        route = f"/sessions/{self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        self.app.api(
            route,
            {"selection": {"extensions": {"mcp": True}}},
            method="PATCH",
            headers={"If-Match": etag},
        ).close()

    def run_cell(self, code: str) -> str:
        """Run one cell in the session and return what it printed."""
        self.cells.append(code)
        before = len(self.provider.requests)
        self.app.prompt(self.session, "run: the next cell").close()
        self.app.idle(self.session, timeout=60)
        outputs = [
            item["output"]
            for entry in self.provider.requests[before:]
            for item in entry["request"]["input"]
            if item.get("type") == "function_call_output"
        ]
        return cell_output(outputs[-1])

    def emit(self, id: str, severity: str) -> None:
        now = datetime.datetime.now(datetime.UTC)
        self.server.emit_event(
            {
                "eventId": id,
                "name": "incident.created",
                "timestamp": now.isoformat().replace("+00:00", "Z"),
                "data": {"severity": severity},
            }
        )

    def read(self) -> str:
        """Everything the model was sent, as text to search. The transcript
        shows an event letter by its title, so the ids are only here."""
        return json.dumps(
            [entry["request"]["input"] for entry in self.provider.requests]
        )

    def subscription(self) -> dict[str, Any]:
        listed = self.run_cell(
            "print(json.dumps([dict(s) for s in await mcp.events.subscriptions()]))"
        )
        [subscription] = json.loads(listed)
        return subscription

    def test_a_filter_decides_which_occurrences_start_a_turn(self) -> None:
        installed = self.run_cell(
            'sub = await mcp.events.subscribe("web", "incident.created")\n'
            "def urgent(event):\n"
            '    return event.data.get("severity") == "high"\n'
            "saved = await mcp.events.set_filter(sub.id, urgent)\n"
            "print(saved.filtered, saved.status)"
        )
        self.assertEqual(installed.strip(), "True active")

        idle = len(self.provider.requests)
        self.emit("low-1", "low")
        self.emit("high-1", "high")
        wait_until(lambda: "high-1" in self.read(), 30, "the kept event never came")
        self.app.idle(self.session, timeout=60)
        self.assertNotIn("low-1", self.read())
        # The dropped occurrence is consumed, not waiting for another poll.
        self.assertEqual(len(self.provider.requests) - idle, 1)

        # A new kernel has no filter: the next batch rebuilds it from the
        # saved source instead of pausing the subscription.
        self.app.api(f"/sessions/{self.session}/kernel/restart", {}).close()
        self.app.idle(self.session, timeout=60)
        self.assertEqual(self.run_cell("print('urgent' in globals())").strip(), "False")
        self.emit("low-2", "low")
        self.emit("high-2", "high")
        wait_until(lambda: "high-2" in self.read(), 30, "the filter was not rebuilt")
        self.app.idle(self.session, timeout=60)
        self.assertNotIn("low-2", self.read())
        self.assertEqual(self.subscription()["status"], "active")

        # Without the filter every occurrence is delivered again.
        self.run_cell(
            "[sub] = await mcp.events.subscriptions()\n"
            "await mcp.events.clear_filter(sub.id)"
        )
        self.emit("low-3", "low")
        wait_until(lambda: "low-3" in self.read(), 30, "the event never came")


if __name__ == "__main__":
    unittest.main()
