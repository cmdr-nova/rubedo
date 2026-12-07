"""Read-only context inspection against actual model requests and catalog data."""

import json
import unittest
import urllib.error
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    conversation,
    exclusive,
    operation_id,
    python,
    system_prompt,
    text,
)

SECRET = "credential-must-never-appear-in-inspector"
CATALOG = {
    "fixture-cloud": {
        "id": "fixture-cloud",
        "name": "Fixture Cloud",
        "env": ["FIXTURE_API_KEY"],
        "api": "http://127.0.0.1/v1",
        "models": {
            "fixture": {
                "id": "fixture",
                "limit": {"context": 200000, "output": 8000},
                "modalities": {"input": ["text"]},
            }
        },
    }
}


# exclusive: replaces the global models catalog and asserts catalog resolution
@exclusive
class ContextTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tool_outputs = []

        def reply(request: dict[str, Any]) -> Reply:
            messages = request.get("input", [])
            if messages and messages[-1].get("type") == "function_call_output":
                self.tool_outputs.append(json.dumps(messages[-1]))
                return text("done", usage={"input_tokens": 20, "output_tokens": 1})
            if "probe compact-at via python" in json.dumps(request):
                return python(
                    "state = await commands.compact_at()\n"
                    "assert state['context_window'] == 50000, state\n"
                    "assert state['effective_context_tokens'] == 50000, state\n"
                    "set = await commands.compact_at('100k')\n"
                    "assert set['context_window'] == 100000, set\n"
                    "try:\n"
                    "    await commands.compact_at('nope')\n"
                    "    assert False, 'an unreadable window must refuse'\n"
                    "except CommandsError:\n"
                    "    pass\n"
                    "await commands.compact_at('default')\n"
                    "state = await commands.compact_at()\n"
                    "assert state['context_window'] is None, state\n"
                    "await commands.compact_at('50000')\n"
                    "print('COMPACT_AT_PROBE_OK')"
                )
            if "without provider usage" in json.dumps(request):
                return Reply("text", "done", usage=None)
            return text("done", usage={"input_tokens": 20, "output_tokens": 1})

        self.provider = Provider(reply, catalog=CATALOG)
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            (app.home / "models.json").unlink(missing_ok=True)
            app.write_extensions(
                {
                    "models": {
                        "url": self.provider.url + "/models.json",
                        "refreshHours": 24,
                    }
                }
            )

        self.app = Albedo(
            self.provider,
            protocol="responses",
            prepare=prepare,
            providers={
                "fixture": {
                    "baseUrl": self.provider.url + "/v1",
                    "apiKey": SECRET,
                    "model": "fixture",
                    "protocol": "responses",
                },
            },
        )
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()
        self.route = f"/sessions/{self.session}/context"

    def read(self, route: str) -> dict[str, Any]:
        with self.app.api(route) as response:
            return json.load(response)

    def turn(self, message: str) -> None:
        self.app.prompt(self.session, message).close()
        self.app.idle(self.session)

    def test_pending_inspection_is_read_only_and_snapshot_matches_request(self) -> None:
        pending = self.read(self.route)
        self.assertEqual(pending["state"], "pending")
        self.assertIsNone(pending["snapshot_id"])
        self.assertIsNone(pending["compaction"]["trigger_tokens"])
        self.assertEqual(set(pending["reason"]), {"code", "detail"})
        self.assertEqual(pending["reason"]["code"], "context_pending")
        self.assertIsInstance(pending["reason"]["detail"], str)
        self.assertTrue(pending["reason"]["detail"].strip())
        self.assertLessEqual(len(pending["reason"]["detail"]), 4096)
        self.assertEqual(self.provider.requests, [])
        self.turn("inspect exact composition")
        self.assertEqual(len(self.provider.requests), 1)
        sent = self.provider.requests[0]["request"]
        snapshot = self.read(self.route)
        self.assertEqual(snapshot["state"], "ready")
        self.assertIsNone(snapshot["reason"])
        self.assertEqual(
            (snapshot["provider"], snapshot["model"]), ("fixture", "fixture")
        )
        self.assertEqual(snapshot["context_window_tokens"], 200000)
        compaction = snapshot["compaction"]
        self.assertEqual(compaction["provider_input_tokens"], 20)
        self.assertIsNone(compaction["provider_cached_input_tokens"])
        # The request was estimated when prepared; its reply's usage then
        # measured it.
        self.assertEqual(
            compaction["size"],
            {
                "tokens": 20,
                "measured": {"tokens": 20, "source": "reported_usage"},
                "estimated": None,
            },
        )
        self.assertEqual(compaction["status"], "not_needed")
        self.assertEqual(compaction["input_limit_tokens"], 200000)
        self.assertEqual(compaction["trigger_tokens"], 160000)
        self.assertIn("fixture-cloud", compaction["source"])
        self.assertIn("models.dev catalog", compaction["source"])
        self.assertIn("<extension-context", system_prompt(sent))
        self.assertNotIn("<extension-context", json.dumps(conversation(sent)))
        self.assertTrue(
            all(
                section["preview"]["text"]
                and len(section["preview"]["text"].encode()) <= 1024
                for section in snapshot["sections"]
            )
        )
        self.assertNotIn(SECRET, json.dumps(snapshot))

        pages = {}
        for section in snapshot["sections"]:
            parts = [
                self.read(
                    self.route
                    + "/"
                    + snapshot["snapshot_id"]
                    + "/sections/"
                    + section["id"]
                    + "?page="
                    + str(page)
                )
                for page in range(section["page_count"])
            ]
            self.assertTrue(all(len(part["text"].encode()) <= 32768 for part in parts))
            self.assertTrue(
                all(part["snapshot_id"] == snapshot["snapshot_id"] for part in parts)
            )
            pages[section["id"]] = "".join(part["text"] for part in parts)
        self.assertEqual(pages["instructions"], system_prompt(sent))
        self.assertEqual(json.loads(pages["tools"]), sent["tools"])
        self.assertIn("inspect exact composition", pages["history"])
        self.assertNotIn(SECRET, json.dumps(pages))
        self.assertEqual(len(self.provider.requests), 1)

    def test_a_session_window_outranks_the_catalog_and_can_be_cleared(self) -> None:
        def create(window: int) -> tuple[str, Any]:
            session = operation_id()
            return session, self.app.api(
                f"/sessions/{session}",
                {
                    "kind": "new",
                    "workspace": str(self.app.workspace),
                    "provider_profile": self.app.profile,
                    "context_window": window,
                },
                method="PUT",
                headers={"If-None-Match": "*"},
            )

        with self.assertRaises(urllib.error.HTTPError) as rejected:
            create(0)[1].close()
        self.assertEqual(rejected.exception.code, 400)

        session, response = create(50000)
        response.close()
        configuration = f"/sessions/{session}/configuration"
        with self.app.api(configuration) as response:
            self.assertEqual(json.load(response)["context_window"], 50000)
        window = self.read(f"/sessions/{session}/context-window")
        self.assertEqual(window["context_window"], 50000)
        self.assertEqual(window["effective_context_tokens"], 50000)
        self.assertEqual(window["model_context_tokens"], 200000)
        self.assertEqual(window["source"], "session")
        self.assertIn("50000-token window", window["message"])
        self.app.prompt(session, "probe compact-at via python").close()
        self.app.idle(session)
        self.assertTrue(
            any("COMPACT_AT_PROBE_OK" in output for output in self.tool_outputs),
            self.tool_outputs,
        )
        snapshot = self.read(f"/sessions/{session}/context")
        self.assertEqual(snapshot["context_window_tokens"], 50000)
        self.assertEqual(snapshot["compaction"]["input_limit_tokens"], 50000)
        self.assertIn("this session's context window", snapshot["compaction"]["source"])

        # The probe saved the window three times, so the revision moved on.
        with self.app.api(configuration) as response:
            response.read()
            etag = response.headers["ETag"]
        with self.app.api(
            configuration,
            {"context_window": None},
            method="PATCH",
            headers={"If-Match": etag},
        ) as response:
            json.load(response)
        with self.app.api(configuration) as response:
            self.assertIsNone(json.load(response)["context_window"])
        # Clearing the session window invalidates the prepared context snapshot;
        # a session without a kernel rebuilds it on demand under the new window.
        snapshot = self.read(f"/sessions/{session}/context")
        if snapshot["state"] == "ready":
            self.assertEqual(snapshot["context_window_tokens"], 200000)
        else:
            self.assertEqual(snapshot["state"], "pending")
        # The window answers without a prepared request.
        window = self.read(f"/sessions/{session}/context-window")
        self.assertIsNone(window["context_window"])
        self.assertEqual(window["effective_context_tokens"], 200000)
        self.assertEqual(window["source"], "model")
        with self.assertRaises(urllib.error.HTTPError) as missing:
            self.read(f"/sessions/{operation_id()}/context-window")
        self.assertEqual(missing.exception.code, 404)
        self.app.prompt(session, "back to the catalog window").close()
        self.app.idle(session)
        compaction = self.read(f"/sessions/{session}/context")["compaction"]
        self.assertEqual(compaction["input_limit_tokens"], 200000)

        # A local context-limits.json entry caps the default window while keeping
        # the catalog ceiling as max_context_tokens so /raise-cap can restore it.
        limits_file = self.app.home / "context-limits.json"
        limits_file.write_text(
            json.dumps(
                {
                    "version": 1,
                    "entries": [
                        {
                            "id": "fixture-cap",
                            "match": {"model": "fixture"},
                            "contextTokens": 100000,
                            "note": "custom default window",
                        }
                    ],
                }
            )
        )
        self.addCleanup(limits_file.unlink, missing_ok=True)
        models = self.read(f"/models?provider_profile={self.app.profile}")["items"]
        fixture_model = next(item for item in models if item["id"] == "fixture")
        self.assertEqual(fixture_model["default_context_tokens"], 100000)
        self.assertEqual(fixture_model["effective_context_tokens"], 100000)
        self.assertEqual(fixture_model["max_context_tokens"], 200000)
        self.assertFalse(fixture_model["raised"])
        window = self.read(f"/sessions/{session}/context-window")
        self.assertEqual(window["model_context_tokens"], 100000)
        self.assertEqual(window["effective_context_tokens"], 100000)

        self.app.prompt(session, "compact against context-limits.json").close()
        self.app.idle(session)
        limited = self.read(f"/sessions/{session}/context")
        self.assertEqual(limited["context_window_tokens"], 100000)
        self.assertEqual(limited["compaction"]["input_limit_tokens"], 100000)
        self.assertIn("context-limits (fixture-cap)", limited["compaction"]["source"])

    def test_a_model_compact_at_reaches_every_session_and_only_lowers(self) -> None:
        def fixture() -> dict[str, Any]:
            models = self.read(f"/models?provider_profile={self.app.profile}")["items"]
            return next(item for item in models if item["id"] == "fixture")

        def save(value: Any) -> dict[str, Any]:
            with self.app.api("/settings/models") as response:
                etag = response.headers["ETag"]
                response.read()
            with self.app.api(
                "/settings/models",
                {"compact_at": {fixture()["cap_key"]: value}},
                method="PATCH",
                headers={"If-Match": etag},
            ) as response:
                return json.load(response)

        def compaction(session: str) -> dict[str, Any]:
            self.app.prompt(session, "compact at the model's window").close()
            self.app.idle(session)
            return self.read(f"/sessions/{session}/context")["compaction"]

        self.assertIsNone(fixture()["compact_at"])
        for refused in (0, -5, "100k", 1.5, 100_000_001):
            with self.assertRaises(urllib.error.HTTPError, msg=refused) as error:
                save(refused)
            self.assertEqual(error.exception.code, 400, refused)
        self.assertIsNone(fixture()["compact_at"])

        settings = save(120000)
        self.assertEqual(
            settings["resource"]["value"]["compact_at"], {"fixture": 120000}
        )
        self.assertEqual(fixture()["compact_at"], 120000)
        self.assertEqual(fixture()["default_context_tokens"], 200000)
        self.assertEqual(fixture()["effective_context_tokens"], 120000)

        # A session that already ran, and one that did not exist yet, both
        # compact at the model's saved window.
        limited = compaction(self.session)
        self.assertEqual(limited["input_limit_tokens"], 120000)
        self.assertIn("compact-at", limited["source"])
        later = self.app.session()
        self.assertEqual(compaction(later)["input_limit_tokens"], 120000)
        window = self.read(f"/sessions/{later}/context-window")
        self.assertEqual(window["effective_context_tokens"], 120000)
        self.assertIn("saved for this model", window["message"])

        # A window past the model's own changes nothing.
        save(300000)
        self.assertEqual(fixture()["effective_context_tokens"], 200000)
        self.assertEqual(compaction(self.session)["input_limit_tokens"], 200000)

        save(None)
        self.assertIsNone(fixture()["compact_at"])
        self.assertEqual(compaction(later)["input_limit_tokens"], 200000)

    def test_combining_marks_cannot_make_context_pages_unbounded(self) -> None:
        message = "a" + "\u0301" * 20000
        self.turn(message)
        session = self.read(f"/sessions/{self.session}?tail=0")
        listed = next(
            item
            for item in self.read("/sessions")["items"]
            if item["id"] == self.session
        )
        for representation in (session, listed):
            for field in ("name", "automatic_name"):
                self.assertTrue(representation[field].startswith("a"))
                self.assertLessEqual(len(representation[field]), 4096)
        resource = session["configuration_resource"]
        configuration = self.read(resource["url"])
        self.assertEqual(configuration, resource["value"])
        self.assertIsNone(configuration["name"])
        self.assertEqual(listed["name"], session["name"])
        self.assertEqual(listed["automatic_name"], session["automatic_name"])
        snapshot = self.read(self.route)
        history = next(
            section for section in snapshot["sections"] if section["id"] == "history"
        )
        parts = []
        for page in range(history["page_count"]):
            part = self.read(
                self.route
                + "/"
                + snapshot["snapshot_id"]
                + "/sections/"
                + "history"
                + "?page="
                + str(page)
            )
            self.assertLessEqual(len(part["text"]), 8000)
            self.assertLessEqual(len(part["text"].encode()), 32000)
            parts.append(part["text"])
        self.assertGreater(len(parts), 1)
        history_text = "".join(parts)
        self.assertIn(message, history_text)
        self.assertEqual(history["preview"]["text"], history_text[:256])
        self.assertTrue(history["preview"]["truncated"])

    def test_usage_absence_model_selection_and_unknown_catalog_model(self) -> None:
        self.turn("without provider usage")
        compaction = self.read(self.route)["compaction"]
        self.assertIsNone(compaction["provider_input_tokens"])
        self.assertIsNotNone(compaction["size"])
        resource = self.read(f"/sessions/{self.session}")["configuration_resource"]
        with self.app.api(
            resource["url"],
            {"model": "changed-model"},
            method="PATCH",
            headers={"If-Match": resource["etag"]},
        ) as response:
            changed = json.load(response)
        self.assertEqual(changed["resource"]["value"]["model"], "changed-model")
        pending = self.read(self.route)
        self.assertEqual(pending["state"], "pending")
        self.assertIsNone(pending["snapshot_id"])
        self.assertEqual(len(self.provider.requests), 1)
        self.turn("a model outside the catalog")
        unknown = self.read(self.route)
        self.assertIsNone(unknown["context_window_tokens"])
        self.assertEqual(unknown["compaction"]["status"], "unknown")

        model = "changed-model"
        metadata = f"/models?provider_profile={self.app.profile}&model={model}"
        key = self.read(metadata)["items"][0]["cap_key"]
        with self.app.api("/settings/models") as response:
            etag = response.headers["ETag"]
        with self.app.api(
            "/settings/models",
            {"compact_at": {key: 300000}},
            method="PATCH",
            headers={"If-Match": etag},
        ) as response:
            response.read()
        window = f"/sessions/{self.session}/context-window"
        self.assertEqual(self.read(window)["effective_context_tokens"], 300000)
        self.assertEqual(
            self.read(metadata)["items"][0]["effective_context_tokens"], 300000
        )
        self.turn("use the saved window")
        self.assertEqual(self.read(self.route)["context_window_tokens"], 300000)

        facts = self.app.home / "model-facts.json"
        facts.write_text(
            json.dumps(
                {
                    "version": 1,
                    "entries": [
                        {
                            "id": "local-model",
                            "match": {
                                "extension": "openai",
                                "host": "127.0.0.1",
                                "model": model,
                            },
                            "context": {"tokens": 262144},
                        }
                    ],
                }
            )
        )
        self.addCleanup(facts.unlink, missing_ok=True)
        self.assertEqual(
            self.read(metadata)["items"][0]["default_context_tokens"], 262144
        )
        self.assertIsNone(
            self.read(
                "/models?provider=openai&endpoint=http://other.test&model=" + model
            )["items"][0]["default_context_tokens"]
        )
        self.assertEqual(self.read(window)["effective_context_tokens"], 262144)
        self.turn("use the endpoint's declared window")
        self.assertEqual(self.read(self.route)["context_window_tokens"], 262144)


