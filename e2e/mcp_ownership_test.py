"""MCP stdio server processes end with the composition that owns them.

Enabling `mcp` with two local stdio servers, then disabling it, reloading
the session, forgetting the session, or stopping the daemon must terminate
both server processes. The fake server records its own pid; the tests read
that pid and check the process itself, so a close that only drops the
daemon's handle fails here. Session diagnostics expose no MCP process, so
the recorded pid is the only witness available outside the daemon.

A failed reload must keep the saved selection and the servers that are
already running: the replacement is prepared first and the old composition
is closed only after a successful swap.
"""

import json
import sqlite3
import sys
import unittest
from contextlib import closing
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    alive,
    exclusive,
    mcp_call,
    mcp_operations,
    text,
    wait_until,
)

SERVER = Path(__file__).with_name("fake_mcp_server.py")
SERVERS = ("alpha", "beta")


# exclusive: fixture configures global MCP servers and daemon environment
@exclusive
class McpOwnershipTests(unittest.TestCase):
    def setUp(self):
        def script(request):
            answered = any(
                item.get("type") == "function_call_output" for item in request["input"]
            )
            if answered:
                return text("done")
            if "alpha/echo" in mcp_operations(request):
                return mcp_call("alpha/echo", message="ping from albedo")
            return text("done")

        self.provider = Provider(script)
        self.addCleanup(self.provider.close)

        def prepare(app):
            for name in SERVERS:
                (app.root / f"control-{name}").mkdir()
            self.configure(app)

        self.app = Albedo(self.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def configure(self, app):
        servers = {}
        for name in SERVERS:
            servers[name] = {
                "type": "stdio",
                "command": sys.executable,
                "args": [str(SERVER)],
                "env": {
                    "FAKE_MCP_CONTROL": str(app.root / f"control-{name}"),
                    "FAKE_MCP_PIDFILE": str(app.root / f"pid-{name}"),
                    "FAKE_MCP_CLOSED": str(app.root / f"closed-{name}"),
                },
                "startupTimeoutMs": 20000,
            }
        path = app.home / "extensions.json"
        settings: dict[str, Any] = (
            json.loads(path.read_text())
            if path.exists()
            else {"models": {"refreshHours": 0}}
        )
        settings["mcp"] = {"servers": servers}
        path.write_text(json.dumps(settings))

    def select_mcp(self, enabled):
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

    def set_mcp(self, enabled):
        self.select_mcp(enabled)
        with self.app.api(
            f"/sessions/{self.session}/reload", {"target": "session"}
        ) as response:
            return json.load(response)

    def reload(self):
        with self.app.api(
            f"/sessions/{self.session}/reload", {"target": "session"}
        ) as response:
            return json.load(response)

    def turn(self, prompt):
        before = len(self.provider.requests)
        self.app.prompt(self.session, prompt).close()
        self.app.idle(self.session, timeout=60)
        return [entry["request"] for entry in self.provider.requests[before:]]

    def pid(self, name):
        path = self.app.root / f"pid-{name}"
        if not path.exists() or not path.read_text().strip():
            return None
        return int(path.read_text())

    def await_servers(self, previous=None):
        """Both servers' recorded pids, once each names a live process.

        `previous` holds the pids a reload replaced: a pid file still
        naming one of them means the replacement has not started yet.
        """
        previous = previous or {}

        def started():
            pids = {}
            for name in SERVERS:
                pid = self.pid(name)
                if pid is None or pid == previous.get(name) or not alive(pid):
                    return None
                pids[name] = pid
            return pids

        found = {}

        def capture():
            nonlocal found
            found = started() or {}
            return found or None

        wait_until(capture, 30, "both MCP servers did not start")
        return found

    def assert_servers_ended(self, pids):
        wait_until(
            lambda: not any(alive(pid) for pid in pids.values()),
            30,
            f"MCP server processes outlived their composition: {pids}",
        )
        for name in SERVERS:
            self.assertTrue(
                (self.app.root / f"closed-{name}").exists(),
                f"server {name} never saw its stdin close",
            )

    def enable_with_two_servers(self):
        self.assertEqual(self.set_mcp(True)["session"]["state"], "applied")
        requests = self.turn("use the mcp servers")
        self.assertEqual(mcp_operations(requests[0]), ["alpha/echo", "beta/echo"])
        return self.await_servers()

    def saved_mcp_selection(self):
        database = f"file:{self.app.home / 'albedo.sqlite'}?mode=ro"
        with closing(sqlite3.connect(database, uri=True)) as db:
            rows = db.execute(
                "SELECT enabled FROM session_extensions WHERE session=? AND name='mcp'",
                (self.session,),
            ).fetchall()
        return rows

    def test_disabling_mcp_terminates_both_stdio_servers(self):
        pids = self.enable_with_two_servers()

        self.assertEqual(self.set_mcp(False)["session"]["state"], "applied")

        self.assert_servers_ended(pids)
        requests = self.turn("the servers are gone")
        self.assertEqual(mcp_operations(requests[0]), [])

    def test_reloading_mcp_replaces_both_stdio_servers(self):
        pids = self.enable_with_two_servers()

        self.assertEqual(self.reload()["session"]["state"], "applied")
        requests = self.turn("use the reloaded servers")
        self.assertEqual(mcp_operations(requests[0]), ["alpha/echo", "beta/echo"])

        replacements = self.await_servers(previous=pids)
        self.assert_servers_ended(pids)
        for pid in replacements.values():
            self.assertTrue(alive(pid))

    def test_forgetting_the_session_terminates_both_stdio_servers(self):
        pids = self.enable_with_two_servers()

        self.assertEqual(self.app.delete_tree(self.session)["state"], "complete")

        self.assert_servers_ended(pids)

    def test_stopping_the_daemon_terminates_both_stdio_servers(self):
        pids = self.enable_with_two_servers()

        self.app.cli("daemon", "--stop")

        self.assert_servers_ended(pids)

    def test_a_failed_reload_keeps_the_selection_and_the_running_servers(self):
        pids = self.enable_with_two_servers()
        # An invalid server name fails the whole MCP preparation, so the
        # reload cannot swap in a replacement composition.
        settings_path = self.app.home / "extensions.json"
        settings = json.loads(settings_path.read_text())
        settings["mcp"]["servers"]["bad name"] = {
            "type": "stdio",
            "command": sys.executable,
            "args": [str(SERVER)],
        }
        settings_path.write_text(json.dumps(settings))

        outcome = self.reload()

        self.assertEqual(outcome["session"]["state"], "failed")
        self.assertIn(
            "MCP server name is invalid",
            json.dumps(outcome["session"]["failure"]),
        )
        # The saved desired selection is unchanged, and the servers that
        # were running still run under the same pids: the failed reload
        # did not close the composition it failed to replace.
        self.assertEqual(self.saved_mcp_selection(), [(1,)])
        self.assertEqual({name: self.pid(name) for name in SERVERS}, pids)
        for pid in pids.values():
            self.assertTrue(alive(pid))
        requests = self.turn("the old servers still answer")
        self.assertEqual(mcp_operations(requests[0]), ["alpha/echo", "beta/echo"])

        del settings["mcp"]["servers"]["bad name"]
        settings_path.write_text(json.dumps(settings))
        self.assertEqual(self.reload()["session"]["state"], "applied")
        self.await_servers(previous=pids)
        self.assert_servers_ended(pids)


if __name__ == "__main__":
    unittest.main()
