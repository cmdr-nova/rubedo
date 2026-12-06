"""GitHub Copilot is a model provider over the Copilot API.

GitHub's device sign-in stores an account, the daemon mints a short-lived
Copilot token from the GitHub token, and each model is served on the route the
account's own model list names for it: Chat Completions, OpenAI Responses, or
Anthropic Messages; its family's published route stands in before a list was
fetched. The request carries GitHub's client identity, and the picker lists
only the models the account may actually pick.

The sign-in writes the daemon's own creds, so the class is exclusive.
"""

import json
import time
import unittest
import urllib.parse
from collections.abc import Callable, Sequence
from typing import Any

from acp_support import AcpClient
from github_copilot_support import ACCESS_TOKEN, COPILOT_TOKEN, Github
from harness import (
    Albedo,
    Provider,
    Reply,
    daemon_resource,
    error,
    exclusive,
    exclusive_class,
    operation_id,
    strip_timestamp,
    text,
)

CHAT_MODEL = "gemini-3.7-flash"
FRESH_MODEL = "mai-code-2"  # models.dev has no row for it
OVERLAY_MODEL = "gemini-3.8-flash"  # models.dev describes it differently
# A name the families would send to /responses, which its list serves on
# /chat/completions only.
LISTED_CHAT_MODEL = "grok-code-chat"
RESPONSES_MODEL = "gpt-5.4-luna"
MESSAGES_MODEL = "claude-haiku-5.5"
# Its long-context tier costs more than its default tier.
COSTLIER_TIER_MODEL = "gemini-3.1-pro"
# Its long-context tier costs the same, so the whole window applies.
SAME_PRICE_MODEL = "claude-opus-5"

# The Copilot API's own model list: what the account may pick, and what each
# model is served on.
API_MODELS = {
    "data": [
        {
            "id": CHAT_MODEL,
            "name": "Gemini 3.7 Flash",
            "version": "2026-05-01",
            "model_picker_enabled": True,
            "supported_endpoints": ["/chat/completions"],
            "capabilities": {
                "family": "gemini",
                "limits": {"max_context_window_tokens": 1000000},
                "supports": {"tool_calls": True, "streaming": True, "vision": True},
            },
        },
        {
            "id": RESPONSES_MODEL,
            "name": "GPT-5.4 Luna",
            "version": "2026-06-01",
            "model_picker_enabled": True,
            "supported_endpoints": ["/responses"],
            "capabilities": {
                "family": "gpt",
                "limits": {"max_context_window_tokens": 400000},
                "supports": {"tool_calls": True, "streaming": True},
            },
        },
        {
            "id": MESSAGES_MODEL,
            "name": "Claude Haiku 5.5",
            "version": "2026-07-01",
            "model_picker_enabled": True,
            "supported_endpoints": ["/v1/messages"],
            "capabilities": {
                "family": "claude",
                "limits": {"max_context_window_tokens": 200000},
                "supports": {"tool_calls": True, "streaming": True},
            },
        },
        {
            "id": FRESH_MODEL,
            "name": "MAI Code 2",
            "model_picker_enabled": True,
            "supported_endpoints": ["/chat/completions", "/responses"],
            "capabilities": {
                "family": "mai",
                "limits": {
                    "max_context_window_tokens": 1050000,
                    "max_output_tokens": 128000,
                },
                "supports": {
                    "tool_calls": True,
                    "reasoning_effort": ["low", "medium", "high", "xhigh", "max"],
                },
            },
        },
        {
            "id": OVERLAY_MODEL,
            "model_picker_enabled": True,
            "supported_endpoints": ["/chat/completions"],
            "capabilities": {
                "limits": {
                    "max_context_window_tokens": 1048576,
                    "max_output_tokens": 65536,
                },
                "supports": {"tool_calls": True, "reasoning_effort": ["low", "high"]},
            },
        },
        {
            "id": COSTLIER_TIER_MODEL,
            "name": "Gemini 3.1 Pro",
            "version": "2026-02-19",
            "model_picker_enabled": True,
            "supported_endpoints": ["/chat/completions"],
            "capabilities": {
                "family": "gemini",
                "limits": {
                    "max_context_window_tokens": 1048576,
                    "max_output_tokens": 65536,
                    "max_prompt_tokens": 1048576,
                },
                "supports": {"tool_calls": True},
            },
            "billing": {
                "token_prices": {
                    "batch_size": 1000000,
                    "default": {
                        "max_prompt_tokens": 200000,
                        "input_price": 2.0,
                        "output_price": 12.0,
                    },
                    "long_context": {
                        "max_prompt_tokens": 1048576,
                        "input_price": 4.0,
                        "output_price": 18.0,
                    },
                }
            },
        },
        {
            "id": SAME_PRICE_MODEL,
            "name": "Claude Opus 5",
            "version": "2026-09-01",
            "model_picker_enabled": True,
            "supported_endpoints": ["/v1/messages"],
            "capabilities": {
                "family": "claude",
                "limits": {
                    "max_context_window_tokens": 1000000,
                    "max_output_tokens": 128000,
                    "max_prompt_tokens": 1000000,
                },
                "supports": {"tool_calls": True},
            },
            "billing": {
                "token_prices": {
                    "batch_size": 1000000,
                    "default": {
                        "max_prompt_tokens": 264000,
                        "input_price": 15.0,
                        "output_price": 75.0,
                    },
                    "long_context": {
                        "max_prompt_tokens": 1000000,
                        "input_price": 15.0,
                        "output_price": 75.0,
                    },
                }
            },
        },
        {
            "id": LISTED_CHAT_MODEL,
            "name": "Grok Code",
            "version": "2026-07-15",
            "model_picker_enabled": True,
            "supported_endpoints": ["/chat/completions"],
            "capabilities": {
                "family": "grok",
                "limits": {"max_context_window_tokens": 256000},
                "supports": {"tool_calls": True, "streaming": True},
            },
        },
        {
            "id": "gpt-4o-mini",
            "name": "GPT-4o mini",
            "version": "2024-07-18",
            "model_picker_enabled": False,
            "capabilities": {"family": "gpt", "supports": {"tool_calls": False}},
        },
    ]
}

