"""Every secret lives in creds.json, and only the daemon reads or writes it.

A boot moves secrets still kept in auth.json, mcp-credentials.json or a
config.json profile into creds.json. The transform itself is checked in
packages/albedo_sdk/test/albedo_sdk/account_migration_test.gleam; only a real
daemon boot shows it wired into startup, with its backups and notices, and the
moved key proving itself in the request the provider receives.
"""

import json
import stat
import unittest
from collections.abc import Callable
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, exclusive, text


class CredentialsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(lambda _request: text("ok"))
        self.addCleanup(self.provider.close)

    def app_for(self, prepare: Callable[[Albedo], Any] | None = None) -> Albedo:
        app = Albedo(self.provider, prepare=prepare)
        app.__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        return app

    def authorization(self, app: Albedo) -> str | None:
        """The Authorization header of a turn on the active profile."""
        start = len(self.provider.requests)
        session = app.session()
        app.prompt(session, "which key").close()
        app.idle(session)
        return self.provider.requests[start:][-1]["authorization"]

    # exclusive: restarts the daemon to migrate global credential files
    @exclusive
    def test_a_boot_moves_every_secret_into_creds_json(self) -> None:
        app = self.app_for()
        # Written while the daemon runs, so the restart below is what moves them.
        for name, content in {
            "auth.json": {"anthropic": [{"type": "oauth", "access": "old-access"}]},
            "mcp-credentials.json": {"servers": {"docs": {"bearerToken": "old-token"}}},
        }.items():
            (app.home / name).write_text(json.dumps(content))
            (app.home / name).chmod(0o600)
        config = json.loads((app.home / "config.json").read_text())
        config["providers"][app.profile]["apiKey"] = "fixture-key"
        (app.home / "config.json").write_text(json.dumps(config))
        app.restart()
        creds = json.loads((app.home / "creds.json").read_text())
        anthropic = creds["accounts"]["anthropic"]
        anthropic = anthropic[0] if isinstance(anthropic, list) else anthropic
        self.assertEqual(anthropic["access"], "old-access")
        self.assertEqual(creds["mcp"]["docs"], {"bearerToken": "old-token"})
        accounts = creds["accounts"]["openai"]
        accounts = accounts if isinstance(accounts, list) else [accounts]
        key = next(value for value in accounts if value["apiKey"] == "fixture-key")
        self.assertNotIn(app.profile, creds["providers"])
        self.assertEqual(stat.S_IMODE((app.home / "creds.json").stat().st_mode), 0o600)
        config = json.loads((app.home / "config.json").read_text())
        self.assertNotIn("apiKey", config["providers"][app.profile])
        self.assertEqual(
            config["providers"][app.profile]["accountId"], key["_albedo_account_id"]
        )
        self.assertFalse((app.home / "auth.json").exists())
        self.assertFalse((app.home / "mcp-credentials.json").exists())
        backups = {path.name.split("-before-creds-")[0] for path in self.backups(app)}
        self.assertEqual(backups, {"auth.json", "mcp-credentials.json", "config.json"})
        with app.api("/server") as response:
            notices = json.load(response)["notices"]
        migrated = " ".join(
            notice["message"] for notice in notices if notice["kind"] == "migration"
        )
        for name in ("auth.json", "mcp-credentials.json", "config.json"):
            self.assertIn(name, migrated)
        self.assertNotIn("old-access", migrated)
        self.assertNotIn("old-token", migrated)
        # Not even their owner reads them without a chmod first.
        self.assertEqual(
            {stat.S_IMODE(path.stat().st_mode) for path in self.backups(app)}, {0}
        )
        # The moved key still reaches the provider.
        self.assertEqual(self.authorization(app), "Bearer fixture-key")

    def backups(self, app: Albedo) -> list[Path]:
        return list((app.home / "backups").glob("*-before-creds-*"))
