"""Provider timeouts: a real socket that stalls after its headers is classified
as a call the provider accepted, retried once, and recorded as such.

Catches: a silent model (thinking past the budget, billed the whole time) being
re-sent through the whole retry ladder, the error that reaches the user not
saying what happened, and request rows that cannot tell a dead connection from a
silent model. The ladder itself, given each attempt's error, is checked in
apps/albedo/test/albedo/model_loop/retry_stream_test.gleam; only the socket's
classification and the rows need the daemon.
"""

import json
import unittest
from typing import Any

from harness import Albedo, Provider, Reply, exclusive_class

BUDGET_MS = "1000"


def capped(app: Albedo) -> None:
    app.env["ALBEDO_PROVIDER_TIMEOUT_MS"] = BUDGET_MS
    app.env["ALBEDO_TEST_TIME_SCALE"] = "100"


@exclusive_class
class ProviderTimeoutTest(unittest.TestCase):
    def run_turn(
        self, reply: Reply
    ) -> tuple[Provider, list[dict[str, Any]], list[str]]:
        provider = Provider(lambda _request: reply)
        with Albedo(provider, protocol="responses", prepare=capped) as app:
            session = app.session(name="provider timeout test")
            app.prompt(session, "think hard").close()
            snapshot = app.idle(session, timeout=90)
            with app.api(f"/sessions/{session}/requests") as response:
                rows = json.load(response)["items"]
        errors = [
            line["text"]
            for line in snapshot["activity"]["lines"]
            if line["kind"] == "error"
        ]
        return provider, rows, errors

    def test_a_model_silent_after_its_headers_is_retried_once(self) -> None:
        provider, rows, errors = self.run_turn(Reply("text", "never", hang=True))
        self.assertEqual(len(provider.requests), 2)
        attempts = [
            {
                key: row.get(key)
                for key in (
                    "kind",
                    "outcome",
                    "http_status",
                    "failure",
                    "first_byte_ms",
                    "stream",
                    "started_at",
                    "ended_at",
                )
            }
            for row in rows
        ]
        self.assertEqual(len(rows), 2, json.dumps(attempts, indent=1))
        for row in rows:
            self.assertEqual(row["outcome"], "failed")
            self.assertEqual(
                row["failure"]["detail"],
                "Timeout awaiting the first event after 1000 ms",
            )
            self.assertIsNotNone(row["first_byte_ms"])
            self.assertEqual(row["stream"]["events"], 0)
            self.assertIsNone(row["stream"]["first_event_ms"])
        self.assertEqual(
            errors,
            [
                (
                    "fixture-model produced no output for 1 s after the provider "
                    "accepted"
                    " the request; it may be thinking past the timeout. Try a lower"
                    " effort, or retry"
                )
            ],
        )


if __name__ == "__main__":
    unittest.main()
