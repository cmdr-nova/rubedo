"""Quota readings land raw for every account the poller can see.

The daemon-wide poller maps every account it can see — an OAuth account from
creds.json, an API-key profile whose base url names a feed — onto provide-usage
credentials, records each report as it came, and heals Antigravity's limit
marks from it. That wiring is visible only from outside: the usage core is a
fake executable answering the `usage advance -` envelope (the real one needs
accounts), pointed at by ALBEDO_USAGE_CORE with short poll settings.

The schedule itself (cadence, backoff, one poll per account at a time, a
removed account's last poll) is quota_schedule_test's, and reading history
back is quota_history_test's.
"""

import json
import os
import stat
import tempfile
import time
import unittest
import urllib.error
from collections.abc import Callable
from datetime import datetime
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, exclusive, text


def milliseconds(timestamp: str) -> int:
    return round(
        datetime.fromisoformat(timestamp.replace("Z", "+00:00")).timestamp() * 1000
    )


# The busy cadence must stay distinguishable from the ordinary one, and the
# first failure backoff waits 2x the ordinary cadence, which sets the length.
# How the backoff grows and where it stops is
# apps/albedo/test/albedo/accounts/quota_test.gleam.
POLL_SECONDS = 2
BUSY_SECONDS = 1

FAKE_USAGE = """#!/usr/bin/env python3
# Fake usage-core: one `advance -` envelope line in, one report line out. Each
# account is answered immediately, so one poll is one process. The provider in
# the envelope picks the script: anthropic is ordinary (5 percent), hyper is
# busy (85 percent, resetting soon), deepseek fails (an error report is data,
# not a driver failure). The happy path touches no file, so nothing can make
# it exit 1; anything unexpected is logged to fake-error.txt and answered as
# an error report rather than crashing, which the driver would report as the
# CLI itself failing.
import json, os, sys, time, traceback

ERRORS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fake-error.txt")
RECOVERED = os.path.join(os.path.dirname(os.path.abspath(__file__)), "recovered")

def report_for(provider, credential):
    if provider == "anthropic" and credential.get("accountId") in {
        "retired-account", "replacement-account",
    }:
        if credential["accountId"] == "retired-account":
            root = os.path.dirname(os.path.abspath(__file__))
            open(os.path.join(root, "retired-started"), "a").close()
            deadline = time.monotonic() + 20
            while not os.path.exists(os.path.join(root, "release-retired")):
                if time.monotonic() > deadline:
                    raise TimeoutError("test did not release the retired account")
                time.sleep(0.02)
        return {"limits": [{"id": "weekly", "label": "Weekly usage",
                            "usedPercent": 85, "status": "ok"}]}
    if provider == "anthropic" and credential.get("accountId") == "recovering-account":
        # Fails its first poll, then answers for good. A failure with no limits
        # is filed under the empty limit id, which a later success never reuses.
        if not os.path.exists(RECOVERED):
            open(RECOVERED, "w").close()
            return {"error": "the fixture key failed once"}
        return {"limits": [{"id": "weekly", "label": "Weekly usage", "usedPercent": 7,
                            "windowLabel": "7 days", "status": "ok"}]}
    if provider == "anthropic":
        return {"planType": "pro",
                "limits": [{"id": "weekly", "label": "Weekly usage",
                            "usedPercent": 5, "windowLabel": "7 days",
                            "status": "ok"}]}
    if provider == "google-antigravity":
        now_ms = int(time.time() * 1000)
        return {
            "limits": [
                {
                    "id": "gemini",
                    "label": "Gemini",
                    "usedPercent": 65,
                    "windowLabel": "1 hour",
                    "windowSeconds": 3600,
                    "resetsAt": now_ms + 3600000,
                    "status": "ok",
                },
                {
                    "id": "claude",
                    "label": "Claude",
                    "usedPercent": 100,
                    "windowLabel": "6 days",
                    "windowSeconds": 518400,
                    "resetsAt": int(os.environ["QUOTA_FIXTURE_CLAUDE_RESET"]),
                    "status": "exceeded",
                },
                {
                    "id": "gpt-oss",
                    "label": "GPT-OSS",
                    "usedPercent": 100,
                    "windowLabel": "6 days",
                    "windowSeconds": 518400,
                    "resetsAt": int(os.environ["QUOTA_FIXTURE_GPT_OSS_RESET"]),
                    "status": "exceeded",
                },
            ]
        }
    if provider == "opencode-go":
        return {
            "limits": [
                {
                    "id": "rolling",
                    "label": "5h rolling",
                    "usedPercent": 42,
                    "windowLabel": "5 hours",
                    "windowSeconds": 18000,
                    "status": "ok",
                }
            ]
        }
    if provider == "deepseek":
        return {"error": "the fixture deepseek key has no quota"}
    return {"limits": [{"id": "primary", "label": "Primary", "usedPercent": 85,
                        "windowLabel": "1 hour", "windowSeconds": 3600,
                        "resetsAt": int(time.time() * 1000) + 600000,
                        "status": "ok"}]}

try:
    line = sys.stdin.readline()
    envelope = json.loads(line)
    report = report_for(envelope["provider"], envelope.get("credential", {}))
    print(json.dumps({"report": report}))
except Exception:
    # A bad envelope lands here too: record it and answer an error report, so
    # the failure shows up as a reading rather than as an exit-1 crash.
    try:
        with open(ERRORS, "a") as errors:
            errors.write(traceback.format_exc())
    except Exception:
        pass
    print(json.dumps({"report": {"error": "the fake usage core failed"}}))
"""


