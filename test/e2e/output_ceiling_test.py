"""Every request carries the model's catalogued output ceiling, or none.

Catches a provider whose request falls back to a wire default instead of the
model's own ceiling: OpenCode Go and GitHub Copilot turns stopped at exactly
8192 output tokens, the Anthropic Messages encoder's old default, though the
catalogue said 128000. The ceiling is filled once for every provider, so each
one the fake provider can drive is checked here with a ceiling no wire would
pick by itself. GitHub Copilot is checked in github_copilot_test.py (its
sign-in needs a fake GitHub); Claude, Codex, Bedrock, Vertex and Antigravity
reach fixed or signed endpoints the fake cannot stand in for.

The catalogue is daemon-wide, so the class is exclusive.
"""

import json
import unittest

from harness import Albedo, Provider, Reply, exclusive_class, text

# A profile name, its extension and protocol, the model, the field its wire
# carries the limit in, and the model's catalogued ceiling.
CASES = [
    (
        "openai-chat",
        "openai",
        "chat_completions",
        "chat-model",
        "max_completion_tokens",
        11111,
    ),
    (
        "openai-responses",
        "openai",
        "responses",
        "responses-model",
        "max_output_tokens",
        22222,
    ),
    (
        "opencode-go-chat",
        "opencode-go",
        "chat_completions",
        "glm-fixture",
        "max_completion_tokens",
        33333,
    ),
    (
        "opencode-go-messages",
        "opencode-go",
        "chat_completions",
        "claude-go-fixture",
        "max_tokens",
        44444,
    ),
    (
        "opencode-zen",
        "opencode-zen",
        "chat_completions",
        "zen-fixture",
        "max_completion_tokens",
        55555,
    ),
    ("mistral", "mistral", "chat_completions", "mistral-fixture", "max_tokens", 66666),
    (
        "perplexity",
        "perplexity",
        "responses",
        "openai/gpt-fixture",
        "max_output_tokens",
        77777,
    ),
]

LIMIT_FIELDS = {"max_tokens", "max_completion_tokens", "max_output_tokens"}


def limits(context, output):
    return {"limit": {"context": context, "output": output}}


MODELS_DEV = {
    # Every fixture endpoint is on loopback, so this namespace answers for each
    # profile no catalogue of its own claims.
    "fixture": {
        "id": "fixture",
        "name": "Fixture",
        "api": "http://127.0.0.1",
        "models": {
            "chat-model": limits(200000, 11111),
            "responses-model": limits(200000, 22222),
            "glm-fixture": limits(200000, 33333),
            "claude-go-fixture": limits(200000, 44444),
            "zen-fixture": limits(200000, 55555),
            # A ceiling as large as the window bounds nothing.
            "wide-model": limits(100000, 100000),
        },
    },
    "mistral": {
        "id": "mistral",
        "name": "Mistral",
        "models": {"mistral-fixture": limits(200000, 66666)},
    },
    # Perplexity's ids are its trainers'.
    "openai": {
        "id": "openai",
        "name": "OpenAI",
        "models": {"gpt-fixture": limits(200000, 77777)},
    },
}


def anthropic_events(answer, stop="end_turn"):
    """An Anthropic Messages stream carrying `answer` as text."""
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
        {
            "type": "message_delta",
            "delta": {"stop_reason": stop, "stop_sequence": None},
            "usage": {"output_tokens": 5},
        },
        {"type": "message_stop"},
    ]


def answer(request):
    if request.get("model", "").startswith("claude"):
        return Reply("text", events=anthropic_events("ok"))
    return text("ok")


def cut_off(_request):
    """A Chat Completions answer that stops at its output limit."""
    chunk = {"id": "fixture", "choices": [{"index": 0, "delta": {"content": "half"}}]}
    stop = {
        "id": "fixture",
        "choices": [{"index": 0, "delta": {}, "finish_reason": "length"}],
    }
    return Reply("text", events=[chunk, stop])


@exclusive_class
class OutputCeilingTests(unittest.TestCase):
    def start(self, profiles, script=answer):
        """One provider per profile, each `(name, extension, protocol, model)`."""
        providers = {}
        configured = {}
        for name, extension, protocol, model in profiles:
            provider = Provider(script, catalog={"data": [{"id": model}]})
            self.addCleanup(provider.close)
            providers[name] = provider
            configured[name] = {
                "extension": extension,
                "baseUrl": provider.url,
                "apiKey": f"{name}-key",
                "model": model,
                "protocol": protocol,
            }

        def offline(app):
            (app.home / "models.json").write_text(json.dumps(MODELS_DEV))
            (app.home / "models.json.index").unlink(missing_ok=True)
            app.write_extensions({"models": {"refreshHours": 0}})

        app = Albedo(
            next(iter(providers.values())), providers=configured, prepare=offline
        )
        app.__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        return app, providers

    def turn(self, app, profile):
        """Runs one turn on `profile` and returns the errors it ended with."""
        app.profile = profile
        session = app.session()
        app.prompt(session, "say ok").close()
        snapshot = app.idle(session)
        return [
            line["text"]
            for line in snapshot["activity"]["lines"]
            if line["kind"] == "error"
        ]

    def test_every_provider_sends_the_models_catalogued_ceiling(self):
        app, providers = self.start([case[:4] for case in CASES])
        for name, _, _, model, field, ceiling in CASES:
            with self.subTest(provider=name):
                self.assertEqual(self.turn(app, name), [])
                [request] = providers[name].requests
                body = request["request"]
                self.assertEqual(body["model"], model)
                # Exactly the catalogue's number, in the one field its wire
                # names: a wire default would be some other number.
                self.assertEqual(body[field], ceiling)
                self.assertEqual(LIMIT_FIELDS & body.keys(), {field})

    def test_a_model_without_a_usable_ceiling_is_sent_no_limit(self):
        app, providers = self.start(
            [
                ("unknown-chat", "openai", "chat_completions", "unknown-model"),
                ("unknown-responses", "openai", "responses", "unknown-model"),
                ("wide", "openai", "chat_completions", "wide-model"),
            ]
        )
        for name, provider in providers.items():
            with self.subTest(provider=name):
                self.assertEqual(self.turn(app, name), [])
                [request] = provider.requests
                self.assertEqual(LIMIT_FIELDS & request["request"].keys(), set())

    def test_a_wire_that_requires_a_limit_names_the_missing_ceiling(self):
        app, providers = self.start(
            [("messages", "opencode-go", "chat_completions", "claude-uncatalogued")]
        )
        [failure] = self.turn(app, "messages")
        self.assertIn("Anthropic Messages requires an output limit", failure)
        self.assertIn("claude-uncatalogued", failure)
        # Nothing reached the provider with a number standing in for it.
        self.assertEqual(providers["messages"].requests, [])

    def test_a_turn_cut_off_at_its_limit_names_the_limit_and_its_source(self):
        app, _ = self.start(
            [("chat", "openai", "chat_completions", "chat-model")], script=cut_off
        )
        # The error's first line; the partial answer follows it.
        failure = self.turn(app, "chat")[0]
        self.assertIn(
            "LengthLimit at the 11111-token output limit albedo sent", failure
        )
        self.assertIn("models.dev catalog", failure)


if __name__ == "__main__":
    unittest.main()
