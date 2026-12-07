"""Custom Anthropic gateways use Messages without Claude OAuth behavior.

Real daemon turns detect lost thinking, tool replay and cache usage.
Local catalogs detect alias filtering, failed refresh loss and cross-origin leaks.
The tests change global profiles and accounts, so each has a private daemon.
"""

import json
import os
import unittest
import urllib.error
import urllib.parse
from collections.abc import Callable
from typing import Any

from _anthropic_api_support import Gateway, cached_messages, redacted_tool
from harness import (
    Albedo,
    Reply,
    cell_output,
    exclusive,
    python,
    release_fifo,
    text,
    wait_until,
)

MODEL = "claude-sonnet-4-6"
CEILING = 12345
MODELS_DEV = {
    "anthropic": {
        "id": "anthropic",
        "name": "Anthropic",
        "models": {
            MODEL: {
                "id": MODEL,
                "limit": {"context": 200000, "output": CEILING},
                "reasoning_options": [{"type": "effort", "values": ["low", "high"]}],
            },
            "claude-z-fixture": {
                "id": "claude-z-fixture",
                "limit": {"context": 200000, "output": CEILING},
                "reasoning_options": [],
            },
            "claude-opus-4-5": {
                "id": "claude-opus-4-5",
                "limit": {"context": 200000, "output": CEILING},
                "reasoning_options": [{"type": "effort", "values": ["low", "high"]}],
            },
            "claude-haiku-4-5": {
                "id": "claude-haiku-4-5",
                "limit": {"context": 200000, "output": 6500},
                "reasoning_options": [],
            },
            **{
                model: {
                    "id": model,
                    "limit": {"context": 200000, "output": CEILING},
                    "reasoning_options": [
                        {"type": "effort", "values": ["low", "high"]}
                    ],
                }
                for model in (
                    "claude-mythos-preview",
                    "claude-mythos-5-2",
                    "claude-fable-5-2",
                    "claude-unknown-fixture",
                )
            },
        },
    }
}
CATALOG = {
    "data": [
        {"id": "anthropic/" + MODEL},
        {"id": "claude-z-fixture"},
        {"id": "gpt-other"},
        {"id": MODEL},
        {"id": "claude-z-fixture"},
        {"id": "gemini-other"},
    ]
}
# Every id the gateway lists, sorted and unique: other families stay.
LISTED = ["anthropic/" + MODEL, MODEL, "claude-z-fixture", "gemini-other", "gpt-other"]


