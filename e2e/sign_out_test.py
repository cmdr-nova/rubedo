"""Signing the last account of a service out removes what the sign-in set up.

Before this the credential left ``creds.json`` and nothing else did: the
service's setup stayed in ``config.json``, stayed the default, and its models
were still offered, so the picker showed models no account could serve and an
agent choosing a model for a child could pick one, until the files were edited
by hand. Each service's sign-in, its credential store and the settings only
meet in the daemon, so every model sign-in is signed out here.
"""

import hashlib
import json
import time
import unittest
import urllib.error
from typing import Any

from harness import Albedo, Provider, exclusive, text

# Each model sign-in: its extension, and the creds.json store it saves under.
SERVICES = {
    "codex": "openai-codex",
    "claude": "anthropic",
    "antigravity": "google-antigravity",
    "github-copilot": "github-copilot",
    "mistral": "mistral",
    "opencode-go": "opencode-go",
}


def sign_in(service: str) -> dict[str, Any]:
    return {
        "type": "oauth",
        "_albedo_account_id": f"{service}-one",
        "access": "dummy-access",
        "refresh": "dummy-refresh",
        "accountId": "acct-one",
        "expires": 9999999999999,
    }


# exclusive: seeds global credentials and the ChatGPT model cache
@exclusive
class SignOutTest(unittest.TestCase):
    def prepare(self, app: Albedo) -> None:
        now = int(time.time() * 1000)
        app.store_secrets(
            "accounts",
            {store: [sign_in(service)] for service, store in SERVICES.items()},
        )
        (app.home / "codex-models.json").write_text(
            json.dumps(
                {
                    "clientVersion": "1.2.3",
                    "versionCheckedAt": now,
                    "accounts": {
                        "acct-one": {
                            "fetchedAt": now,
                            "clientVersion": "1.2.3",
                            "accessHash": hashlib.sha256(b"dummy-access")
                            .hexdigest()
                            .upper(),
                            "models": [
                                {"slug": "fixture-codex", "name": "Fixture Codex"}
                            ],
                        }
                    },
                }
            )
        )

    def start(self) -> Albedo:
        provider = Provider(lambda _request: text("ok"))
        self.addCleanup(provider.close)
        app = Albedo(
            provider,
            prepare=self.prepare,
            providers={
                # The first profile is the default.
                "codex": {
                    "extension": "codex",
                    "model": "fixture-codex",
                    "protocol": "responses",
                    "accountId": "codex-one",
                },
                "fixture": {
                    "extension": "openai",
                    "baseUrl": provider.url,
                    "apiKey": "fixture-key",
                    "model": "fixture-model",
                    "protocol": "chat_completions",
                },
                **{
                    service: {
                        "extension": service,
                        "model": f"{service}-model",
                        "protocol": "chat_completions",
                    }
                    for service in SERVICES
                    if service != "codex"
                },
            },
        ).__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        return app

    def models(self, app: Albedo, query: str) -> list[str]:
        with app.api(f"/models?{query}") as response:
            return [model["id"] for model in json.load(response)["items"]]

    def settings(self, app: Albedo) -> dict[str, Any]:
        with app.api("/settings/providers") as response:
            return json.load(response)

    def sign_out(self, app: Albedo, service: str) -> None:
        with app.api(f"/auth/accounts/{service}-one", method="DELETE") as response:
            self.assertEqual(response.status, 204)

    def test_the_last_sign_out_of_each_service_removes_its_setup(self) -> None:
        app = self.start()
        left = sorted([*SERVICES, "fixture"])
        self.assertEqual(sorted(self.settings(app)["profiles"]), left)
        self.assertEqual(self.settings(app)["default_profile"], "codex")
        for query in ("provider_profile=codex", "provider=codex"):
            self.assertEqual(self.models(app, query), ["fixture-codex"], query)

        for service in SERVICES:
            self.sign_out(app, service)
            left.remove(service)
            settings = self.settings(app)
            self.assertEqual(sorted(settings["profiles"]), left, service)
            # The default went with the first, and nothing replaces it.
            self.assertIsNone(settings["default_profile"], service)
            with self.assertRaises(urllib.error.HTTPError, msg=service) as refused:
                self.models(app, f"provider_profile={service}")
            self.assertEqual(refused.exception.code, 409, service)

        # The signed-out account's cached list is not offered to a new setup.
        self.assertEqual(self.models(app, "provider=codex"), [])
        # What the daemon holds no sign-in for is as it was.
        with app.api("/auth") as response:
            self.assertEqual(
                [a for a in json.load(response)["accounts"] if a["kind"] != "key"], []
            )
        fixture = self.settings(app)["profiles"]["fixture"]
        self.assertEqual(fixture["model"], "fixture-model", fixture)

    def test_a_service_with_another_account_keeps_its_setup(self) -> None:
        def prepare(app: Albedo) -> None:
            self.prepare(app)
            app.store_secrets(
                "accounts",
                {
                    "openai-codex": [
                        sign_in("codex"),
                        {
                            **sign_in("codex"),
                            "_albedo_account_id": "codex-two",
                            "access": "other-access",
                            "accountId": "acct-two",
                        },
                    ]
                },
            )

        provider = Provider(lambda _request: text("ok"))
        self.addCleanup(provider.close)
        app = Albedo(
            provider,
            prepare=prepare,
            providers={
                "codex": {
                    "extension": "codex",
                    "model": "fixture-codex",
                    "protocol": "responses",
                    "accountId": "codex-one",
                }
            },
        ).__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        self.sign_out(app, "codex")
        settings = self.settings(app)
        self.assertEqual(settings["default_profile"], "codex")
        # The pin went with the account: the setup selects from what is left.
        self.assertIsNone(settings["profiles"]["codex"]["account_id"], settings)
        # The signed-out account's cached list went with it.
        self.assertEqual(self.models(app, "provider_profile=codex"), [])


if __name__ == "__main__":
    unittest.main()