# models.dev's `github-copilot` namespace.
MODELS_DEV = {
    "github-copilot": {
        "id": "github-copilot",
        "name": "GitHub Copilot",
        "env": ["GITHUB_TOKEN"],
        "api": "https://api.githubcopilot.com",
        "models": {
            CHAT_MODEL: {
                "id": CHAT_MODEL,
                "limit": {"context": 1000000, "output": 64000},
            },
            RESPONSES_MODEL: {
                "id": RESPONSES_MODEL,
                "limit": {"context": 400000, "output": 128000},
            },
            OVERLAY_MODEL: {
                "id": OVERLAY_MODEL,
                "limit": {"context": 1000000, "output": 64000},
                "reasoning_options": [
                    {"type": "effort", "values": ["low", "medium", "high"]}
                ],
            },
            # The whole window: a session that read only models.dev would
            # start past the default tier and cross the price boundary.
            COSTLIER_TIER_MODEL: {
                "id": COSTLIER_TIER_MODEL,
                "limit": {"context": 1048576, "output": 65536},
            },
            MESSAGES_MODEL: {
                "id": MESSAGES_MODEL,
                "limit": {"context": 200000, "output": 64000},
                # The profile's saved level must be valid on the starting model.
                "reasoning_options": [
                    {"type": "effort", "values": ["low", "medium", "high"]}
                ],
            },
        },
    }
}


def anthropic_events(answer: str, billing: int | None = None) -> list[dict[str, Any]]:
    """An Anthropic Messages stream that carries `answer` as text.

    `billing` is the charge that Copilot reports beside the final usage, in
    nano AI units: billionths of an AI credit, and one credit costs one cent.
    """
    delta: dict[str, Any] = {
        "type": "message_delta",
        "delta": {"stop_reason": "end_turn", "stop_sequence": None},
        "usage": {"output_tokens": 5},
    }
    if billing is not None:
        delta["copilot_usage"] = {"total_nano_aiu": billing}
    return [
        {
            "type": "message_start",
            "message": {
                "id": "msg_fixture",
                "usage": {"input_tokens": 10, "output_tokens": 1},
            },
        },
        {
            "type": "content_block_start",
            "index": 0,
            "content_block": {"type": "text", "text": ""},
        },
        {
            "type": "content_block_delta",
            "index": 0,
            "delta": {"type": "text_delta", "text": answer},
        },
        {"type": "content_block_stop", "index": 0},
        delta,
        {"type": "message_stop"},
    ]


