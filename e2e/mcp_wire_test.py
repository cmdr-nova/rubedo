"""Validate outgoing MCP handshake revisions and refused-overlay cleanup.

The strict server records initialize parameters and rejects non-revision values.
Both configured servers and editor overlays use the native MCP client.
"""

import json
import secrets
import subprocess
import sys
import unittest
import urllib.error
from collections.abc import Callable, Iterable
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    exclusive,
    mcp_call,
    mcp_operations,
    operation_id,
    text,
    wait_until,
)

SERVER = Path(__file__).with_name("fake_mcp_server.py")
LEGACY = {"2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"}


def records(path: Path) -> list[dict[str, Any]]:
    """The initialize params the server received, oldest first."""
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text().splitlines()]


def offered_versions(test: unittest.TestCase, path: Path) -> list[Any]:
    """The protocolVersion of every initialize, each a concrete legacy revision."""
    offered = [params.get("protocolVersion") for params in records(path)]
    test.assertTrue(offered, "the server never received an initialize")
    for version in offered:
        test.assertIn(
            version, LEGACY, f"initialize offered {version!r}, not a legacy revision"
        )
    return offered


def exited(pid: int) -> bool:
    """True once the process is gone, or a zombie that nothing will reap."""
    state = subprocess.run(
        ["ps", "-o", "stat=", "-p", str(pid)],
        capture_output=True,
        text=True,
        check=False,
    ).stdout.strip()
    return state == "" or state.startswith("Z")


def refused(
    test: unittest.TestCase, call: Callable[[], Any], status: int, code: str
) -> None:
    with test.assertRaises(urllib.error.HTTPError) as failure:
        call()
    test.assertEqual(failure.exception.code, status)
    test.assertEqual(json.load(failure.exception)["code"], code)


class ToolModel:
    """A model that calls the first MCP operation the context lists once,
    from Python, then answers. It keeps the operations it was offered and
    each cell output it was shown."""

    def __init__(self) -> None:
        self.offered: list[str] = []
        self.outputs: list[str] = []
        self.provider = Provider(self.answer)

    def answer(self, request: dict[str, Any]) -> Reply:
        outputs = [
            item
            for item in request["input"]
            if item.get("type") == "function_call_output"
        ]
        if outputs:
            self.outputs.append(outputs[-1]["output"])
            return text("done")
        self.offered = mcp_operations(request)
        if not self.offered:
            return text("no mcp tools")
        return mcp_call(self.offered[0], message="wire check")


# exclusive: configured servers live in extensions.json, and the strict flags
# come from the daemon's environment, both global to the daemon
@exclusive
class McpWireConfiguredTests(unittest.TestCase):
    def setUp(self) -> None:
        self.model = ToolModel()
        self.addCleanup(self.model.provider.close)
        self.record: Any = None

        def prepare(app: Albedo) -> None:
            self.record = app.workspace / "initialize.jsonl"
            app.env.update(
                ALBEDO_MCP_STRICT="1",
                ALBEDO_MCP_RECORD=str(self.record),
            )

        self.app = Albedo(self.model.provider, protocol="responses", prepare=prepare)
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def configure(self) -> None:
        """One strict stdio server named fake, with no protocolVersion."""
        path = self.app.home / "extensions.json"
        settings = json.loads(path.read_text()) if path.exists() else {}
        settings["mcp"] = {
            "servers": {
                "fake": {
                    "type": "stdio",
                    "command": sys.executable,
                    "args": [str(SERVER)],
                    "env": {
                        "FAKE_MCP_STRICT": {"env": "ALBEDO_MCP_STRICT"},
                        "FAKE_MCP_RECORD": {"env": "ALBEDO_MCP_RECORD"},
                    },
                    "startupTimeoutMs": 20000,
                }
            }
        }
        path.write_text(json.dumps(settings))

    def select_mcp(self, enabled: bool) -> dict[str, Any]:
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

    def turn(self) -> None:
        self.app.prompt(self.session, "use the server").close()
        wait_until(
            lambda: self.model.provider.requests,
            60,
            "the model never saw the turn",
        )
        self.app.idle(self.session, timeout=60)

    def test_a_server_with_no_pinned_version_is_offered_a_real_revision(self) -> None:
        self.configure()
        self.assertEqual(self.select_mcp(True)["session"]["state"], "applied")
        self.turn()
        offered_versions(self, self.record)
        self.assertEqual(self.model.offered, ["fake/echo"])
        self.assertTrue(self.model.outputs, "the tool never ran")
        self.assertIn("wire check", self.model.outputs[-1])


class EditorClient:
    """The ACP creation and read routes, as one editor sends them."""

    def __init__(self, app: Albedo) -> None:
        self.app = app
        self.token = secrets.token_urlsafe(32)

    def server(self, name: str, **env: str) -> dict[str, Any]:
        """An editor stdio server; the strict flag is always on."""
        values = {"FAKE_MCP_STRICT": "1", **env}
        return {
            "name": name,
            "command": sys.executable,
            "args": [str(SERVER)],
            "env": [{"name": key, "value": value} for key, value in values.items()],
        }

    def headers(self, extra: dict[str, str] | None = None) -> dict[str, str]:
        return {"Albedo-Attachment-Token": self.token, **(extra or {})}

    def create(
        self, session_id: str, servers: Iterable[dict[str, Any]]
    ) -> dict[str, Any]:
        with self.app.api(
            f"/sessions/{session_id}",
            {
                "kind": "acp",
                "workspace": str(self.app.workspace),
                "mcp_servers": list(servers),
            },
            method="PUT",
            headers=self.headers({"If-None-Match": "*"}),
        ) as response:
            return json.load(response)

    def read(self, session_id: str) -> dict[str, Any]:
        with self.app.api(f"/sessions/{session_id}?tail=0") as response:
            return json.load(response)


# Refusal ends before any turn, so the overlay's session can share the daemon.
class McpWireOverlayCleanupTests(unittest.TestCase):
    def setUp(self) -> None:
        self.app = Albedo()
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.editor = EditorClient(self.app)

    def test_a_strict_overlay_server_that_refuses_initialize_leaves_nothing_running(
        self,
    ) -> None:
        pidfile = self.app.workspace / "refused.pid"
        session_id = operation_id()
        refused(
            self,
            lambda: self.editor.create(
                session_id,
                [
                    self.editor.server(
                        "strict",
                        FAKE_MCP_REFUSE_INITIALIZE="1",
                        FAKE_MCP_PIDFILE=str(pidfile),
                    )
                ],
            ),
            409,
            "mcp_overlay_failed",
        )
        refused(
            self,
            lambda: self.editor.read(session_id),
            404,
            "session_not_found",
        )
        pid = int(pidfile.read_text())
        wait_until(
            lambda: exited(pid),
            15,
            f"the refused overlay server (pid {pid}) is still running",
        )


if __name__ == "__main__":
    unittest.main()