@exclusive
class AnthropicApiTests(unittest.TestCase):
    def gateway(self, script: Callable[[dict[str, Any]], Any] | None = None) -> Gateway:
        provider = Gateway(script or (lambda _request: text("ok")), catalog=CATALOG)
        self.addCleanup(provider.close)
        return provider

    def profile(
        self, provider: Gateway, *, key: str | None = "gateway-key", **fields: Any
    ) -> dict[str, Any]:
        return {
            "extension": "anthropic-api",
            "baseUrl": provider.url + "/v1",
            "model": MODEL,
            "protocol": "chat_completions",
            **({"apiKey": key} if key is not None else {}),
            **fields,
        }

    def start(
        self,
        provider: Gateway,
        *,
        profiles: dict[str, Any] | None = None,
        prepare: Callable[[Albedo], Any] | None = None,
    ) -> Albedo:
        catalog = self.gateway()
        catalog.catalog = MODELS_DEV

        def offline(app: Albedo) -> None:
            (app.home / "models.json").write_text(json.dumps(MODELS_DEV))
            (app.home / "models.json.index").unlink(missing_ok=True)
            app.write_extensions({"models": {"url": catalog.url + "/models.json"}})
            if prepare is not None:
                prepare(app)

        app = Albedo(
            provider,
            providers=profiles or {"gateway": self.profile(provider)},
            prepare=offline,
        ).__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        return app

    def read(self, app: Albedo, path: str) -> dict[str, Any]:
        with app.api(path) as response:
            return json.load(response)

    def turn(
        self, app: Albedo, session: str | None = None
    ) -> tuple[str, dict[str, Any]]:
        session = session or app.session(name="gateway regression")
        app.prompt(session, "calculate six times seven").close()
        snapshot = app.idle(session)
        self.assertIsNone(snapshot["status"]["blocking_reason"], snapshot["status"])
        self.assertEqual(
            [line for line in snapshot["activity"]["lines"] if line["kind"] == "error"],
            [],
        )
        return session, snapshot

    def listed(self, app: Albedo, endpoint: str) -> list[dict[str, Any]]:
        query = urllib.parse.urlencode(
            {"provider": "anthropic-api", "endpoint": endpoint}
        )
        return self.read(app, "/models?" + query)["items"]

    def reload(self, app: Albedo) -> dict[str, Any]:
        session = app.session(name="catalog refresh")
        with app.api(f"/sessions/{session}/reload", {"target": "models"}) as response:
            return json.load(response)

    def test_messages_tool_turn_preserves_thinking_usage_and_restart_replay(
        self,
    ) -> None:
        code = "print(6 * 7)"
        replies = [
            redacted_tool(python(code, reasoning="multiply first")),
            cached_messages(
                text(
                    "the answer is 42",
                    usage={"input_tokens": 1200, "output_tokens": 34},
                )
            ),
            text("still 42"),
        ]
        provider = self.gateway(lambda _request: replies)
        app = self.start(
            provider, profiles={"gateway": self.profile(provider, effort="low")}
        )
        session, snapshot = self.turn(app)
        shown = [(line["kind"], line["text"]) for line in snapshot["activity"]["lines"]]
        self.assertIn(("thinking", "multiply first"), shown)
        self.assertIn(("assistant", "the answer is 42"), shown)
        self.assertFalse(
            any(
                kind == "assistant" and "multiply first" in value
                for kind, value in shown
            )
        )
        usage = snapshot["usage"]
        self.assertEqual(
            (usage["prompt_tokens"], usage["completion_tokens"]), (1800, 34)
        )
        totals = self.read(app, "/usage?days=1")["lines"]
        [total] = [row for row in totals if row["model"] == MODEL]
        self.assertEqual(total["cached_input_tokens"], 400)
        self.assertEqual(total["cache_creation_tokens"], 200)

        asked, resumed = provider.requests
        self.assertEqual(
            asked["path"], urllib.parse.urlparse(provider.url).path + "/v1/messages"
        )
        for record in (asked, resumed):
            self.assertEqual(record["authorization"], "Bearer gateway-key")
            self.assertNotIn("x-api-key", record["headers"])
            self.assertNotIn("claude-code", json.dumps(record).lower())
            self.assertNotIn("oauth", record["headers"].get("anthropic-beta", ""))

        def replayed(record: dict[str, Any]) -> None:
            blocks = [
                block
                for message in record["request"]["messages"]
                for block in message["content"]
            ]
            [call] = [block for block in blocks if block["type"] == "tool_use"]
            [result] = [block for block in blocks if block["type"] == "tool_result"]
            self.assertEqual((call["name"], call["input"]["code"]), ("python", code))
            self.assertEqual(result["tool_use_id"], call["id"])
            self.assertEqual(cell_output(result["content"][0]["text"]), "42\n")
            [thinking] = [block for block in blocks if block["type"] == "thinking"]
            self.assertEqual(thinking["thinking"], "multiply first")
            self.assertEqual(thinking["signature"], "fixture-signature")
            [redacted] = [
                block for block in blocks if block["type"] == "redacted_thinking"
            ]
            self.assertEqual(redacted["data"], "cmVkYWN0ZWQtZml4dHVyZQ==")
            self.assertLess(blocks.index(redacted), blocks.index(thinking))
            self.assertLess(blocks.index(thinking), blocks.index(call))

        replayed(resumed)
        app.restart()
        self.turn(app, session)
        replayed(provider.requests[-1])

    def assert_portable_replay(self, source_extension: str) -> None:
        provider = self.gateway(
            lambda _request: [
                redacted_tool(python("print(42)", reasoning="signed thought")),
                text("42"),
                text("still 42"),
            ]
        )
        source = self.profile(provider)
        source["extension"] = source_extension
        target_model = (
            "claude-z-fixture" if source_extension == "anthropic-api" else MODEL
        )
        app = self.start(
            provider, profiles={"source": source, "target": self.profile(provider)}
        )
        session, _ = self.turn(app)
        app.patch_session(
            session, {"provider_profile": "target", "model": target_model}
        )
        self.turn(app, session)
        body = provider.requests[-1]["request"]
        self.assertNotIn("fixture-signature", json.dumps(body))
        self.assertNotIn("cmVkYWN0ZWQtZml4dHVyZQ==", json.dumps(body))
        blocks = [block for message in body["messages"] for block in message["content"]]
        [call] = [block for block in blocks if block["type"] == "tool_use"]
        [result] = [block for block in blocks if block["type"] == "tool_result"]
        self.assertEqual(call["name"], "python")
        self.assertEqual(result["tool_use_id"], call["id"])
        self.assertEqual(cell_output(result["content"][0]["text"]), "42\n")

    def test_foreign_model_uses_portable_tool_replay(self) -> None:
        self.assert_portable_replay("anthropic-api")

    def test_foreign_detail_tag_uses_portable_tool_replay(self) -> None:
        self.assert_portable_replay("opencode-go")

    def test_cache_warming_preserves_budgeted_and_adaptive_thinking(self) -> None:
        codes = {}

        def reply(name: str) -> Callable[[dict[str, Any]], Reply]:
            def script(request: dict[str, Any]) -> Reply:
                blocks = [
                    block
                    for message in request["messages"]
                    for block in message["content"]
                ]
                if not any(block["type"] == "tool_result" for block in blocks):
                    return python(codes[name])
                return cached_messages(text("waiting for the job"), read=4096)

            return script

        providers = {name: self.gateway(reply(name)) for name in ("budget", "adaptive")}
        profiles = {
            "budget": self.profile(
                providers["budget"], model="claude-opus-4-5", effort="low"
            ),
            "adaptive": self.profile(providers["adaptive"], effort="low"),
        }

        def prepare(app: Albedo) -> None:
            # Explicit Messages marks last 300 seconds. Scale that clock, not the marks.
            app.env["ALBEDO_TEST_TIME_SCALE"] = "100"
            (app.home / "cache-ttl.json").write_text(
                json.dumps(
                    {
                        "version": 1,
                        "entries": [
                            {
                                "id": "gateway",
                                "match": {"host": "127.0.0.1"},
                                "policy": "refresh",
                                "clock": "request",
                                "tiers": [{"seconds": 300, "write": 1.0}],
                                "read": 0.3,
                                "evidence": "measured",
                            }
                        ],
                    }
                )
            )
            settings = json.loads((app.home / "extensions.json").read_text())
            app.write_extensions(
                {
                    **settings,
                    "enabled": {"warm": True},
                    "warm": {"minCachedTokens": 1024},
                }
            )

        app = self.start(providers["budget"], profiles=profiles, prepare=prepare)
        sessions, gates = {}, {}
        for name in providers:
            gate = app.workspace / (name + "-job-release")
            os.mkfifo(gate)
            self.addCleanup(release_fifo, gate)
            gates[name] = gate
            program = f"open({str(gate)!r}, 'rb').read(1)"
            codes[name] = (
                f"import sys\njob = run(sys.executable, '-c', {program!r})\njob.id"
            )
            app.profile = name
            session, _ = self.turn(app)
            sessions[name] = session
            self.assertEqual(len(providers[name].requests), 2)
            self.assertIn(
                "cache_control", providers[name].requests[-1]["request"]["tools"][-1]
            )

        def warm_rows(name: str) -> list[dict[str, Any]]:
            rows = self.read(app, f"/sessions/{sessions[name]}/requests")["items"]
            return [row for row in rows if row["kind"] == "background"]

        for name, thinking in (("budget", "enabled"), ("adaptive", "adaptive")):
            wait_until(
                lambda name=name: warm_rows(name),
                15,
                f"{name} thinking did not warm its waiting job",
            )
            self.assertEqual(warm_rows(name)[0]["outcome"], "completed")
            ping = providers[name].requests[2]["request"]
            self.assertEqual(ping["max_tokens"], 5024)
            self.assertEqual(ping["thinking"]["type"], thinking)
            if name == "budget":
                self.assertEqual(ping["thinking"]["budget_tokens"], 1024)
            else:
                self.assertEqual(ping["output_config"]["effort"], "low")
        for name, gate in gates.items():
            before = len(providers[name].requests)
            wait_until(
                lambda gate=gate: release_fifo(gate),
                10,
                "background job did not open its FIFO",
            )
            wait_until(
                lambda name=name, before=before: len(providers[name].requests) > before,
                10,
                "job completion did not wake its session",
            )
            app.idle(sessions[name])

    def test_budget_thinking_obeys_the_model_limit_and_effort_capability(self) -> None:
        cases = {
            "claude-haiku-4-5": (6500, 2500, None),
            "claude-opus-4-5": (CEILING, CEILING - 4000, {"effort": "high"}),
        }
        provider = self.gateway()
        app = self.start(
            provider,
            profiles={
                model: self.profile(provider, model=model, effort="high")
                for model in cases
            },
        )
        for model, (limit, budget, effort) in cases.items():
            with self.subTest(model=model):
                app.profile = model
                self.turn(app)
                body = provider.requests[-1]["request"]
                self.assertEqual(body["max_tokens"], limit)
                self.assertEqual(
                    body["thinking"], {"type": "enabled", "budget_tokens": budget}
                )
                if effort is None:
                    self.assertNotIn("output_config", body)
                else:
                    self.assertEqual(body["output_config"], effort)

    def test_proxy_rejects_forced_tools_only_for_budgeted_thinking(self) -> None:
        provider = self.gateway()
        app = self.start(
            provider,
            profiles={
                "gateway": self.profile(
                    provider, model="claude-haiku-4-5", effort="high"
                )
            },
        )
        app.write_extensions({"enabled": {"proxy": True}})
        assert app.profile is not None
        body = {
            "model": app.profile + "/claude-haiku-4-5",
            "messages": [{"role": "user", "content": "Use the tool"}],
            "tools": [
                {
                    "type": "function",
                    "function": {
                        "name": "demo",
                        "parameters": {"type": "object", "properties": {}},
                    },
                }
            ],
            "reasoning_effort": "high",
            "max_tokens": 6500,
            "stream": False,
        }
        route = "/extensions/proxy/v1/chat/completions"
        for choice in (
            "required",
            {"type": "function", "function": {"name": "demo"}},
        ):
            with self.subTest(tool_choice=choice):
                with self.assertRaises(urllib.error.HTTPError) as caught:
                    app.api(route, {**body, "tool_choice": choice})
                with caught.exception as response:
                    self.assertEqual(response.code, 502)
                    self.assertIn(
                        "forced tool_choice", json.load(response)["error"]["message"]
                    )
        self.assertEqual(provider.requests, [])
        with app.api(
            route,
            {**body, "model": app.profile + "/" + MODEL, "tool_choice": choice},
        ) as response:
            response.read()
        self.assertEqual(
            provider.requests[-1]["request"]["thinking"]["type"], "adaptive"
        )
        self.assertEqual(
            provider.requests[-1]["request"]["tool_choice"],
            {"type": "tool", "name": "demo"},
        )

    def test_catalogued_adaptive_models_accept_the_efforts_they_advertise(self) -> None:
        models = [
            "claude-mythos-preview",
            "claude-mythos-5-2",
            "claude-fable-5-2",
        ]
        provider = self.gateway()
        provider.catalog = {"data": [{"id": model} for model in models]}
        app = self.start(
            provider,
            profiles={
                model: self.profile(provider, model=model, effort="high")
                for model in models
            },
        )
        listed = {item["id"]: item for item in self.listed(app, provider.url + "/v1")}
        for model in models:
            with self.subTest(model=model):
                self.assertIn(
                    "high", [effort["id"] for effort in listed[model]["efforts"]]
                )
                app.profile = model
                self.turn(app)
                body = provider.requests[-1]["request"]
                self.assertEqual(body["model"], model)
                self.assertEqual(body["thinking"]["type"], "adaptive")
                self.assertNotIn("budget_tokens", body["thinking"])
                self.assertEqual(body["output_config"]["effort"], "high")

    def test_unknown_alias_explicit_effort_fails_before_inference(self) -> None:
        provider = self.gateway()
        provider.catalog = {"data": [{"id": "claude-unknown-fixture"}]}
        app = self.start(
            provider,
            profiles={
                "gateway": self.profile(
                    provider, model="claude-unknown-fixture", effort="high"
                )
            },
        )
        [listed] = self.listed(app, provider.url + "/v1")
        self.assertEqual(listed["efforts"], [])
        with self.assertRaises(urllib.error.HTTPError) as caught:
            app.session(name="unsupported effort")
        with caught.exception as response:
            self.assertEqual(response.code, 400)
            problem = json.load(response)
        self.assertEqual(problem["code"], "model_selection_invalid")
        self.assertIn("effort", problem["detail"])
        self.assertEqual(provider.requests, [])
        self.assertEqual(provider.title_requests, [])

    def test_models_discovery_uses_profile_key_lists_every_model_and_keeps_failed_cache(
        self,
    ) -> None:
        provider = self.gateway()
        app = self.start(provider)
        endpoint = provider.url + "/v1"
        items = self.listed(app, endpoint)
        self.assertEqual([item["id"] for item in items], LISTED)
        # A prefixed alias gets the facts of the Claude model it names.
        for name in (MODEL, "anthropic/" + MODEL):
            [known] = [item for item in items if item["id"] == name]
            self.assertEqual(known["max_output_tokens"], CEILING)
        self.assertEqual(
            provider.model_requests[-1]["authorization"], "Bearer gateway-key"
        )
        self.assertEqual(
            provider.model_requests[-1]["path"],
            urllib.parse.urlparse(endpoint).path + "/models",
        )
        for status, payload in (
            (503, b'{"error":"unavailable"}'),
            (200, b"not JSON"),
        ):
            with self.subTest(status=status, payload=payload):
                provider.catalog_status = status
                provider.catalog_payload = payload
                outcome = self.reload(app)
                result = next(
                    row
                    for row in outcome["models"]
                    if row["provider"] == "anthropic-api"
                )
                self.assertEqual(result["state"], "failed")
                self.assertEqual(self.listed(app, endpoint), items)
        app.restart()
        self.assertEqual(self.listed(app, endpoint), items)

    def test_unconfigured_gateway_discovers_models_without_credentials(self) -> None:
        provider = self.gateway()
        app = self.start(
            provider, profiles={"gateway": self.profile(provider, key=None)}
        )
        self.assertEqual(
            [item["id"] for item in self.listed(app, provider.url + "/v1")], LISTED
        )
        self.assertTrue(
            all(record["authorization"] is None for record in provider.model_requests)
        )

    def test_model_discovery_does_not_follow_redirects_or_send_credentials(
        self,
    ) -> None:
        provider = self.gateway()
        target = self.gateway()
        app = self.start(provider)
        endpoint = provider.url + "/v1"
        items = self.listed(app, endpoint)
        provider.catalog_redirect = target.url + "/v1/models"
        outcome = self.reload(app)
        result = next(
            row for row in outcome["models"] if row["provider"] == "anthropic-api"
        )
        self.assertEqual(result["state"], "failed")
        self.assertEqual(self.listed(app, endpoint), items)
        self.assertEqual(target.model_requests, [])

    def test_missing_or_invalid_credentials_fail_locally_without_inference(
        self,
    ) -> None:
        provider = self.gateway()
        profiles = {
            name: self.profile(provider, key=key)
            for name, key in (
                ("missing", None),
                ("invalid", "bad\r\nInjected: value"),
            )
        }
        app = self.start(provider, profiles=profiles)
        for name in profiles:
            with self.subTest(profile=name):
                app.profile = name
                session = app.session(name="invalid credential regression")
                app.prompt(session, "say ok").close()

                def failed(session: str = session) -> Any:
                    snapshot = self.read(app, f"/sessions/{session}?tail=0")
                    return snapshot["status"]["blocking_reason"] or [
                        line
                        for line in snapshot["activity"]["lines"]
                        if line["kind"] == "error"
                    ]

                wait_until(failed, 10, "credential error did not reach the session")
        self.assertEqual(provider.requests, [])
        self.assertEqual(provider.title_requests, [])


if __name__ == "__main__":
    unittest.main()
