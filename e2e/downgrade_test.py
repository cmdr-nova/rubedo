"""Starting the reference build on a home this checkout upgraded.

An additive difference never blocks a rollback, so an older build still opens
a home this checkout upgraded (see robot-docs/migrations.md, "Downgrades").
Only a real older build shows that. The refusal of a home that records an
unknown breaking migration is checked without a daemon: the daemon's check in
apps/albedo/test/albedo/storage/migration_test.gleam and the CLI's message in
cli/internal/localdaemon/refusal_test.go.
"""

import json
import shutil
import sqlite3
import tempfile
import time
import unittest
import urllib.error
from contextlib import closing
from pathlib import Path
from typing import Any

from harness import Daemon, Provider, operation_id, peer_daemon, text
from reference_support import run_current, run_reference

PROFILE = "downgrade"


def body(
    daemon: Daemon,
    path: str,
    payload: Any = None,
    *,
    method: str | None = None,
    headers: dict[str, str] | None = None,
) -> dict[str, Any]:
    with daemon.api(path, payload, method=method, headers=headers) as response:
        return json.load(response)


def recorded(database: Path) -> list[str]:
    with closing(sqlite3.connect(database)) as db:
        return [name for (name,) in db.execute("SELECT name FROM breaking_migrations")]


class Downgrades(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(lambda _request: text("noted"))
        self.addCleanup(self.provider.close)

    def prepare(self, daemon: Daemon) -> None:
        config = {
            "providers": {
                PROFILE: {
                    "extension": "openai",
                    "baseUrl": self.provider.url,
                    "apiKey": "fixture-key",
                    "model": "fixture-model",
                    "protocol": "responses",
                }
            },
            "active": PROFILE,
        }
        (daemon.home / "config.json").write_text(json.dumps(config))

    def converse(self, daemon: Daemon, words: str) -> str:
        session = operation_id()
        workspace = tempfile.mkdtemp(prefix="downgrade-workspace-")
        self.addCleanup(shutil.rmtree, workspace, True)
        body(
            daemon,
            f"/sessions/{session}",
            {"kind": "new", "workspace": workspace, "provider_profile": PROFILE},
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        daemon.api(
            f"/sessions/{session}/inputs/{operation_id()}",
            {"kind": "message", "text": words},
            method="PUT",
        ).close()
        deadline = time.monotonic() + 60
        while not self.said(daemon, session, "noted"):
            if time.monotonic() > deadline:
                raise AssertionError(f"session {session} never answered")
            time.sleep(0.1)
        return session

    def said(self, daemon: Daemon, session: str, words: str) -> bool:
        try:
            items = body(daemon, f"/sessions/{session}/history")["items"]
        except urllib.error.HTTPError as failure:
            if failure.code == 503:
                return False
            raise
        return any(words in json.dumps(item) for item in items)

    def test_an_older_build_opens_a_home_this_build_upgraded(self) -> None:
        daemon = peer_daemon("downgrade-older", self.prepare)
        session = self.converse(daemon, "kept across the rollback")
        # This build recorded the breaking migrations it ran; the older one
        # predates the record, so only the additive part is new to it.
        self.assertTrue(recorded(daemon.home / "albedo.sqlite"))
        upgraded_by = body(daemon, "/server")["digest"]

        daemon.restart(prepare=lambda: run_reference(daemon))

        self.assertNotEqual(body(daemon, "/server")["digest"], upgraded_by)
        self.assertTrue(self.said(daemon, session, "kept across the rollback"))
        self.assertEqual(body(daemon, f"/sessions/{session}")["id"], session)
        # The older build writes, and this build opens the home again.
        written = self.converse(daemon, "written by the older build")

        daemon.restart(prepare=lambda: run_current(daemon))

        self.assertEqual(body(daemon, "/server")["digest"], upgraded_by)
        self.assertTrue(self.said(daemon, session, "kept across the rollback"))
        self.assertTrue(self.said(daemon, written, "written by the older build"))


if __name__ == "__main__":
    unittest.main()