@exclusive_class
class GithubCopilotTests(unittest.TestCase):
    def setUp(self) -> None:
        self.github = daemon_resource("github", lambda: Github().start())
        with self.github.lock:
            self.github.seen.clear()
            self.github.authorized = False

    def start(
        self,
        model: str,
        replies: Sequence[Reply],
        *,
        token: str | None = "github-fixture-seed",
        effort: str | None = None,
    ) -> tuple[Albedo, Provider]:
        """A Copilot profile pinned at `model` over a scripted Copilot API."""
        provider = Provider(scripting(list(replies)), catalog=API_MODELS)
        self.addCleanup(provider.close)
        profile = {
            "extension": "github-copilot",
            "baseUrl": provider.url,
            "model": model,
            "protocol": "chat_completions",
        }
        if effort:
            profile["effort"] = effort
        app = Albedo(
            provider,
            providers={"copilot": profile},
            prepare=self.prepare,
        )
        app.__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        if token:
            app.store_secrets(
                "accounts",
                {
                    "github-copilot": {
                        "type": "key",
                        "apiKey": token,
                        "label": "copilot fixture token",
                    }
                },
            )
        return app, provider

    def prepare(self, app: Albedo) -> None:
        # An explicit reload also fetches models.dev. The fixture returns 404
        # so the daemon keeps the seeded shared catalog.
        app.write_extensions({"models": {"url": self.github.url + "/models.json"}})
        (app.home / "models.json").write_text(json.dumps(MODELS_DEV))
        app.env["COPILOT_GITHUB_WEB"] = self.github.url
        app.env["COPILOT_GITHUB_API"] = self.github.url

    def ask(self, app: Albedo, session: str, prompt: str) -> None:
        app.prompt(session, prompt).close()
        app.idle(session)

    def test_device_sign_in_stores_the_account_and_streams_chat_completions(
        self,
    ) -> None:
        app, provider = self.start(CHAT_MODEL, [text("from copilot")], token=None)
        login = operation_id()
        with app.api(
            f"/auth/logins/{login}",
            {"provider": "github-copilot", "flow": "browser", "values": {}},
            method="PUT",
        ) as response:
            json.load(response)

        # The device code arrives once GitHub answered the authorization start.
        deadline = time.monotonic() + 30
        while True:
            with app.api(f"/auth/logins/{login}") as response:
                state = json.load(response)
            if state.get("url") or state["state"] not in ("waiting", "exchanging"):
                break
            self.assertLess(time.monotonic(), deadline, state)
            time.sleep(0.05)
        if not state.get("url"):
            self.fail(state)
        self.assertTrue(state["url"].startswith(self.github.url), state)
        self.assertIn("ABCD-1234", json.dumps(state), state)

        self.github.authorize()
        while state["state"] in ("waiting", "exchanging"):
            with app.api(f"/auth/logins/{login}") as response:
                state = json.load(response)
            self.assertLess(time.monotonic(), deadline, state)
            time.sleep(0.05)
        if state["state"] != "complete":
            self.fail({"state": state, "seen": self.github.seen})

        # The account is stored as an OAuth credential, not a token.
        stored = json.loads((app.home / "creds.json").read_text())
        account = stored["accounts"]["github-copilot"]
        self.assertEqual(account["type"], "oauth", account)
        self.assertEqual(account["access"], ACCESS_TOKEN, account)
        self.assertEqual(account["accountId"], "octocat", account)

        session = app.session()
        self.ask(app, session, "hello")

        # The request carried a Copilot token GitHub traded for the access
        # token under its own client identity, never the GitHub token itself.
        exchanges = [
            entry
            for entry in self.github.requests("/copilot_internal/v2/token")
            if entry["headers"].get("authorization") == f"token {ACCESS_TOKEN}"
        ]
        self.assertTrue(exchanges, self.github.seen)
        self.assertEqual(exchanges[0]["headers"]["editor-version"], "vscode/1.104.1")
        self.assertEqual(
            exchanges[0]["headers"]["copilot-integration-id"], "vscode-chat"
        )

        [request] = provider.requests
        self.assertTrue(request["path"].endswith("/chat/completions"), request["path"])
        self.assertEqual(request["authorization"], f"Bearer {COPILOT_TOKEN}")
        headers = request["headers"]
        self.assertEqual(headers["editor-version"], "vscode/1.104.1")
        self.assertEqual(headers["editor-plugin-version"], "copilot-chat/0.30.0")
        self.assertEqual(headers["copilot-integration-id"], "vscode-chat")
        self.assertEqual(headers["x-github-api-version"], "2026-08-01")
        self.assertEqual(headers["x-initiator"], "user")
        self.assertEqual(request["request"]["model"], CHAT_MODEL)
        msg = request["request"]["messages"][-1]
        self.assertEqual(msg["role"], "user")
        self.assertEqual(strip_timestamp(msg["content"]), "hello")

        answers = [
            entry
            for entry in app.history(session)["items"]
            if entry["kind"] == "assistant"
        ]
        self.assertEqual(
            answers[-1]["content"], [{"kind": "text", "text": "from copilot"}]
        )

    def test_gpt5_models_stream_on_the_responses_route(self) -> None:
        app, provider = self.start(
            RESPONSES_MODEL, [text("from responses")], token="github-fixture-responses"
        )
        session = app.session()
        self.ask(app, session, "hello")
        [request] = provider.requests
        self.assertTrue(request["path"].endswith("/responses"), request["path"])
        self.assertEqual(request["authorization"], f"Bearer {COPILOT_TOKEN}")
        self.assertEqual(request["request"]["model"], RESPONSES_MODEL)
        self.assertIn("input", request["request"])
        self.assertNotIn("messages", request["request"])
        # Strict schemas are validated literally by Copilot; albedo's tools carry
        # optional properties, so they are offered non-strict.
        tools = request["request"]["tools"]
        self.assertTrue(tools, request["request"])
        self.assertTrue(all(tool["strict"] is False for tool in tools), tools)
        self.assertEqual(request["headers"]["x-initiator"], "user")

        answers = [
            entry
            for entry in app.history(session)["items"]
            if entry["kind"] == "assistant"
        ]
        self.assertEqual(
            answers[-1]["content"], [{"kind": "text", "text": "from responses"}]
        )

    def test_a_model_routes_by_the_endpoints_the_account_list_names(self) -> None:
        app, provider = self.start(
            LISTED_CHAT_MODEL, [text("from the list")], token="github-fixture-listed"
        )
        provider.catalog = {
            "data": [
                *API_MODELS["data"],
                {
                    "id": " " + LISTED_CHAT_MODEL.upper() + " ",
                    "policy": {"state": "disabled"},
                    "supported_endpoints": ["/responses"],
                    "capabilities": {"limits": {"max_context_window_tokens": 91000}},
                },
                {"id": " "},
            ]
        }
        # Until the list has been fetched the model's family decides; the
        # picker's fetch keeps what the list says each model is served on.
        with app.api(
            "/models?"
            + urllib.parse.urlencode(
                {"provider": "github-copilot", "endpoint": provider.url}
            )
        ) as response:
            listed = {item["id"]: item for item in json.load(response)["items"]}
        self.assertNotIn(" ", listed)
        self.assertEqual(listed[LISTED_CHAT_MODEL]["default_context_tokens"], 256000)

        session = app.session()
        self.ask(app, session, "hello")
        [request] = provider.requests
        self.assertTrue(request["path"].endswith("/chat/completions"), request["path"])
        self.assertIn("messages", request["request"])

    def test_rejected_refresh_preserves_copilot_limits_and_routes(self) -> None:
        app, provider = self.start(LISTED_CHAT_MODEL, [text("still on chat")])
        path = "/models?" + urllib.parse.urlencode(
            {"provider": "github-copilot", "endpoint": provider.url}
        )

        def context_window() -> int:
            with app.api(path) as response:
                models = json.load(response)["items"]
            return next(
                row["default_context_tokens"]
                for row in models
                if row["id"] == LISTED_CHAT_MODEL
            )

        self.assertEqual(context_window(), 256000)
        provider.catalog = {"data": None}
        session = app.session()
        with app.api(f"/sessions/{session}/reload", {"target": "models"}) as response:
            outcomes = json.load(response)["models"]
        self.assertIn(
            ("github-copilot", "failed"),
            [(item["provider"], item["state"]) for item in outcomes],
        )
        self.assertEqual(context_window(), 256000)
        self.ask(app, app.session(), "hello")
        [request] = provider.requests
        self.assertTrue(request["path"].endswith("/chat/completions"), request["path"])

    def test_gemini_reasoning_text_with_usage_is_saved_and_replayed_to_compaction(
        self,
    ) -> None:
        thought = "compare the two routes"
        frame = {
            "id": "copilot-thinking",
            "choices": [
                {
                    "index": 0,
                    "delta": {
                        "role": "assistant",
                        "content": "first answer",
                        "reasoning_text": thought,
                    },
                    "finish_reason": None,
                }
            ],
            "usage": {"prompt_tokens": 10, "completion_tokens": 5},
        }
        app, provider = self.start(
            CHAT_MODEL,
            [
                Reply(
                    "raw",
                    events=[
                        frame,
                        {
                            "id": "copilot-thinking",
                            "choices": [
                                {"index": 0, "delta": {}, "finish_reason": "stop"}
                            ],
                        },
                    ],
                ),
                text("second answer"),
            ],
        )
        session = app.session()
        self.ask(app, session, "first question")
        self.assertIn("first answer", json.dumps(app.history(session)))
        self.ask(app, session, "second question")
        provider.script = lambda _: text("older conversation summary")
        before = len(provider.requests)
        response = app.compact(session, {})
        self.assertEqual(response["state"], "compacted")
        self.assertTrue(
            any(
                message.get("reasoning_text") == thought
                for summary in provider.requests[before:]
                for message in summary["request"]["messages"]
            )
        )
        provider.script = lambda _: text("after compaction")
        self.ask(app, session, "keep going")
        history = app.history(session)["items"]
        self.assertTrue(
            any(
                entry["kind"] == "thinking" and thought in json.dumps(entry["content"])
                for entry in history
            )
        )
        self.assertIn("after compaction", json.dumps(history))

    def test_claude_models_stream_on_the_anthropic_messages_route(self) -> None:
        app, provider = self.start(
            MESSAGES_MODEL,
            [text("from messages")],
            token="github-fixture-messages",
        )
        session = app.session()
        self.ask(app, session, "hello")
        [request] = provider.requests
        self.assertTrue(request["path"].endswith("/v1/messages"), request["path"])
        self.assertEqual(request["authorization"], f"Bearer {COPILOT_TOKEN}")
        headers = request["headers"]
        self.assertEqual(headers["anthropic-version"], "2023-06-01")
        self.assertEqual(headers["anthropic-beta"], "interleaved-thinking-2025-05-14")
        self.assertNotIn("x-api-key", headers)
        # Five-minute writes only: no 1h ttl in the body.
        self.assertNotIn('"ttl"', json.dumps(request["request"]))
        self.assertEqual(request["request"]["model"], MESSAGES_MODEL)
        # The catalogue's ceiling, not the wire's 8192 default: a long answer
        # must not be cut off for a budget the turn never named.
        self.assertEqual(request["request"]["max_tokens"], 64000)
        self.assertIn("messages", request["request"])

        answers = [
            entry
            for entry in app.history(session)["items"]
            if entry["kind"] == "assistant"
        ]
        self.assertEqual(
            answers[-1]["content"], [{"kind": "text", "text": "from messages"}]
        )

    def test_a_model_only_the_accounts_list_describes_is_listed_and_selectable(
        self,
    ) -> None:
        """The account's list describes a model models.dev lacks, overrules it
        where they differ, and admits the model under a profile's saved level.
        Without those facts the write answers -32602, which an editor reports as
        "The agent did not accept the model".
        """
        app, provider = self.start(
            MESSAGES_MODEL,
            [text("from mai")],
            token="github-fixture-listed",
            effort="high",
        )
        endpoint = urllib.parse.quote(provider.url, safe="")
        with app.api(
            f"/models?provider=github-copilot&endpoint={endpoint}"
        ) as response:
            listed = {item["id"]: item for item in json.load(response)["items"]}
        fresh = listed[FRESH_MODEL]
        self.assertEqual(fresh["default_context_tokens"], 1050000)
        self.assertEqual(fresh["max_output_tokens"], 128000)
        self.assertEqual(
            [effort["id"] for effort in fresh["efforts"]],
            ["low", "medium", "high", "xhigh", "max"],
        )
        self.assertIn("the account's model list", fresh["source"])
        # The list wins where both describe a model.
        overlay = listed[OVERLAY_MODEL]
        self.assertEqual(overlay["default_context_tokens"], 1048576)
        self.assertEqual(overlay["max_output_tokens"], 65536)
        self.assertEqual(
            [effort["id"] for effort in overlay["efforts"]], ["low", "high"]
        )

        client = AcpClient(app.env)
        self.addCleanup(client.kill)
        self.acp(client, "initialize", {"protocolVersion": 1, "clientCapabilities": {}})
        created = self.acp(
            client, "session/new", {"cwd": str(app.workspace), "mcpServers": []}
        )
        offered = [
            choice["value"]
            for option in created["configOptions"]
            if option["id"] == "model"
            for choice in option["options"]
        ]
        target = [value for value in offered if value.rsplit("/", 1)[-1] == FRESH_MODEL]
        self.assertEqual(len(target), 1, offered)
        # The switch a saved profile level used to be refused for.
        self.acp(
            client,
            "session/set_config_option",
            {
                "sessionId": created["sessionId"],
                "configId": "model",
                "value": target[0],
            },
        )
        turn = self.acp(
            client,
            "session/prompt",
            {
                "sessionId": created["sessionId"],
                "prompt": [{"type": "text", "text": "hello"}],
            },
        )
        self.assertEqual(turn["stopReason"], "end_turn")
        [request] = provider.requests
        # Its route, at the profile's level.
        self.assertTrue(request["path"].endswith("/responses"), request["path"])
        self.assertEqual(request["request"]["reasoning"]["effort"], "high")

    def test_a_long_context_tier_that_costs_more_applies_only_when_raised(
        self,
    ) -> None:
        """A long-context tier that costs more applies only after /raise-cap.

        The session starts at the default tier's prompt budget, so compaction
        keeps the prompt under the tier's limit. The model's whole window stays
        available to /raise-cap. A long-context tier with the same prices
        changes nothing.
        """
        app, provider = self.start(
            COSTLIER_TIER_MODEL,
            [text("from gemini")],
            token="github-fixture-priced",
        )
        endpoint = urllib.parse.quote(provider.url, safe="")
        with app.api(
            f"/models?provider=github-copilot&endpoint={endpoint}"
        ) as response:
            listed = {item["id"]: item for item in json.load(response)["items"]}

        costlier = listed[COSTLIER_TIER_MODEL]
        self.assertEqual(costlier["default_context_tokens"], 200000)
        self.assertEqual(costlier["max_context_tokens"], 1048576)

        same = listed[SAME_PRICE_MODEL]
        self.assertEqual(same["default_context_tokens"], 1000000)
        self.assertIsNone(same["max_context_tokens"])

    def test_a_session_started_without_a_listing_starts_under_the_tier(
        self,
    ) -> None:
        """A saved profile resolves the tier the account's list describes.

        Nothing here calls /models: the session's own first request is what
        fetches the list. models.dev names the whole window, so a session that
        read models.dev alone would start at 1048576 and cross the price
        boundary without the user raising the cap.
        """
        app, provider = self.start(
            COSTLIER_TIER_MODEL,
            [text("first"), text("second")],
            token="github-fixture-tier",
        )
        session = app.session()

        def window() -> dict[str, Any]:
            with app.api(f"/sessions/{session}/context-window") as response:
                return json.load(response)

        self.ask(app, session, "how wide is this window")
        self.assertEqual(window()["effective_context_tokens"], 200000)

        with app.api("/settings/models") as response:
            json.load(response)
            etag = response.headers["ETag"]
        with app.api(
            "/settings/models",
            {"raised_caps": {COSTLIER_TIER_MODEL: True}},
            method="PATCH",
            headers={"If-Match": etag},
        ) as response:
            response.read()
        self.ask(app, session, "and now")
        self.assertEqual(window()["effective_context_tokens"], 1048576)

    def acp(
        self, client: AcpClient, method: str, params: dict[str, Any]
    ) -> dict[str, Any]:
        """An exchange the editor accepts; an error is the refusal it shows."""
        response = client.request(method, params).response
        self.assertNotIn("error", response, response)
        return response.get("result") or {}

    def test_the_picker_lists_only_the_models_the_account_may_pick(self) -> None:
        app, provider = self.start(CHAT_MODEL, [])
        endpoint = urllib.parse.quote(provider.url, safe="")
        with app.api(
            f"/models?provider=github-copilot&endpoint={endpoint}"
        ) as response:
            listed = json.load(response)
        self.assertEqual(
            sorted(item["id"] for item in listed["items"]),
            sorted(
                [
                    CHAT_MODEL,
                    RESPONSES_MODEL,
                    MESSAGES_MODEL,
                    FRESH_MODEL,
                    OVERLAY_MODEL,
                    COSTLIER_TIER_MODEL,
                    SAME_PRICE_MODEL,
                    LISTED_CHAT_MODEL,
                ]
            ),
        )

    @exclusive
    def test_rejected_session_token_invalidates_the_github_exchange_cache(self) -> None:
        github_token = "github-fixture-rejected-cache"
        app, provider = self.start(
            CHAT_MODEL, [error(401, "expired"), text("renewed")], token=github_token
        )
        endpoint = urllib.parse.quote(provider.url, safe="")
        with app.api(
            f"/models?provider=github-copilot&endpoint={endpoint}"
        ) as response:
            self.assertTrue(json.load(response)["items"])
        session = app.session()
        self.ask(app, session, "first")
        # The fake exchange returns the same session token. Rotation refuses to
        # resend it, but the exchange must still have been invalidated.
        exchanges = [
            entry
            for entry in self.github.requests("/copilot_internal/v2/token")
            if entry["headers"].get("authorization") == f"token {github_token}"
        ]
        self.assertEqual(len(exchanges), 2, exchanges)
        self.ask(app, session, "second")
        self.assertEqual(len(provider.requests), 2)
        self.assertEqual(
            provider.requests[-1]["headers"]["authorization"], f"Bearer {COPILOT_TOKEN}"
        )

    def test_a_pasted_github_token_is_saved_as_a_key_account_and_serves(self) -> None:
        """The other half of the sign-in: a pasted token enters as a key account.

        `/auth/keys` stores a key only for providers `key_accounts.providers`
        lists, so a Copilot profile with no saved account and no GITHUB_TOKEN
        depends on that entry to be usable at all.
        """
        app, provider = self.start(
            CHAT_MODEL, [text("from a pasted token")], token=None
        )
        account = operation_id()
        with app.api(
            f"/auth/keys/{account}",
            {
                "provider": "github-copilot",
                "endpoint": provider.url,
                "api_key": "github-fixture-pasted",
                "label": "fixture",
            },
            method="PUT",
        ) as response:
            saved = json.load(response)
        self.assertEqual(saved["kind"], "key")

        session = app.session()
        self.ask(app, session, "where do you run")
        answers = [
            entry
            for entry in app.history(session)["items"]
            if entry["kind"] == "assistant"
        ]
        self.assertEqual(
            answers[-1]["content"], [{"kind": "text", "text": "from a pasted token"}]
        )


def scripting(replies: list[Reply]) -> Callable[[dict[str, Any]], Reply]:
    def reply(request: dict[str, Any]) -> Reply:
        return replies.pop(0) if replies else text("done")

    return reply
