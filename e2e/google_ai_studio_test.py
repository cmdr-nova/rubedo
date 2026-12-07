"""Native AI Studio auth and service semantics survive a real daemon turn.

What only the assembled daemon shows: a saved key streaming a native tool turn
and counting the full request, the studio's model facts staying out of another
extension's picker, an environment account projected on /auth at Google's own
endpoint, and quota rotation sending each key to its own endpoint. Paging, key
selection and discovery, and refusal mapping are properties in the extension's
own tests. Model traffic uses per-test loopback provider routes.
"""

import json
import unittest
import urllib.parse
from collections.abc import Callable
from typing import Any

from google_ai_studio_support import GoogleAIStudioProvider
from harness import (
    Albedo,
    Reply,
    cell_output,
    exclusive,
    operation_id,
    python,
    text,
)

MODEL = "gemini-fixture"
CODE = "studio_answer = 6 * 7\nprint(studio_answer)"


@exclusive
class GoogleAIStudioTests(unittest.TestCase):
    def start(
        self,
        script: Callable[[dict[str, Any]], Any] | None = None,
        *,
        key: str = "studio-secret",
        count: Callable[[dict[str, Any]], int] | None = None,
        prepare: Callable[[Albedo], Any] | None = None,
    ) -> tuple[Albedo, GoogleAIStudioProvider]:
        provider = GoogleAIStudioProvider(
            script or (lambda _request: text("native answer")),
            key=key,
            model=MODEL,
            count=count,
        )
        self.addCleanup(provider.close)

        def offline(app: Albedo) -> None:
            (app.home / "models.json").write_text(
                json.dumps(
                    {
                        "google": {
                            "id": "google",
                            "name": "Google",
                            "models": {
                                MODEL: {"limit": {"context": 200000, "output": 8192}}
                            },
                        }
                    }
                )
            )
            (app.home / "models.json.index").unlink(missing_ok=True)
            if prepare is not None:
                prepare(app)

        app = Albedo(
            provider,
            providers={
                "studio": {
                    "extension": "google-ai-studio",
                    "baseUrl": provider.base_url,
                    "model": MODEL,
                    "protocol": "chat_completions",
                }
            },
            prepare=offline,
        ).__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        return app, provider

    def read(self, app: Albedo, path: str) -> dict[str, Any]:
        with app.api(path) as response:
            return json.load(response)

    def save_key(
        self,
        app: Albedo,
        provider: GoogleAIStudioProvider,
        key: str,
        *,
        label: str = "studio",
    ) -> dict[str, Any]:
        with app.api(
            f"/auth/keys/{operation_id()}",
            {
                "provider": "google-ai-studio",
                "endpoint": provider.base_url,
                "api_key": key,
                "label": label,
            },
            method="PUT",
        ) as response:
            self.assertEqual(response.status, 201)
            return json.load(response)

    def patch_profile(self, app: Albedo, **fields: Any) -> dict[str, Any]:
        route = "/settings/providers"
        with app.api(route) as response:
            response.read()
            etag = response.headers["ETag"]
        with app.api(
            route,
            {"profiles": {app.profile: fields}},
            method="PATCH",
            headers={"If-Match": etag},
        ) as response:
            return json.load(response)["resource"]["value"]["profiles"][app.profile]

    def turn(
        self, app: Albedo, session: str, prompt: str = "say hello"
    ) -> dict[str, Any]:
        app.prompt(session, prompt).close()
        state = app.idle(session)
        errors = [
            line for line in state["activity"]["lines"] if line["kind"] == "error"
        ]
        self.assertEqual(errors, [])
        return state

    def requests(self, app: Albedo, session: str) -> list[dict[str, Any]]:
        rows = self.read(app, f"/sessions/{session}/requests")["items"]
        return [row for row in rows if row["kind"] == "turn"]

    def assert_public_secrets_absent(
        self, app: Albedo, *secrets: str, session: str | None = None
    ) -> None:
        public: list[Any] = [
            self.read(app, path) for path in ("/auth", "/settings/providers")
        ]
        if session is not None:
            public.append(self.requests(app, session))
            public.append(self.read(app, f"/sessions/{session}/configuration"))
        rendered = json.dumps(public)
        config = (app.home / "config.json").read_text()
        for secret in secrets:
            self.assertNotIn(secret, rendered)
            self.assertNotIn(secret, config)

    def test_saved_key_streams_a_tool_turn_and_counts_the_full_native_request(
        self,
    ) -> None:
        replies = [
            python(CODE, reasoning="multiply with Python"),
            text("the answer is 42", usage={"input_tokens": 1200, "output_tokens": 34}),
        ]
        app, provider = self.start(
            lambda _request: replies, count=lambda _request: 4321
        )
        account = self.save_key(app, provider, "studio-secret", label="saved studio")
        self.assertEqual(account["provider"], "google-ai-studio")
        self.assertEqual(account["endpoint"], provider.base_url)
        self.assertEqual((account["kind"], account["source"]), ("key", "saved"))
        # Native provider identity must win over the generic wire-format setting.
        self.patch_profile(app, account_id=account["id"], protocol="responses")
        session = app.session(name="native tool and count")
        app.patch_session(session, {"context_window": 50000})
        state = self.turn(app, session, "what is six times seven")
        shown = [(line["kind"], line["text"]) for line in state["activity"]["lines"]]
        self.assertIn(("thinking", "multiply with Python"), shown)
        self.assertIn(("assistant", "the answer is 42"), shown)
        self.assertEqual(
            (state["usage"]["prompt_tokens"], state["usage"]["completion_tokens"]),
            (1200, 34),
        )
        asked, resumed = provider.requests
        declarations = asked["request"]["tools"][0]["functionDeclarations"]
        self.assertEqual([tool["name"] for tool in declarations], ["python"])
        parts = [
            part for item in resumed["request"]["contents"] for part in item["parts"]
        ]
        [call] = [part["functionCall"] for part in parts if "functionCall" in part]
        [result] = [
            part["functionResponse"] for part in parts if "functionResponse" in part
        ]
        self.assertEqual((call["name"], call["args"]["code"]), ("python", CODE))
        self.assertEqual(result["name"], "python")
        self.assertEqual(cell_output(result["response"]["output"]), "42\n")
        self.assertTrue(provider.counts, "native countTokens was never reached")
        counts = [
            record["request"]["generateContentRequest"] for record in provider.counts
        ]
        # The count endpoint must see the same instructions, Python declaration,
        # and tool replay as inference, not a contents-only approximation.
        for sent in (asked, resumed):
            self.assertTrue(
                any(
                    all(
                        count[field] == sent["request"][field]
                        for field in ("contents", "systemInstruction", "tools")
                    )
                    for count in counts
                ),
                counts,
            )
        measured = self.read(app, f"/sessions/{session}/context")["compaction"]["size"][
            "measured"
        ]
        self.assertEqual(measured, {"tokens": 4321, "source": "count_endpoint"})
        self.assertEqual(self.requests(app, session)[-1]["account_id"], "saved studio")
        self.assert_public_secrets_absent(app, "studio-secret", session=session)
        self.assertEqual(provider.violations, [])

    def test_studio_endpoint_facts_do_not_leak_into_an_unrelated_model_picker(
        self,
    ) -> None:
        def prepare(app: Albedo) -> None:
            # No credential permits default-host discovery; only this cached
            # catalog may answer the picker.
            app.env.pop("GEMINI_API_KEY", None)
            app.env.pop("GOOGLE_API_KEY", None)
            catalog = {
                "google": {
                    "api": "https://generativelanguage.googleapis.com/v1beta",
                    "models": {
                        MODEL: {
                            "limit": {"context": 200000, "output": 8192},
                            "reasoning_options": [
                                {"type": "effort", "values": ["low", "high"]}
                            ],
                        }
                    },
                },
                "google-vertex": {
                    "api": "https://aiplatform.googleapis.com",
                    "models": {
                        MODEL: {
                            "limit": {"context": 64000, "output": 2048},
                            "reasoning_options": [
                                {"type": "effort", "values": ["medium"]}
                            ],
                        }
                    },
                },
            }
            (app.home / "models.json").write_text(json.dumps(catalog))

        app, provider = self.start(prepare=prepare)
        self.patch_profile(
            app, endpoint="https://generativelanguage.googleapis.com/v1beta"
        )
        query = urllib.parse.urlencode({"provider_profile": app.profile})
        [model] = self.read(app, "/models?" + query)["items"]
        self.assertEqual(model["id"], MODEL)
        self.assertEqual(model["default_context_tokens"], 200000)
        self.assertEqual(model["max_output_tokens"], 8192)
        self.assertEqual([effort["id"] for effort in model["efforts"]], ["low", "high"])

        [vertex] = self.read(app, "/models?provider=vertex")["items"]
        self.assertEqual(vertex["id"], MODEL)
        # No explicit endpoint means the shared catalog's conservative bounds,
        # not a default endpoint from an unrelated provider.
        self.assertEqual(vertex["default_context_tokens"], 64000)
        self.assertIsNone(vertex["max_output_tokens"])
        self.assertEqual(vertex["efforts"], [])
        self.assertEqual(provider.http_requests, [])

    def test_environment_account_is_discovered_and_pinned_at_its_native_endpoint(
        self,
    ) -> None:
        secret = "native-projection-studio-secret"
        endpoint = "https://generativelanguage.googleapis.com/v1beta"
        env_id = "env:GOOGLE_API_KEY"

        def prepare(app: Albedo) -> None:
            app.env.pop("GEMINI_API_KEY", None)
            app.env["GOOGLE_API_KEY"] = secret

        app, provider = self.start(prepare=prepare)
        studio = app.profile
        self.patch_profile(app, endpoint=endpoint, account_id=env_id)
        app.profile = "studio-custom"
        self.patch_profile(
            app, extension="google-ai-studio", endpoint=provider.base_url, model=MODEL
        )
        app.profile = "openai-custom"
        self.patch_profile(
            app, extension="openai", endpoint=provider.base_url, model=MODEL
        )

        [account] = [
            row for row in self.read(app, "/auth")["accounts"] if row["id"] == env_id
        ]
        self.assertEqual(account["provider"], "google-ai-studio")
        self.assertEqual(account["endpoint"], endpoint)
        self.assertEqual(account["selected_by_profiles"], [studio])
        self.assertEqual((account["kind"], account["source"]), ("key", "env"))
        self.assertEqual(provider.http_requests, [])
        self.assert_public_secrets_absent(app, secret)

    def test_native_quota_rotates_explicit_keys_and_uses_the_account_endpoint(
        self,
    ) -> None:
        exhausted = Reply(
            "error",
            status=429,
            error_body={
                "error": {
                    "code": 429,
                    "status": "RESOURCE_EXHAUSTED",
                    "message": "Quota exhausted for this key.",
                }
            },
        )
        app, limited = self.start(
            lambda _request: exhausted, key="limited-studio-secret"
        )
        available = GoogleAIStudioProvider(
            lambda _request: text("second key served"),
            key="available-studio-secret",
            model=MODEL,
        )
        self.addCleanup(available.close)
        first = self.save_key(app, limited, "limited-studio-secret", label="limited")
        second = self.save_key(
            app, available, "available-studio-secret", label="available"
        )
        creds = json.loads((app.home / "creds.json").read_text())
        for account in creds["accounts"]["google-ai-studio"]:
            account["selected"] = account["_albedo_account_id"] == first["id"]
        app.store_secrets("accounts", creds["accounts"])
        self.patch_profile(app, account_ids=[first["id"], second["id"]])
        session = app.session(name="native quota rotation")
        state = self.turn(app, session)
        self.assertIn("second key served", json.dumps(state["activity"]["lines"]))
        self.assertEqual(len(limited.requests), 1)
        self.assertEqual(len(available.requests), 1)
        self.assertEqual(self.requests(app, session)[-1]["account_id"], "available")
        accounts = {row["id"]: row for row in self.read(app, "/auth")["accounts"]}
        self.assertIsNotNone(accounts[first["id"]]["limited_until"])
        self.assertEqual(accounts[second["id"]]["rotated_by_profiles"], [app.profile])
        self.assert_public_secrets_absent(
            app, "limited-studio-secret", "available-studio-secret", session=session
        )
        self.assertEqual(limited.violations + available.violations, [])


if __name__ == "__main__":
    unittest.main()
