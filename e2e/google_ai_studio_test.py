"""Native AI Studio auth and service semantics survive a real daemon turn.

Shared Gemini codec tests cannot catch a provider that uses bearer auth, skips
native model pages, counts only contents, or loses account identity on a Google
quota response. Model traffic uses per-test loopback provider routes. Native
Google environment accounts can be projected and pinned without contacting Google.
"""

import json
import unittest
import urllib.parse

from google_ai_studio_support import GoogleAIStudioProvider
from harness import (
    Albedo,
    Provider,
    Reply,
    cell_output,
    exclusive,
    operation_id,
    python,
    text,
    wait_until,
)

MODEL = "gemini-fixture"
CODE = "studio_answer = 6 * 7\nprint(studio_answer)"


@exclusive
class GoogleAIStudioTests(unittest.TestCase):
    def start(
        self,
        script=None,
        *,
        key="studio-secret",
        pages=None,
        count=None,
        prepare=None,
        configured=True,
    ):
        provider = GoogleAIStudioProvider(
            script or (lambda _request: text("native answer")),
            key=key,
            model=MODEL,
            pages=pages,
            count=count,
        )
        self.addCleanup(provider.close)

        def offline(app):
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
            }
            if configured
            else {},
            prepare=offline,
        ).__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        return app, provider

    def read(self, app, path):
        with app.api(path) as response:
            return json.load(response)

    def save_key(self, app, provider, key, *, label="studio"):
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

    def patch_profile(self, app, **fields):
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

    def turn(self, app, session, prompt="say hello"):
        app.prompt(session, prompt).close()
        state = app.idle(session)
        errors = [
            line for line in state["activity"]["lines"] if line["kind"] == "error"
        ]
        self.assertEqual(errors, [])
        return state

    def requests(self, app, session):
        rows = self.read(app, f"/sessions/{session}/requests")["items"]
        return [row for row in rows if row["kind"] == "turn"]

    def assert_public_secrets_absent(self, app, *secrets, session=None):
        public = [self.read(app, path) for path in ("/auth", "/settings/providers")]
        if session is not None:
            public.append(self.requests(app, session))
            public.append(self.read(app, f"/sessions/{session}/configuration"))
        rendered = json.dumps(public)
        config = (app.home / "config.json").read_text()
        for secret in secrets:
            self.assertNotIn(secret, rendered)
            self.assertNotIn(secret, config)

    def test_saved_key_streams_a_tool_turn_and_counts_the_full_native_request(self):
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

    def test_native_model_pages_filter_non_generation_routes_and_deduplicate_ids(self):
        token = "next page/+?"
        last = "last page"
        pages = {
            "": {
                "models": [
                    {
                        "name": f"models/{MODEL}",
                        "supportedGenerationMethods": [
                            "generateContent",
                            "countTokens",
                        ],
                    },
                    {
                        "name": "models/embedding-fixture",
                        "supportedGenerationMethods": ["embedContent"],
                    },
                    {
                        "name": "models/count-only",
                        "supportedGenerationMethods": ["countTokens"],
                    },
                ],
                "nextPageToken": token,
            },
            token: {"nextPageToken": last},
            last: {
                "models": [
                    {
                        "name": "models/gemini-fixture-latest",
                        "supportedGenerationMethods": ["generateContent"],
                    },
                    {
                        "name": f"models/{MODEL}",
                        "supportedGenerationMethods": ["generateContent"],
                    },
                    {"name": "models/no-generation-methods"},
                ]
            },
        }
        app, provider = self.start(pages=pages)
        self.save_key(app, provider, "studio-secret")
        query = urllib.parse.urlencode(
            {"provider": "google-ai-studio", "endpoint": provider.base_url}
        )
        models = self.read(app, "/models?" + query)["items"]
        self.assertEqual(
            [model["id"] for model in models], [MODEL, "gemini-fixture-latest"]
        )
        self.assertEqual(provider.catalog_requests, ["", token, last])
        self.assertEqual(provider.violations, [])

    def test_catalog_only_sends_a_key_authorized_for_the_requested_endpoint(self):
        def prepare(app):
            app.env.pop("GEMINI_API_KEY", None)
            app.env["GOOGLE_API_KEY"] = "configured-environment-key"

        app, _ = self.start(prepare=prepare)
        other = GoogleAIStudioProvider(
            lambda _request: text("unused"),
            key="other-host-key",
            model="gemini-other-endpoint",
        )
        self.addCleanup(other.close)
        query = urllib.parse.urlencode(
            {"provider": "google-ai-studio", "endpoint": other.base_url}
        )

        def listed():
            return [row["id"] for row in self.read(app, "/models?" + query)["items"]]

        self.assertNotIn("gemini-other-endpoint", listed())
        self.assertEqual(other.http_requests, [])
        # Connecting a provider can discover its key's endpoint before creating
        # a profile. This must use that key, not the provider-wide environment key.
        self.save_key(app, other, "other-host-key")
        self.assertEqual(listed(), ["gemini-other-endpoint"])
        self.assertEqual(other.catalog_requests, [""])
        self.assertEqual(other.violations, [])

    def test_catalog_rejects_a_cursor_cycle_and_keeps_the_saved_list(self):
        def page(model, next_token=None):
            body = {
                "models": [
                    {
                        "name": f"models/{model}",
                        "supportedGenerationMethods": ["generateContent"],
                    }
                ]
            }
            if next_token is not None:
                body["nextPageToken"] = next_token
            return body

        models_dev = Provider(
            lambda _request: text("unused"),
            catalog={"google": {"models": {MODEL: {"limit": {"context": 200000}}}}},
        )
        self.addCleanup(models_dev.close)

        def prepare(app):
            app.write_extensions({"models": {"url": models_dev.url + "/models.json"}})

        app, provider = self.start(
            pages={"": page("gemini-native-only")}, prepare=prepare
        )
        self.save_key(app, provider, "studio-secret")
        query = urllib.parse.urlencode({"provider_profile": app.profile})

        def listed():
            return [row["id"] for row in self.read(app, "/models?" + query)["items"]]

        session = app.session()

        def reload_studio():
            with app.api(
                f"/sessions/{session}/reload", {"target": "models"}
            ) as response:
                catalogs = json.load(response)["models"]
            return next(
                row for row in catalogs if row["provider"] == "google-ai-studio"
            )

        # The picker may serve fallback IDs while its first fetch is in flight.
        # Reload waits for the native list to be committed before we break it.
        self.assertEqual(reload_studio()["state"], "refreshed")
        self.assertEqual(listed(), ["gemini-native-only"])
        provider.pages = {
            "": page("gemini-partial", "a"),
            "a": page("gemini-partial", "b"),
            "b": page("gemini-partial", "a"),
        }
        studio = reload_studio()
        self.assertEqual(studio["state"], "failed")
        self.assertIn("repeated a page token", studio["failure"]["detail"])
        self.assertEqual(provider.catalog_requests, ["", "", "a", "b"])
        self.assertEqual(listed(), ["gemini-native-only"])
        self.assertEqual(provider.violations, [])

    def test_studio_endpoint_facts_do_not_leak_into_an_unrelated_model_picker(self):
        def prepare(app):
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

    def test_custom_profile_does_not_send_native_environment_keys(self):
        secret = "environment-studio-secret"

        def prepare(app):
            app.env["GOOGLE_API_KEY"] = secret
            app.env["GEMINI_API_KEY"] = "second-environment-studio-secret"

        app, provider = self.start(key=secret, prepare=prepare, configured=False)
        query = urllib.parse.urlencode(
            {"provider": "google-ai-studio", "endpoint": provider.base_url}
        )

        def listed():
            return [
                model["id"] for model in self.read(app, "/models?" + query)["items"]
            ]

        self.assertEqual(listed(), [MODEL])
        app.profile = "studio"
        self.patch_profile(
            app, extension="google-ai-studio", endpoint=provider.base_url, model=MODEL
        )
        self.assertEqual(listed(), [MODEL])
        session = app.session(name="unauthorized custom endpoint")
        app.prompt(session, "say hello").close()

        def blocking_reason():
            return self.read(app, f"/sessions/{session}?tail=0")["status"][
                "blocking_reason"
            ]

        wait_until(blocking_reason, 10, "custom profile did not report an auth blocker")
        self.assertIn(
            "Google AI Studio is not authenticated", blocking_reason()["detail"]
        )
        self.assertEqual(provider.http_requests, [])
        self.assert_public_secrets_absent(app, secret, session=session)

    def test_environment_account_is_discovered_and_pinned_at_its_native_endpoint(self):
        secret = "native-projection-studio-secret"
        endpoint = "https://generativelanguage.googleapis.com/v1beta"
        env_id = "env:GOOGLE_API_KEY"

        def prepare(app):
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

    def test_native_invalid_key_error_never_uses_an_unselected_sibling(self):
        rejected = Reply(
            "error",
            status=400,
            error_body={
                "error": {
                    "code": 400,
                    "message": "API key not valid. Please pass a valid API key.",
                    "status": "INVALID_ARGUMENT",
                    "details": [
                        {
                            "@type": "type.googleapis.com/google.rpc.ErrorInfo",
                            "reason": "API_KEY_INVALID",
                            "domain": "googleapis.com",
                        }
                    ],
                }
            },
        )
        app, provider = self.start(
            lambda _request: rejected, key="rejected-studio-secret"
        )
        selected = self.save_key(
            app, provider, "rejected-studio-secret", label="rejected"
        )
        self.save_key(app, provider, "unselected-studio-secret", label="unselected")
        self.patch_profile(app, account_id=selected["id"])
        session = app.session(name="rejected native key")
        app.prompt(session, "say hello").close()
        state = app.idle(session)
        errors = [
            line["text"]
            for line in state["activity"]["lines"]
            if line["kind"] == "error"
        ]
        self.assertTrue(any("rejected this API key" in line for line in errors), errors)
        self.assertEqual(len(provider.requests), 1)
        [row] = self.requests(app, session)
        self.assertEqual(
            (row["outcome"], row["http_status"], row["account_id"]),
            ("failed", 400, "rejected"),
        )
        self.assertIn("API key not valid", row["failure"]["detail"])
        self.assert_public_secrets_absent(
            app, "rejected-studio-secret", "unselected-studio-secret", session=session
        )
        self.assertEqual(provider.violations, [])

    def test_native_quota_rotates_explicit_keys_and_uses_the_account_endpoint(self):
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

    def test_interrupt_cancels_native_stream_and_the_session_can_continue(self):
        app, provider = self.start(lambda _request: Reply("text", hang=True))
        self.save_key(app, provider, "studio-secret")
        session = app.session(name="cancel native stream")
        app.prompt(session, "wait for a reply").close()
        wait_until(
            lambda: len(provider.requests) == 1, 10, "native stream was not reached"
        )
        state = self.read(app, f"/sessions/{session}?tail=0")
        with app.api(
            f"/sessions/{session}/interrupt",
            {
                "run_id": state["status"]["run_id"],
                "through_input_order": state["input_order"],
            },
        ) as response:
            response.read()
        app.idle(session, timeout=10)
        [cancelled] = self.requests(app, session)
        self.assertEqual(cancelled["outcome"], "failed")
        self.assertEqual(cancelled["failure"]["detail"], "Cancelled")
        self.assertEqual(len(provider.requests), 1)
        provider.script = lambda _request: text("continued after cancellation")
        app.prompt(session, "try again").close()
        state = app.idle(session)
        self.assertIn(
            "continued after cancellation", json.dumps(state["activity"]["lines"])
        )
        self.assertEqual(self.requests(app, session)[-1]["outcome"], "completed")
        self.assertEqual(len(provider.requests), 2)
        self.assertEqual(provider.violations, [])


if __name__ == "__main__":
    unittest.main()
