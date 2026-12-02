"""Signing the last ChatGPT account out stops offering its models.

The sign-out keeps the profile, so signing in again brings it back, and the
catalog keeps each account's cached model list. Before this the cached list of
the signed-out account was still offered: the picker showed models no account
could serve, and an agent choosing a model for a child could pick one. The
sign-out, the credential store and the catalog only meet in the daemon.
"""

import hashlib
import json
import time
import unittest

from harness import Albedo, Provider, exclusive, text


# exclusive: seeds global credentials and the ChatGPT model cache
@exclusive
class SignOutTest(unittest.TestCase):
    def prepare(self, app):
        now = int(time.time() * 1000)
        app.store_secrets(
            "accounts",
            {
                "openai-codex": [
                    {
                        "type": "oauth",
                        "_albedo_account_id": "one",
                        "access": "dummy-access",
                        "refresh": "dummy-refresh",
                        "accountId": "acct-one",
                        "expires": 9999999999999,
                    }
                ]
            },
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

    def models(self, app, query):
        with app.api(f"/models?{query}") as response:
            return [model["id"] for model in json.load(response)["items"]]

    def test_a_signed_out_accounts_models_are_no_longer_offered(self):
        provider = Provider(lambda _request: text("ok"))
        self.addCleanup(provider.close)
        app = Albedo(
            provider,
            prepare=self.prepare,
            providers={
                "fixture": {
                    "extension": "openai",
                    "baseUrl": provider.url,
                    "apiKey": "fixture-key",
                    "model": "fixture-model",
                    "protocol": "chat_completions",
                },
                "codex": {
                    "extension": "codex",
                    "model": "fixture-codex",
                    "protocol": "responses",
                    "accountId": "one",
                },
            },
        ).__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        for query in ("provider_profile=codex", "provider=codex"):
            self.assertEqual(self.models(app, query), ["fixture-codex"], query)

        with app.api("/auth/accounts/one", method="DELETE") as response:
            self.assertEqual(response.status, 204)

        for query in ("provider_profile=codex", "provider=codex"):
            self.assertEqual(self.models(app, query), [], query)
        # The profile stays for the next sign-in, on automatic selection.
        with app.api("/settings/providers") as response:
            profile = json.load(response)["profiles"]["codex"]
        self.assertIsNone(profile["account_id"], profile)
        self.assertEqual(profile["model"], "fixture-codex", profile)


if __name__ == "__main__":
    unittest.main()
