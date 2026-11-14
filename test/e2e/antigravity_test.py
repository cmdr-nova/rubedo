"""Drive Antigravity's real adapter, signed replay and conditional HTTP resend.

Only native network destinations change in a private sealed test snapshot.
Fake signatures check preservation, not Google's signature validation or OAuth.
"""

from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import json
import sqlite3
import unittest
from typing import Any
from uuid import UUID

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
        self,
        replies: list[Reply],
        *,
        model: str = offline.CLAUDE,
        version: str | None = None,
    ) -> tuple[Albedo, Provider]:
        provider = Provider(lambda _: replies)
        provider.title_script = lambda request: text("Arithmetic")
        self.addCleanup(provider.close)

        def prepare(app: Albedo) -> None:
            offline.prepare(app, provider)
            if version is not None:
                app.env["ALBEDO_ANTIGRAVITY_VERSION"] = version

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
            prepare=prepare,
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

    def assert_identity(
        self, record: dict[str, Any], step: int, index: int, *, claude: bool = False
    ) -> tuple[str, str, str]:
        envelope = record["request"]
        inner = envelope["request"]
        labels = inner["labels"]
        kind, cascade, timestamp, trajectory, number = envelope["requestId"].split("/")
        self.assertEqual(kind, "agent")
        self.assertGreater(int(timestamp), 0)
        self.assertEqual(number, str(step))
        self.assertEqual(str(UUID(cascade)), cascade)
        self.assertEqual(str(UUID(trajectory)), trajectory)
        self.assertNotEqual(cascade, trajectory)
        self.assertEqual(labels["cascade_id"], cascade)
        self.assertEqual(labels["root_cascade_id"], cascade)
        self.assertEqual(labels["trajectory_id"], trajectory)
        self.assertEqual(labels["request_id"], f"{trajectory}-{index}")
        self.assertEqual(labels["last_step_index"], str(step - 1))
        self.assertEqual(labels["used_claude"], str(claude).lower())
        self.assertEqual(labels["used_claude_conservative"], str(claude).lower())
        self.assertEqual(labels["used_non_gemini_model"], str(claude).lower())
        self.assertEqual(
            labels["model_enum"],
            "FIXTURE_" + envelope["model"].upper().replace("-", "_"),
        )
        self.assertEqual(str(int(inner["sessionId"])), inner["sessionId"])
        return cascade, trajectory, inner["sessionId"]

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
        identity = self.assert_identity(first, 1, 0)
        self.assertEqual(identity[2], offline.session_number(session))
        self.assertEqual(self.assert_identity(provider.requests[1], 2, 1), identity)
        self.assertEqual(
            first["headers"]["user-agent"],
            "antigravity/hub/2.32.1 (aidev_client; os_type=darwin; arch=arm64; cl=1021296516)",
        )
        self.assertEqual(
            first["request"]["request"]["systemInstruction"]["role"], "user"
        )
        self.assertNotIn("You are Antigravity", json.dumps(first["request"]["request"]))
        title = provider.title_requests[0]
        self.assertEqual(title["model"], offline.GEMINI)
        self.assertEqual(title["request"]["requestType"], "checkpoint")
        title_kind, title_id = title["request"]["requestId"].split("/")
        self.assertEqual(title_kind, "checkpoint")
        self.assertEqual(str(UUID(title_id)), title_id)
        self.assertEqual(title["headers"]["user-agent"], first["headers"]["user-agent"])
        title_inner = title["request"]["request"]
        self.assertNotIn("tools", title_inner)
        self.assertNotIn("labels", title_inner)
        self.assertEqual(
            title_inner["contents"],
            [
                {
                    "role": "user",
                    "parts": [
                        {"text": '{"task":"session_title","message":"calculate"}'}
                    ],
                }
            ],
        )
        self.assertNotIn("You are Antigravity", json.dumps(title_inner))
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
            all_rows = json.load(response)["items"]
        [title_row] = [row for row in all_rows if row["kind"] == "title"]
        self.assertEqual(title_row["provider_profile"], "ag")
        self.assertEqual(title_row["account_id"], "fixture@example.invalid")
        self.assertEqual(title_row["model"], offline.GEMINI)
        rows = [row for row in all_rows if row["kind"] == "turn"]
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
        self.assertEqual(self.assert_identity(provider.requests[2], 3, 2), identity)
        self.assertTrue(
            all(
                record["request"]["requestType"] == "agent"
                for record in provider.requests
            )
        )
        other = app.session(name="separate identity")
        self.turn(app, other)
        other_identity = self.assert_identity(provider.requests[3], 1, 0)
        for original, separate in zip(identity, other_identity):
            self.assertNotEqual(original, separate)

    def proxy_turn(self, app: Albedo, messages: list[dict[str, str]]) -> None:
        with app.api(
            "/extensions/proxy/v1/chat/completions",
            {"model": "ag", "messages": messages, "max_tokens": 100},
        ) as response:
            self.assertEqual(
                json.load(response)["choices"][0]["message"]["content"], "42"
            )

    def test_counter_survives_concurrent_sends_shorter_history_and_restart(
        self,
    ) -> None:
        app, provider = self.start([text("42")], model=offline.GEMINI)
        app.write_extensions({"quota": {"enabled": False}, "enabled": {"proxy": True}})
        with app.api("/extensions/proxy/v1/models") as response:
            response.read()
        opening = [{"role": "user", "content": "one shared proxy conversation"}]
        with ThreadPoolExecutor(max_workers=8) as pool:
            list(pool.map(lambda _: self.proxy_turn(app, opening), range(8)))
        self.assertEqual(len(provider.requests), 8)
        seen = []
        for record in provider.requests:
            label = record["request"]["request"]["labels"]["request_id"]
            index = int(label.rsplit("-", 1)[1])
            seen.append(index)
            self.assert_identity(record, 1, index)
        self.assertEqual(sorted(seen), list(range(8)))
        identity = self.assert_identity(provider.requests[0], 1, seen[0])
        self.proxy_turn(
            app,
            opening
            + [
                {"role": "assistant", "content": "42"},
                {"role": "user", "content": "again"},
            ],
        )
        self.assertEqual(self.assert_identity(provider.requests[-1], 2, 8), identity)
        self.proxy_turn(app, opening)
        self.assertEqual(self.assert_identity(provider.requests[-1], 1, 9), identity)
        app.restart()
        self.proxy_turn(app, opening)
        self.assertEqual(self.assert_identity(provider.requests[-1], 1, 10), identity)

    def test_exhausted_counter_refuses_without_sending_or_resetting(self) -> None:
        app, provider = self.start([text("42")])
        session = app.session(name="counter exhaustion")
        self.turn(app, session)
        maximum = (1 << 63) - 1
        with sqlite3.connect(app.home / "albedo.sqlite") as db:
            db.execute(
                "UPDATE antigravity_request_state SET next_request=? WHERE session=?",
                (maximum, session),
            )
        for restart in (False, True):
            if restart:
                app.restart()
            app.prompt(session, "the exhausted counter must not send").close()
            state = app.idle(session)
            self.assertIn("request counter is invalid or exhausted", json.dumps(state))
            self.assertEqual(len(provider.requests), 1)
        with closing(
            sqlite3.connect(f"file:{app.home / 'albedo.sqlite'}?mode=ro", uri=True)
        ) as db:
            self.assertEqual(
                db.execute(
                    "SELECT next_request,typeof(next_request) FROM antigravity_request_state WHERE session=?",
                    (session,),
                ).fetchone(),
                (maximum, "integer"),
            )
        app.delete_tree(session)
        with closing(
            sqlite3.connect(f"file:{app.home / 'albedo.sqlite'}?mode=ro", uri=True)
        ) as db:
            self.assertEqual(
                db.execute(
                    "SELECT count(*) FROM antigravity_request_state WHERE session=?",
                    (session,),
                ).fetchone(),
                (0,),
            )

    def state(self, app: Albedo, session: str) -> dict[str, Any]:
        with app.api(f"/sessions/{session}?tail=0") as response:
            return json.load(response)

    def session_name(self, app: Albedo, session: str) -> str:
        return self.state(app, session)["name"]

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
        self.assert_identity(first, 3, 2, claude=True)
        self.assert_identity(retry, 3, 3, claude=True)
        self.assertEqual(retry["request"]["requestId"], first["request"]["requestId"])
        first_labels = first["request"]["request"]["labels"]
        retry_labels = retry["request"]["request"]["labels"]
        self.assertEqual(
            {key: value for key, value in first_labels.items() if key != "request_id"},
            {key: value for key, value in retry_labels.items() if key != "request_id"},
        )

    def test_unknown_version_omits_the_reference_build(self) -> None:
        app, provider = self.start([text("42")], version="9.8.7")
        self.turn(app, app.session(name="version override"))
        self.assertEqual(
            provider.requests[0]["headers"]["user-agent"],
            "antigravity/hub/9.8.7 (aidev_client; os_type=darwin; arch=arm64)",
        )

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

    def test_suspension_is_explained_once_and_the_account_is_not_used_again(
        self,
    ) -> None:
        app, provider = self.start([offline.suspension_response()])
        session = app.session(name="suspended account")
        app.prompt(session, "first").close()
        shown = json.dumps(app.idle(session))
        self.assertEqual(len(provider.requests), 1)
        self.assertIn("This service has been disabled in this account", shown)
        self.assertIn("https://forms.gle/hGzM9MEUv2azZsrb9", shown)
        account = self.saved_account(app)
        self.assertEqual(account["suspended"]["reason"], "TOS_VIOLATION")
        self.assertEqual(
            account["suspended"]["appealUrl"], "https://forms.gle/hGzM9MEUv2azZsrb9"
        )
        self.assertEqual(account["extension_metadata"], {"keep": True})
        # The session can no longer reach a model, so the next input waits
        # blocked, without a second request to Google.
        app.prompt(session, "second").close()
        wait_until(
            lambda: (
                "no other Google account can take over"
                in json.dumps(self.state(app, session)["status"]["blocking_reason"])
            ),
            10,
            "the suspension did not block the next input",
        )
        self.assertEqual(len(provider.requests), 1)
        with app.api("/auth") as response:
            listed = json.load(response)["accounts"]
        self.assertEqual(
            [row["detail"] for row in listed if row["provider"] == "antigravity"],
            ["suspended by Google"],
        )

    def retry_without_marks(self, failure: Reply) -> None:
        app, provider = self.start([failure, text("recovered")])
        self.turn(app, app.session(name="no account mark"))
        self.assertGreaterEqual(len(provider.requests), 2)
        for index, record in enumerate(provider.requests):
            self.assert_identity(record, 1, index, claude=True)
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
