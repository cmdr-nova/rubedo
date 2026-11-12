"""Drive Antigravity's real adapter, signed replay and conditional HTTP resend.

Only native network destinations change in a private sealed test snapshot.
Fake signatures check preservation, not Google's signature validation or OAuth.
"""

from contextlib import closing
import json
import sqlite3
import unittest
from typing import Any

import antigravity_support as offline
from harness import Albedo, Provider, Reply, error, exclusive, python, text, wait_until
from provider_events import antigravity_events

CODE = "print(6 * 7)"


def parts(record: dict[str, Any]) -> list[dict[str, Any]]:
    return [
        part
        for content in record["request"]["request"]["contents"]
        for part in content["parts"]
    ]


@exclusive
class AntigravityTests(unittest.TestCase):
    def start(
        self, replies: list[Reply], *, model: str = offline.CLAUDE
    ) -> tuple[Albedo, Provider]:
        provider = Provider(lambda _: replies)
        provider.title_script = lambda request: text("Arithmetic")
        self.addCleanup(provider.close)
        app = Albedo(
            provider,
            providers={
                "ag": {
                    "extension": "antigravity",
                    "model": model,
                    "protocol": "chat_completions",
                    **({"effort": "low"} if model == offline.CLAUDE else {}),
                }
            },
            prepare=lambda app: offline.prepare(app, provider),
        )
        app.__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        return app, provider

    def turn(
        self, app: Albedo, session: str, message: str = "calculate"
    ) -> dict[str, Any]:
        app.prompt(session, message).close()
        state = app.idle(session)
        self.assertFalse(
            [line for line in state["activity"]["lines"] if line["kind"] == "error"],
            state,
        )
        return state

    def high_effort(self, app: Albedo, session: str) -> None:
        route = f"/sessions/{session}?view=configuration"
        with app.api(route) as response:
            response.read()
            etag = response.headers["ETag"]
        with app.api(
            route, {"effort": "high"}, method="PATCH", headers={"If-Match": etag}
        ) as response:
            response.read()

    def test_tool_turn_replays_signed_parts_after_restart(self) -> None:
        events = list(antigravity_events(text("the answer is 42"), "{}", "unused", 20))
        events[-1]["response"]["usageMetadata"] = {
            "promptTokenCount": 1200,
            "candidatesTokenCount": 34,
            "thoughtsTokenCount": 7,
            "cachedContentTokenCount": 900,
            "totalTokenCount": 1241,
            "cost": 999,
        }
        app, provider = self.start(
            [
                python(CODE, reasoning="multiply first"),
                Reply("text", events=events),
                text("still 42"),
            ],
            model=offline.GEMINI,
        )
        session = app.session()
        state = self.turn(app, session)
        shown = [(line["kind"], line["text"]) for line in state["activity"]["lines"]]
        self.assertIn(("thinking", "multiply first"), shown)
        self.assertIn(("assistant", "the answer is 42"), shown)
        self.assertFalse(
            any(
                kind == "assistant" and "multiply first" in value
                for kind, value in shown
            )
        )
        wait_until(
            lambda: len(provider.title_requests) == 1, 10, "title request missing"
        )
        wait_until(
            lambda: self.session_name(app, session) == "Arithmetic",
            10,
            "title not applied",
        )
        self.assertEqual(len(provider.requests), 2)
        first = provider.requests[0]
        self.assertEqual(first["model"], offline.GEMINI)
        self.assertEqual(first["authorization"], "Bearer " + offline.TOKEN)
        self.assertTrue(
            first["path"].endswith("/v1internal:streamGenerateContent?alt=sse")
        )
        self.assertEqual(first["request"]["project"], "fixture-project")
        self.assertEqual(first["request"]["requestType"], "agent")
        declarations = first["request"]["request"]["tools"][0]["functionDeclarations"]
        self.assertIn("python", [tool["name"] for tool in declarations])
        replay = parts(provider.requests[1])
        signed = [part for part in replay if "functionCall" in part]
        self.assertEqual(signed[0]["thoughtSignature"], offline.SIGNATURE)
        self.assertTrue(
            any("42" in json.dumps(part.get("functionResponse", {})) for part in replay)
        )
        history = app.history(session)
        self.assertIn("multiply first", json.dumps(history))
        self.assertIn("the answer is 42", json.dumps(history))
        with app.api(f"/sessions/{session}/context?view=requests") as response:
            rows = [
                row for row in json.load(response)["items"] if row["kind"] == "turn"
            ]
        final = rows[-1]
        self.assertEqual(final["provider_profile"], "ag")
        self.assertEqual(final["account_id"], "fixture@example.invalid")
        self.assertEqual(final["provider"], "chat_completions:" + offline.ENDPOINT)
        for field, expected in [
            ("prompt_tokens", 1200),
            ("completion_tokens", 41),
            ("cached_tokens", 900),
            ("reasoning_tokens", 7),
            ("total_tokens", 1241),
        ]:
            self.assertEqual(final[field]["observed"], expected, field)
        self.assertEqual(
            (final["response_id"], final["model_version"], final["trace_id"]),
            ("fixture-response", "fixture-served", "fixture-trace"),
        )
        with closing(
            sqlite3.connect(f"file:{app.home / 'albedo.sqlite'}?mode=ro", uri=True)
        ) as db:
            self.assertEqual(
                db.execute(
                    "SELECT DISTINCT cost FROM provider_requests WHERE session=?",
                    (session,),
                ).fetchall(),
                [(None,)],
            )
        app.restart()
        self.turn(app, session, "again")
        self.assertEqual(len(provider.requests), 3)
        replayed = [
            part for part in parts(provider.requests[2]) if "functionCall" in part
        ]
        self.assertEqual(replayed, signed)
        self.assertEqual(len(provider.title_requests), 1)

    def session_name(self, app: Albedo, session: str) -> str:
        with app.api(f"/sessions/{session}?tail=0") as response:
            return json.load(response)["name"]

    def test_cross_effort_signature_refusal_resends_once_portably(self) -> None:
        app, provider = self.start(
            [
                python(CODE, reasoning="signed thought"),
                text("42"),
                error(400, "invalid thought signature"),
                text("portable retry accepted"),
            ]
        )
        session = app.session(name="signature fallback")
        self.turn(app, session)
        self.high_effort(app, session)
        self.turn(app, session, "use high effort")
        self.assertEqual(len(provider.requests), 4)
        first, retry = provider.requests[2:]
        self.assertEqual(first["model"], offline.CLAUDE + "-high")
        self.assertEqual(retry["model"], first["model"])
        self.assertTrue(
            any(
                part.get("thoughtSignature") == offline.SIGNATURE
                for part in parts(first)
            )
        )
        self.assertFalse(any("thoughtSignature" in part for part in parts(retry)))
        self.assertTrue(any("functionCall" in part for part in parts(retry)))
        self.assertTrue(
            any(
                "42" in json.dumps(part.get("functionResponse", {}))
                for part in parts(retry)
            )
        )
        self.assertEqual(retry["authorization"], first["authorization"])

    def test_same_variant_signature_refusal_does_not_resend(self) -> None:
        app, provider = self.start(
            [python(CODE), text("42"), error(400, "invalid thought signature")]
        )
        session = app.session(name="same variant")
        self.turn(app, session)
        app.prompt(session, "refuse this request").close()
        state = app.idle(session)
        self.assertEqual(len(provider.requests), 3)
        self.assertIn("invalid thought signature", json.dumps(state))

    def test_unrelated_refusal_does_not_resend(self) -> None:
        app, provider = self.start(
            [python(CODE), text("42"), error(400, "invalid request")]
        )
        session = app.session(name="unrelated refusal")
        self.turn(app, session)
        self.high_effort(app, session)
        app.prompt(session, "refuse this request").close()
        state = app.idle(session)
        self.assertEqual(len(provider.requests), 3)
        self.assertIn("invalid request", json.dumps(state))

    def test_portable_retry_refusal_stops_after_two_attempts(self) -> None:
        app, provider = self.start(
            [
                python(CODE),
                text("42"),
                error(400, "invalid thought signature"),
                error(400, "invalid thought signature"),
            ]
        )
        session = app.session(name="refused retry")
        self.turn(app, session)
        self.high_effort(app, session)
        app.prompt(session, "refuse both attempts").close()
        state = app.idle(session)
        self.assertEqual(len(provider.requests), 4)
        self.assertIn("invalid thought signature", json.dumps(state))

    def saved_account(self, app: Albedo) -> dict[str, Any]:
        saved = json.loads((app.home / "creds.json").read_text())["accounts"][
            "google-antigravity"
        ]
        return saved if isinstance(saved, dict) else saved[0]

    def test_quota_without_model_marks_the_requested_claude_meter(self) -> None:
        app, _ = self.start([offline.limit_response([{"reason": "QUOTA_EXHAUSTED"}])])
        session = app.session(name="quota fallback")
        app.prompt(session, "quota response").close()
        app.idle(session)
        account = self.saved_account(app)
        self.assertEqual(set(account["limitedMeters"]), {"claude"})
        self.assertGreater(account["limitedMeters"]["claude"], 0)
        self.assertNotIn("limitedUntil", account)
        self.assertEqual(account["extension_metadata"], {"keep": True})
        self.assertEqual(account["access"], offline.TOKEN)

    def retry_without_marks(self, failure: Reply) -> None:
        app, provider = self.start([failure, text("recovered")])
        self.turn(app, app.session(name="no account mark"))
        self.assertGreaterEqual(len(provider.requests), 2)
        account = self.saved_account(app)
        self.assertNotIn("limitedMeters", account)
        self.assertNotIn("limitedUntil", account)
        self.assertEqual(account["extension_metadata"], {"keep": True})

    def test_capacity_response_retries_without_marking_the_account(self) -> None:
        self.retry_without_marks(
            offline.limit_response([{"reason": "MODEL_CAPACITY_EXHAUSTED"}])
        )

    def test_malformed_details_retry_without_marking_the_account(self) -> None:
        self.retry_without_marks(offline.limit_response(None))

    def test_interrupt_cancels_the_provider_request(self) -> None:
        app, provider = self.start([Reply("text", hang=True)])
        session = app.session(name="cancel streaming")
        app.prompt(session, "wait for a reply").close()
        wait_until(lambda: len(provider.requests) == 1, 10, "provider request missing")
        with app.api(f"/sessions/{session}?tail=0") as response:
            state = json.load(response)
        with app.api(
            f"/sessions/{session}/interrupt",
            {
                "run_id": state["status"]["run_id"],
                "through_input_order": state["input_order"],
            },
        ):
            pass
        app.idle(session)
        with app.api(f"/sessions/{session}/context?view=requests") as response:
            rows = json.load(response)["items"]
        self.assertEqual(rows[-1]["outcome"], "failed")
        self.assertEqual(rows[-1]["failure"]["detail"], "Cancelled")
        self.assertEqual(len(provider.requests), 1)