class ContextReplayTest(unittest.TestCase):
    def test_inspection_preserves_replay_and_replaces_prior_request_for_both_protocols(
        self,
    ) -> None:
        for protocol in ("responses", "chat_completions"):
            with self.subTest(protocol=protocol):
                opaque = "opaque-replay-must-only-reach-provider"
                if protocol == "responses":
                    replay = {
                        "type": "reasoning",
                        "id": "fixed-reasoning",
                        "summary": [],
                        "encrypted_content": opaque,
                    }
                    message = {
                        "type": "message",
                        "role": "assistant",
                        "content": [{"type": "output_text", "text": "first answer"}],
                    }
                    initial = Reply(
                        "raw",
                        events=[
                            {
                                "type": "response.completed",
                                "response": {
                                    "id": "fixed-response",
                                    "status": "completed",
                                    "output": [replay, message],
                                    "usage": {
                                        "input_tokens": 31,
                                        "output_tokens": 2,
                                        "input_tokens_details": {"cached_tokens": 9},
                                    },
                                },
                            }
                        ],
                    )
                else:
                    replay = {
                        "role": "assistant",
                        "content": "first answer",
                        "reasoning_content": opaque,
                    }
                    initial = Reply(
                        "raw",
                        events=[
                            {
                                "id": "fixed-chat",
                                "choices": [
                                    {"index": 0, "delta": replay, "finish_reason": None}
                                ],
                            },
                            {
                                "id": "fixed-chat",
                                "choices": [
                                    {"index": 0, "delta": {}, "finish_reason": "stop"}
                                ],
                                "usage": {
                                    "prompt_tokens": 31,
                                    "completion_tokens": 2,
                                    "prompt_tokens_details": {"cached_tokens": 9},
                                },
                            },
                        ],
                    )

                def reply(request: dict[str, Any], initial: Reply = initial) -> Reply:
                    inputs = request.get("input", request.get("messages", []))
                    users = [item for item in inputs if item.get("role") == "user"]
                    return (
                        initial
                        if len(users) == 1
                        else Reply("text", "later answer", usage=None)
                    )

                provider = Provider(reply)
                try:
                    with Albedo(provider, protocol=protocol) as app:
                        session = app.session()
                        route = f"/sessions/{session}/context"

                        def inspect(
                            route: str = route,
                        ) -> tuple[dict[str, Any], dict[str, str]]:
                            with app.api(route) as response:
                                summary = json.load(response)
                            contents = {}
                            for section in summary.get("sections", []):
                                parts = []
                                for index in range(section["page_count"]):
                                    with app.api(
                                        route
                                        + "/"
                                        + summary["snapshot_id"]
                                        + "/sections/"
                                        + section["id"]
                                        + "?page="
                                        + str(index)
                                    ) as response:
                                        parts.append(json.load(response)["text"])
                                contents[section["id"]] = "".join(parts)
                            return summary, contents

                        app.prompt(session, "first request").close()
                        app.idle(session)
                        first, pages = inspect()
                        self.assertNotIn("first answer", pages["history"])
                        self.assertNotIn(opaque, json.dumps((first, pages)))
                        self.assertEqual(len(provider.requests), 1)
                        app.prompt(session, "replacement request").close()
                        app.idle(session)
                        second, pages = inspect()
                        with self.assertRaises(urllib.error.HTTPError) as obsolete:
                            app.api(
                                route
                                + "/"
                                + first["snapshot_id"]
                                + "/sections/"
                                + first["sections"][0]["id"]
                                + "?page="
                                + str(0)
                            )
                        self.assertEqual(obsolete.exception.code, 410)
                        self.assertEqual(
                            json.load(obsolete.exception)["code"], "context_changed"
                        )
                        self.assertIn("replacement request", pages["history"])
                        self.assertNotIn("later answer", pages["history"])
                        self.assertNotIn(opaque, json.dumps((second, pages)))
                        sent = provider.requests[-1]["request"]
                        inputs = sent.get("input", sent.get("messages", []))
                        self.assertIn(replay, inputs)
                        self.assertEqual(len(provider.requests), 2)
                        inspect()
                        self.assertEqual(len(provider.requests), 2)
                finally:
                    provider.close()