# exclusive: configures global quota cadence, credentials, and usage-core environment
@exclusive
class QuotaTests(unittest.TestCase):
    def setUp(self) -> None:
        self.claude_reset = int(time.time() * 1000) + 518_400_000
        self.gpt_oss_reset = self.claude_reset - 999_000
        self.provider = Provider(lambda _request: text("ok"))
        self.addCleanup(self.provider.close)
        self.core = tempfile.TemporaryDirectory(prefix="quota-core-")
        self.addCleanup(self.core.cleanup)
        self.usage = os.path.join(self.core.name, "usage")
        with Path(self.usage).open("w") as out:
            out.write(FAKE_USAGE)
        os.chmod(self.usage, os.stat(self.usage).st_mode | stat.S_IEXEC)

        def prepare(app: Albedo) -> None:
            app.env["ALBEDO_TEST_TIME_SCALE"] = "100"
            # The poller resolves the core through the daemon's environment.
            app.env["ALBEDO_USAGE_CORE"] = self.usage
            app.env["QUOTA_FIXTURE_CLAUDE_RESET"] = str(self.claude_reset)
            app.env["QUOTA_FIXTURE_GPT_OSS_RESET"] = str(self.gpt_oss_reset)
            app.write_extensions(
                {
                    "quota": {
                        "pollSeconds": POLL_SECONDS,
                        "busyPollSeconds": BUSY_SECONDS,
                    }
                }
            )
            app.store_secrets(
                "accounts",
                {
                    "anthropic": [
                        {
                            "type": "oauth",
                            "access": "fixture-anthropic-access",
                            "refresh": "fixture-anthropic-refresh",
                            "expires": int(time.time() * 1000) + 3600000,
                            "accountId": "fixture-account",
                        },
                        {
                            "type": "oauth",
                            "access": "fixture-recovering-access",
                            "refresh": "fixture-recovering-refresh",
                            "expires": int(time.time() * 1000) + 3600000,
                            "accountId": "recovering-account",
                        },
                    ],
                    "google-antigravity": [
                        {
                            "type": "oauth",
                            "access": "fixture-antigravity-access",
                            "refresh": "fixture-antigravity-refresh",
                            "expires": int(time.time() * 1000) + 3600000,
                            "projectId": "fixture-project",
                            "email": "antigravity@example.com",
                            # A 429 left this days-long Gemini mark behind; the
                            # fake reports Gemini at 65 percent on a one-hour
                            # window, so the poll has to drop it.
                            "limitedMeters": {
                                "gemini": self.claude_reset,
                                "omitted": int(time.time() * 1000) + 3_600_000,
                                "expired": int(time.time() * 1000) - 1,
                            },
                            "extension_metadata": {"keep": True},
                            "limitedUntil": self.claude_reset,
                        }
                    ],
                },
            )

        self.app = Albedo(
            self.provider,
            providers={
                "fixture": {
                    "baseUrl": self.provider.url,
                    "apiKey": "fixture-key",
                    "model": "fixture-model",
                    "protocol": "chat_completions",
                },
                "charm-hyper": {
                    "baseUrl": "https://hyper.charm.land/v1",
                    "apiKey": "fixture-hyper-key",
                    "model": "fixture-model",
                    "protocol": "chat_completions",
                },
                "deepseek-fixture": {
                    "baseUrl": "https://api.deepseek.com/v1",
                    "apiKey": "fixture-deepseek-key",
                    "model": "fixture-model",
                    "protocol": "chat_completions",
                },
                "opencode-go-fixture": {
                    "extension": "opencode-go",
                    "baseUrl": "https://opencode.ai/inference/go/v1",
                    "apiKey": "fixture-opencode-go-key",
                    "model": "glm-5.3-flash",
                    "protocol": "chat_completions",
                },
            },
            prepare=prepare,
        )
        # The daemon boots with the fake core once prepare has named it, so
        # its cadence starts here.
        self.since = time.time() * 1000
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def readings(self) -> list[dict[str, Any]]:
        with self.app.api("/server") as response:
            return json.load(response)["quota"]

    def samples(self) -> list[dict[str, Any]]:
        """Every stored sample, newest first, through the history pages."""
        rows: list[dict[str, Any]] = []
        token: str | None = None
        while len(rows) < 1000:
            query = "&next=" + token if token else ""
            with self.app.api(
                f"/server?include=quota_history&limit=200{query}"
            ) as response:
                page = json.load(response)["quota_history"]
            rows.extend(page["items"])
            if page["next"] is None:
                break
            token = page["next"]
        return rows

    def observed(self, account: str) -> list[int]:
        """One timestamp per poll of one account since the boot, oldest first."""
        return sorted(
            {
                milliseconds(row["observed_at"])
                for row in self.samples()
                if row["account_id"] == account
                and milliseconds(row["observed_at"]) > self.since
            }
        )

    def fake_errors(self) -> str:
        try:
            with (Path(self.core.name) / "fake-error.txt").open() as errors:
                return errors.read()
        except FileNotFoundError:
            return ""

    def wait_for(
        self, condition: Callable[[], object], timeout: float, message: str
    ) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if condition():
                return
            time.sleep(0.25)
        self.fail(message)

    def test_readings_land_raw_heal_marks_and_poll_again(self) -> None:
        # Readings land for every account: the OAuth account from creds.json,
        # the hyper-charm profile, and the deepseek profile.
        wanted = {
            ("anthropic", "weekly"),
            ("hyper", "primary"),
            ("opencode-go", "rolling"),
            ("deepseek", ""),
            ("google-antigravity", "gemini"),
            ("google-antigravity", "claude"),
            ("google-antigravity", "gpt-oss"),
        }
        reading = {}
        deadline = time.monotonic() + 40
        while time.monotonic() < deadline:
            reading = {(r["provider"], r["limit_id"]): r for r in self.readings()}
            if wanted.issubset(reading):
                break
            time.sleep(0.25)
        else:
            self.fail(
                "quota readings did not land: "
                + json.dumps(self.readings())
                + self.fake_errors()
            )
        opencode_go = reading[("opencode-go", "rolling")]
        self.assertEqual(opencode_go["account_id"], "opencode-go-fixture")
        self.assertEqual(opencode_go["used_percent"], 42.0)
        self.assertEqual(opencode_go["window_seconds"], 18000)
        hyper = reading[("hyper", "primary")]
        self.assertEqual(hyper["account_id"], "charm-hyper")
        self.assertEqual(hyper["used_percent"], 85.0)
        self.assertEqual(hyper["window_seconds"], 3600)
        self.assertGreater(milliseconds(hyper["resets_at"]), int(time.time() * 1000))
        self.assertEqual(hyper["status"], "ok")
        self.assertEqual(hyper["source"], "poll")
        anthropic = reading[("anthropic", "weekly")]
        self.assertEqual(anthropic["account_id"], "fixture-account")
        self.assertEqual(anthropic["used_percent"], 5.0)
        # The report plan and each limit's window label are readings too, kept
        # exactly as reported; where the report had neither, they stay null.
        self.assertEqual(anthropic["plan"], "pro")
        self.assertEqual(anthropic["window_label"], "7 days")
        self.assertIsNone(hyper["plan"])
        self.assertEqual(hyper["window_label"], "1 hour")
        # A failed report is recorded as a reading too, error and all; a
        # missing percentage stays unknown rather than becoming zero.
        deepseek = reading[("deepseek", "")]
        self.assertEqual(set(deepseek["error"]), {"code", "detail"})
        self.assertEqual(deepseek["error"]["code"], "quota_failed")
        self.assertIn("no quota", deepseek["error"]["detail"])
        self.assertLessEqual(len(deepseek["error"]["detail"]), 4096)
        self.assertIsNone(deepseek["used_percent"])
        self.assertIsNone(deepseek["plan"])

        # Google Antigravity readings for all three model-family meters
        gemini = reading[("google-antigravity", "gemini")]
        self.assertEqual(gemini["account_id"], "antigravity@example.com")
        self.assertEqual(gemini["used_percent"], 65.0)
        self.assertEqual(gemini["window_label"], "1 hour")
        self.assertEqual(gemini["window_seconds"], 3600)
        self.assertEqual(gemini["status"], "ok")

        claude = reading[("google-antigravity", "claude")]
        self.assertEqual(claude["account_id"], "antigravity@example.com")
        self.assertEqual(claude["used_percent"], 100.0)
        self.assertEqual(claude["window_label"], "6 days")
        self.assertEqual(claude["window_seconds"], 518400)
        self.assertEqual(claude["status"], "exceeded")

        gpt_oss = reading[("google-antigravity", "gpt-oss")]
        self.assertEqual(gpt_oss["account_id"], "antigravity@example.com")
        self.assertEqual(gpt_oss["used_percent"], 100.0)
        self.assertEqual(gpt_oss["window_label"], "6 days")
        self.assertEqual(gpt_oss["window_seconds"], 518400)
        self.assertEqual(gpt_oss["status"], "exceeded")

        # The poll reconciles every mark it can speak to: the legacy
        # limitedUntil is re-keyed onto the meter whose reset it matched, a
        # meter the report puts at 100 percent is marked until the reset it
        # names, and a mark the report has superseded is dropped. Gemini read
        # 65 percent on a one-hour window here, so the days-long mark a 429
        # left behind has to go.
        creds_path = self.app.home / "creds.json"

        def meters() -> dict[str, Any]:
            if not creds_path.exists():
                return {}
            data = (
                json.loads(creds_path.read_text())
                .get("accounts", {})
                .get("google-antigravity", [])
            )
            # One account is stored as an object, several as an array.
            if isinstance(data, dict):
                return data
            return data[0] if data else {}

        def reconciled() -> bool:
            account = meters()
            return (
                "limitedUntil" not in account
                and "gemini" not in account.get("limitedMeters", {})
                and "gpt-oss" in account.get("limitedMeters", {})
            )

        self.wait_for(
            reconciled,
            15,
            "the poll did not reconcile the account's marks: " + json.dumps(meters()),
        )
        creds = meters()
        self.assertIn("omitted", creds["limitedMeters"])
        self.assertNotIn("expired", creds["limitedMeters"])
        self.assertEqual(creds["extension_metadata"], {"keep": True})
        self.assertNotIn("limitedUntil", creds)
        self.assertEqual(creds["limitedMeters"]["claude"], self.claude_reset)
        # Only the poll could mark gpt-oss: no legacy mark and no 429 named it.
        self.assertEqual(creds["limitedMeters"]["gpt-oss"], self.gpt_oss_reset)

        # The poller keeps polling: a second reading of the busy account
        # arrives on the schedule the poller set itself. Its cadence, backoff
        # and retirement rules are quota_schedule_test's.
        self.wait_for(
            lambda: len(self.observed("charm-hyper")) >= 2,
            30,
            "the busy account was never polled again: " + self.fake_errors(),
        )
        self.assertEqual(self.fake_errors(), "")

        # History pages through the server's signed continuation, which is
        # bound to the filter it was issued for. Paging and filtering are
        # quota_history_test's.
        hyper_filter = (
            "quota_provider=hyper&quota_account=charm-hyper&quota_limit=primary"
        )
        with self.app.api(
            f"/server?include=quota_history&limit=1&{hyper_filter}"
        ) as response:
            token = json.load(response)["quota_history"]["next"]
        self.assertIsNotNone(token)
        with self.app.api(
            f"/server?include=quota_history&limit=1&{hyper_filter}&next={token}"
        ) as response:
            self.assertEqual(len(json.load(response)["quota_history"]["items"]), 1)
        anthropic_filter = (
            "quota_provider=anthropic&quota_account=fixture-account&quota_limit=weekly"
        )
        with self.assertRaises(urllib.error.HTTPError) as cm:
            self.app.api(
                f"/server?include=quota_history&limit=1&{anthropic_filter}&next={token}"
            )
        self.assertEqual(cm.exception.code, 400)
