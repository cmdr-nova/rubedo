"""Bedrock API mode scopes only efforts, never cached limits or credentials.

Catalogs are seeded locally. The normal fake OpenAI endpoint is loopback;
no native provider request or real credential helper is needed for metadata.
"""

import json
import sys
import unittest
import urllib.error
import urllib.parse
from pathlib import Path
from typing import Any

from harness import Albedo, Provider, exclusive_class, operation_id, text

KNOWN = "anthropic.claude-opus-4-6-v1"
UNKNOWN = "unknown-thinking-model"
OPAQUE = (
    "arn:aws:bedrock:us-east-1:123456789012:application-inference-profile/"
    "anthropic.claude-opus-4-6-v1"
)
ENDPOINT = "https://bedrock-runtime.us-east-1.amazonaws.com"
GENERIC = ["minimal", "high", "invented"]
# The catalog leaves out a level albedo has no effort for.
LISTED = ["minimal", "high"]
VERIFIED = ["low", "medium", "high", "max"]


# exclusive: seeds the global model cache and saved API-mode profiles
@exclusive_class
class BedrockEffortCatalogTests(unittest.TestCase):
    calls: Path

    def setUp(self) -> None:
        self.provider = Provider(lambda _request: text("ok"))
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            catalog = {
                "bedrock": {
                    "api": ENDPOINT,
                    "models": {
                        model: {
                            "id": model,
                            "limit": {"context": 123456, "output": 4096},
                            "modalities": {"input": ["text", "image"]},
                            "reasoning_options": [
                                {"type": "effort", "values": GENERIC}
                            ],
                        }
                        for model in (KNOWN, UNKNOWN, OPAQUE)
                    },
                }
            }
            (app.home / "models.json").write_text(json.dumps(catalog))
            app.write_extensions({"models": {"refreshHours": 0}})
            self.calls = app.root / "credential-calls"
            helper = app.root / "credential-helper.py"
            helper.write_text(
                "import pathlib,sys\n"
                f"pathlib.Path({str(self.calls)!r}).open('a').write('called\\n')\n"
                "sys.exit(7)\n"
            )
            aws = app.root / "aws-config"
            aws.write_text(
                "[profile fixture]\nregion = us-east-1\n"
                f'credential_process = "{sys.executable}" "{helper}"\n'
            )
            app.daemon.env.update(
                AWS_PROFILE="fixture",
                AWS_CONFIG_FILE=str(aws),
                AWS_SHARED_CREDENTIALS_FILE=str(app.root / "absent-credentials"),
                AWS_ACCESS_KEY_ID="",
                AWS_SECRET_ACCESS_KEY="",
                AWS_SESSION_TOKEN="",
                AWS_BEARER_TOKEN_BEDROCK="",
            )

        def profile(
            extension: str = "bedrock", api: str | None = None
        ) -> dict[str, Any]:
            return {
                "extension": extension,
                "baseUrl": ENDPOINT,
                "model": KNOWN,
                "protocol": "chat_completions",
                **({"api": api} if api else {}),
            }

        self.app = Albedo(
            self.provider,
            prepare=prepare,
            providers={
                "converse": profile(api="converse"),
                "messages": profile(api="messages"),
                "legacy": profile(),
                "other": profile(extension="openai", api="converse"),
            },
        ).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def read(self, path: str) -> dict[str, Any]:
        with self.app.api(path) as response:
            return json.load(response)

    def models(self, **query: Any) -> list[dict[str, Any]]:
        return self.read("/models?" + urllib.parse.urlencode(query))["items"]

    def efforts(self, model: dict[str, Any]) -> list[str]:
        return [row["id"] for row in model["efforts"]]

    def session(self, profile: str, model: str) -> str:
        identity = operation_id()
        with self.app.api(
            f"/sessions/{identity}",
            {
                "kind": "new",
                "workspace": str(self.app.workspace),
                "provider_profile": profile,
                "model": model,
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        ) as response:
            return json.load(response)["id"]

    def change(self, identity: str, fields: dict[str, Any]) -> dict[str, Any]:
        route = f"/sessions/{identity}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        with self.app.api(
            route, fields, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response)

    def test_profile_catalog_list_manual_and_legacy_are_consistent(self) -> None:
        [generic] = self.models(provider="bedrock", model=KNOWN)
        self.assertEqual(self.efforts(generic), LISTED)
        self.assertEqual(generic["cyber_access"]["status"], "unsupported")
        rows = {row["id"]: row for row in self.models(provider_profile="converse")}
        self.assertEqual(set(rows), {KNOWN, UNKNOWN, OPAQUE})
        for model, expected in ((KNOWN, VERIFIED), (UNKNOWN, []), (OPAQUE, [])):
            with self.subTest(model=model):
                [manual] = self.models(provider_profile="converse", model=model)
                self.assertEqual(manual, rows[model])
                self.assertEqual(manual["cyber_access"]["status"], "unsupported")
                self.assertEqual(self.efforts(manual), expected)
                # Only effort changes. Existing catalog windows remain facts.
                [prior] = self.models(
                    provider="bedrock", endpoint=ENDPOINT, model=model
                )
                self.assertEqual(
                    {k: v for k, v in manual.items() if k != "efforts"},
                    {k: v for k, v in prior.items() if k != "efforts"},
                )
                self.assertEqual(manual["default_context_tokens"], 123456)
                self.assertEqual(manual["max_output_tokens"], 4096)
        for profile in ("messages", "legacy", "other"):
            [manual] = self.models(provider_profile=profile, model=KNOWN)
            self.assertEqual(self.efforts(manual), LISTED)
        # Even missing metadata cannot create guessed Converse levels.
        [known] = self.models(
            provider_profile="converse", model="us.amazon.nova-2-lite-v1:0"
        )
        self.assertEqual(self.efforts(known), ["low", "medium", "high"])
        [unknown] = self.models(provider_profile="converse", model="gpt-5-unlisted")
        self.assertEqual(unknown["efforts"], [])
        self.assertFalse(self.calls.exists(), "metadata must not authenticate")

    def test_session_defaults_validation_and_model_changes_match_catalog(self) -> None:
        identity = self.session("converse", KNOWN)
        route = f"/sessions/{identity}/configuration"
        self.assertEqual(self.read(route)["effort"], "inherit")
        for effort in ("low", "high", "max"):
            self.change(identity, {"effort": effort})
            self.assertEqual(self.read(route)["effort"], effort)
        before = self.read(route)
        with self.assertRaises(urllib.error.HTTPError) as invalid:
            self.change(identity, {"effort": "invented"})
        self.assertEqual(invalid.exception.code, 400)
        self.assertEqual(self.read(route), before)
        with self.assertRaises(urllib.error.HTTPError) as unsupported_switch:
            self.change(identity, {"model": UNKNOWN})
        self.assertEqual(unsupported_switch.exception.code, 400)
        self.assertEqual(self.read(route), before)
        self.change(identity, {"model": UNKNOWN, "effort": "default"})
        self.assertEqual(self.read(route)["effort"], "default")
        with self.assertRaises(urllib.error.HTTPError) as unsupported:
            self.change(identity, {"effort": "high"})
        self.assertEqual(unsupported.exception.code, 400)
        self.change(identity, {"model": KNOWN})
        self.assertEqual(self.read(route)["effort"], "default")
        opaque = self.session("converse", OPAQUE)
        self.assertEqual(
            self.read(f"/sessions/{opaque}/configuration")["effort"], "inherit"
        )
        for profile in ("messages", "legacy", "other"):
            legacy = self.session(profile, KNOWN)
            self.assertEqual(
                self.read(f"/sessions/{legacy}/configuration")["effort"],
                "inherit",
            )
        self.assertFalse(self.calls.exists(), "local selection must not authenticate")

    def test_settings_keep_api_mode_and_invalid_mode_cannot_advertise(self) -> None:
        profiles = self.read("/settings/providers")["profiles"]
        self.assertEqual(profiles["converse"]["api"], "converse")
        self.assertEqual(profiles["messages"]["api"], "messages")
        settings = self.app.home / "config.json"
        config = json.loads(settings.read_text())
        config["providers"]["invalid"] = {
            **config["providers"]["converse"],
            "api": "typo",
        }
        settings.write_text(json.dumps(config))
        with self.assertRaises(urllib.error.HTTPError) as invalid:
            self.models(provider_profile="invalid", model=KNOWN)
        self.assertEqual(invalid.exception.code, 409)
        self.assertFalse(self.calls.exists())
