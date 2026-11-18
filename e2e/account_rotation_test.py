"""Accounts rotate only when a profile names them, including saved and env keys.

Real requests catch accidental sibling fallback, missing account attribution, and
credentials leaked into public responses or persisted from the environment.
"""

import hashlib
import json
import threading
import time
import unittest
import urllib.error

from harness import (
    Albedo,
    Provider,
    error,
    exclusive,
    operation_id,
    quota_error,
    text,
)


# exclusive: mutates global accounts, provider settings, and daemon environment.
@exclusive
class AccountRotationTest(unittest.TestCase):
    def app_for(self, script=None, *, prepare=None, extension="openai", **binding):
        self.provider = Provider(script or (lambda _request: text("ok")))
        self.addCleanup(self.provider.close)
        app = Albedo(
            self.provider,
            prepare=prepare,
            providers={
                "fixture": {
                    "extension": extension,
                    "baseUrl": self.provider.url,
                    "model": "qwen-fixture"
                    if extension == "opencode-go"
                    else "fixture-model",
                    "protocol": "chat_completions",
                    **binding,
                }
            },
        ).__enter__()
        self.addCleanup(app.__exit__, None, None, None)
        return app

    def read(self, app, route):
        with app.api(route) as response:
            return json.load(response)

    def accounts(self, app):
        return self.read(app, "/auth")["accounts"]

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

    def save_key(self, app, key, *, label=None, account_id=None, endpoint=None):
        account_id = account_id or operation_id()
        body = {
            "provider": "openai",
            "endpoint": endpoint or self.provider.url,
            "api_key": key,
        }
        if label is not None:
            body["label"] = label
        with app.api(f"/auth/keys/{account_id}", body, method="PUT") as response:
            return response.status, json.load(response)

    def problem(self, app, route, *, method, code, body=None):
        with self.assertRaises(urllib.error.HTTPError) as caught:
            app.api(route, body, method=method)
        with caught.exception as response:
            self.assertEqual(response.code, 409)
            problem = json.load(response)
        self.assertEqual(problem["code"], code)
        return problem

    def turn(self, app, session=None):
        session = session or app.session(name="account rotation test")
        app.prompt(session, "which account").close()
        app.idle(session)
        return session

    def test_key_create_replay_conflict_rename_and_delete(self):
        app = self.app_for()
        status, account = self.save_key(app, "saved-secret")
        self.assertEqual(status, 201)
        account_id = account["id"]
        self.assertEqual(account["kind"], "key")
        self.assertEqual(account["source"], "saved")
        self.assertEqual(account["provider"], "openai")
        self.assertEqual(account["endpoint"], self.provider.url)
        self.assertEqual(
            account["label"], hashlib.sha256(b"saved-secret").hexdigest()[:8]
        )
        self.assertNotIn("saved-secret", json.dumps(account))
        status, replay = self.save_key(app, "saved-secret", account_id=account_id)
        self.assertEqual((status, replay), (200, account))
        self.problem(
            app,
            f"/auth/keys/{account_id}",
            method="PUT",
            code="conflict",
            body={
                "provider": "openai",
                "endpoint": self.provider.url,
                "api_key": "different-secret",
            },
        )
        duplicate = self.problem(
            app,
            f"/auth/keys/{operation_id()}",
            method="PUT",
            code="key_exists",
            body={
                "provider": "openai",
                "endpoint": self.provider.url,
                "api_key": "saved-secret",
            },
        )
        self.assertIn(account_id, duplicate["detail"])
        with app.api(
            f"/auth/accounts/{account_id}", {"label": "work"}, method="PATCH"
        ) as response:
            self.assertEqual(json.load(response)["label"], "work")
        self.patch_profile(app, account_id=account_id)
        self.turn(app)
        self.assertEqual(
            self.provider.requests[-1]["authorization"], "Bearer saved-secret"
        )
        self.assertEqual(
            {key: account[key] for key in ("email", "plan", "needs_sign_in")},
            {"email": None, "plan": None, "needs_sign_in": False},
        )
        # Signing out a pinned account succeeds and unpins the profile.
        with app.api(f"/auth/accounts/{account_id}", method="DELETE") as response:
            self.assertEqual(response.status, 204)
        self.assertNotIn(account_id, [row["id"] for row in self.accounts(app)])
        profile = self.read(app, "/settings/providers")["profiles"][app.profile]
        self.assertIsNone(profile["account_id"])

    def test_legacy_key_patch_reuses_account_and_null_only_unpins(self):
        app = self.app_for()
        profile = self.patch_profile(app, api_key="compatibility-secret")
        account_id = profile["account_id"]
        self.assertIsNotNone(account_id)
        self.assertTrue(profile["has_key"])
        self.assertIsNone(profile["account_ids"])
        same = self.patch_profile(app, api_key="compatibility-secret")
        self.assertEqual(same["account_id"], account_id)
        self.assertEqual([row["id"] for row in self.accounts(app)], [account_id])
        self.patch_profile(app, account_id=None, account_ids=[account_id])
        pinned = self.patch_profile(app, api_key="compatibility-secret")
        self.assertEqual(pinned["account_id"], account_id)
        self.assertIsNone(pinned["account_ids"])
        self.turn(app)
        self.assertEqual(
            self.provider.requests[-1]["authorization"], "Bearer compatibility-secret"
        )
        cleared = self.patch_profile(app, api_key=None)
        self.assertIsNone(cleared["account_id"])
        self.assertFalse(cleared["has_key"])
        self.assertIn(account_id, [row["id"] for row in self.accounts(app)])

    def test_explicit_rotation_retries_on_second_key_and_records_its_label(self):
        app = self.app_for(lambda _request: quota_error())
        _, first = self.save_key(app, "first-secret", label="first")
        # A different endpoint proves the account, not the profile, owns routing.
        arrived = threading.Event()
        release = threading.Event()
        self.addCleanup(release.set)

        def serve_second(_request):
            arrived.set()
            if not release.wait(10):
                raise AssertionError("second request was not released")
            return text("second served")

        second_provider = Provider(serve_second)
        self.addCleanup(second_provider.close)
        _, second = self.save_key(
            app, "second-secret", label="second", endpoint=second_provider.url
        )
        # Start with this account rather than the session's spread choice.
        creds = json.loads((app.home / "creds.json").read_text())
        for account in creds["accounts"]["openai"]:
            account["selected"] = account["_albedo_account_id"] == first["id"]
        app.store_secrets("accounts", creds["accounts"])
        self.patch_profile(app, account_ids=[first["id"], second["id"]])
        session = app.session(name="account rotation test")
        app.prompt(session, "which account").close()
        self.assertTrue(arrived.wait(10), "second account did not receive the request")
        try:
            with app.api(
                f"/auth/accounts/{second['id']}",
                {"label": "renamed while serving"},
                method="PATCH",
            ) as response:
                self.assertEqual(json.load(response)["label"], "renamed while serving")
        finally:
            release.set()
        app.idle(session)
        self.assertEqual(
            [r["authorization"] for r in self.provider.requests],
            ["Bearer first-secret"],
        )
        self.assertEqual(
            [r["authorization"] for r in second_provider.requests],
            ["Bearer second-secret"],
        )
        rows = self.read(app, f"/sessions/{session}/requests")["items"]
        self.assertEqual(rows[-1]["outcome"], "completed")
        self.assertEqual(rows[-1]["account_id"], "second")
        accounts = {row["id"]: row for row in self.accounts(app)}
        self.assertIsNotNone(accounts[first["id"]]["limited_until"])
        self.assertEqual(accounts[second["id"]]["rotated_by_profiles"], [app.profile])
        # A newly saved account is not silently added to the rotation.
        _, third = self.save_key(app, "third-secret", label="third")
        self.assertEqual(third["rotated_by_profiles"], [])
        profile = self.read(app, "/settings/providers")["profiles"][app.profile]
        self.assertEqual(profile["account_ids"], [first["id"], second["id"]])

    def test_plain_key_profile_never_falls_back_to_another_saved_key(self):
        app = self.app_for(lambda _request: quota_error())
        app.store_secrets("providers", {app.profile: {"apiKey": "own-secret"}})
        self.save_key(app, "unrelated-secret", label="unrelated")
        self.turn(app)
        self.assertTrue(self.provider.requests)
        self.assertEqual(
            {r["authorization"] for r in self.provider.requests}, {"Bearer own-secret"}
        )

    def test_plain_signin_never_switches_on_limit_or_rejection(self):
        def prepare(app):
            app.store_secrets(
                "accounts",
                {
                    "opencode-go": [
                        {
                            "type": "oauth",
                            "access": "other-access",
                            "refresh": "other-refresh",
                            "expires": int(time.time() * 1000) + 3600000,
                            "accountId": "other",
                        },
                        {
                            "type": "oauth",
                            "access": "selected-access",
                            "refresh": "selected-refresh",
                            "expires": int(time.time() * 1000) + 3600000,
                            "accountId": "selected",
                            "selected": True,
                            "server": self.provider.url,
                        },
                    ]
                },
            )

        app = self.app_for(
            lambda _request: [
                quota_error(),
                quota_error(),
                error(401, "revoked"),
            ],
            prepare=prepare,
            extension="opencode-go",
        )
        selected = next(row for row in self.accounts(app) if row["label"] == "selected")
        self.patch_profile(app, account_ids=None, account_id=selected["id"])
        unchanged = self.patch_profile(app, api_key=None)
        self.assertEqual(unchanged["account_id"], selected["id"])
        # Clear any startup migration's explicit rotation: this is a deliberate plain profile.
        self.patch_profile(app, account_id=None, account_ids=None)
        session = self.turn(app)
        self.turn(app, session)
        self.turn(app, session)
        model_requests = [row for row in self.provider.requests if row["model"]]
        self.assertEqual(len(model_requests), 3)
        self.assertEqual(
            {row["authorization"] for row in model_requests}, {"Bearer selected-access"}
        )
        rows = self.read(app, f"/sessions/{session}/requests")["items"]
        self.assertEqual([row["http_status"] for row in rows], [429, 429, 401])

    def test_environment_key_is_visible_used_read_only_and_never_saved(self):
        def prepare(app):
            app.env["ALBEDO_FIXTURE_API_KEY"] = "environment-secret"
            (app.home / "models.json").write_text(
                json.dumps(
                    {
                        "fixture-env": {
                            "api": self.provider.url,
                            "env": ["ALBEDO_FIXTURE_API_KEY"],
                            "models": {},
                        }
                    }
                )
            )
            (app.home / "models.json.index").unlink(missing_ok=True)

        app = self.app_for(prepare=prepare)
        [account] = [row for row in self.accounts(app) if row["source"] == "env"]
        self.assertEqual(account["label"], "$ALBEDO_FIXTURE_API_KEY")
        self.assertEqual(account["kind"], "key")
        self.assertEqual(account["endpoint"], self.provider.url)
        self.assertNotIn("environment-secret", json.dumps(account))
        self.turn(app)
        self.assertEqual(
            self.provider.requests[-1]["authorization"], "Bearer environment-secret"
        )
        route = f"/auth/accounts/{account['id']}"
        self.problem(
            app,
            route,
            method="PATCH",
            body={"label": "renamed"},
            code="account_external",
        )
        self.problem(app, route, method="DELETE", code="account_external")
        self.assertIn(account["id"], [row["id"] for row in self.accounts(app)])
        self.patch_profile(app, account_id=account["id"])
        cleared = self.patch_profile(app, api_key=None)
        self.assertIsNone(cleared["account_id"])
        for name in ("creds.json", "config.json"):
            path = app.home / name
            content = path.read_text() if path.exists() else ""
            self.assertNotIn("environment-secret", content)
            self.assertNotIn(account["id"], content)

    def test_unset_environment_pin_fails_but_rotation_can_use_a_saved_key(self):
        variable = "ALBEDO_UNSET_FIXTURE_API_KEY"
        env_id = "env:" + variable

        def prepare(app):
            app.env.pop(variable, None)

        app = self.app_for(prepare=prepare, accountId=env_id)
        session = app.session(name="account rotation test")
        app.prompt(session, "which account").close()
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            snapshot = self.read(app, f"/sessions/{session}?tail=0")
            failure = snapshot["status"]["blocking_reason"]
            if failure:
                break
            time.sleep(0.03)
        else:
            self.fail("unset environment account did not block the request")
        self.assertIn(variable, failure["detail"])
        self.assertIn("not set", failure["detail"])
        self.assertEqual(self.provider.requests, [])
        _, account = self.save_key(app, "available-secret", label="available")
        config = json.loads((app.home / "config.json").read_text())
        profile = config["providers"][app.profile]
        profile.pop("accountId")
        profile["accountIds"] = [env_id, account["id"]]
        (app.home / "config.json").write_text(json.dumps(config))
        session = self.turn(app)
        self.assertEqual(
            self.provider.requests[-1]["authorization"], "Bearer available-secret"
        )
        rows = self.read(app, f"/sessions/{session}/requests")["items"]
        self.assertEqual(rows[-1]["outcome"], "completed")
        self.assertEqual(rows[-1]["account_id"], "available")

    def test_deleting_rotation_members_updates_profiles_and_empties_to_null(self):
        app = self.app_for()
        _, first = self.save_key(app, "first-secret")
        _, second = self.save_key(app, "second-secret")
        self.patch_profile(app, account_ids=[first["id"], second["id"]])
        with app.api(f"/auth/accounts/{first['id']}", method="DELETE") as response:
            self.assertEqual(response.status, 204)
        profile = self.read(app, "/settings/providers")["profiles"][app.profile]
        self.assertEqual(profile["account_ids"], [second["id"]])
        self.turn(app)
        self.assertEqual(
            self.provider.requests[-1]["authorization"], "Bearer second-secret"
        )
        # The last member signs out too: the list becomes null.
        with app.api(f"/auth/accounts/{second['id']}", method="DELETE") as response:
            self.assertEqual(response.status, 204)
        profile = self.read(app, "/settings/providers")["profiles"][app.profile]
        self.assertIsNone(profile["account_ids"])
        self.assertIsNone(profile["account_id"])

    def test_rotation_is_validated_and_defaults_to_failover(self):
        app = self.app_for()
        profile = self.read(app, "/settings/providers")["profiles"][app.profile]
        self.assertEqual(profile["rotation"], "failover")
        route = "/settings/providers"
        with app.api(route) as response:
            response.read()
            etag = response.headers["ETag"]
        with self.assertRaises(urllib.error.HTTPError) as caught:
            app.api(
                route,
                {"profiles": {app.profile: {"rotation": "sometimes"}}},
                method="PATCH",
                headers={"If-Match": etag},
            )
        with caught.exception as response:
            self.assertEqual(response.code, 400)
        self.assertEqual(
            self.patch_profile(app, rotation="spread")["rotation"], "spread"
        )
        self.assertEqual(self.patch_profile(app, rotation=None)["rotation"], "failover")

    def test_spread_starts_each_session_on_the_next_key_and_keeps_it(self):
        app = self.app_for()
        _, first = self.save_key(app, "first-secret", label="first")
        _, second = self.save_key(app, "second-secret", label="second")
        self.patch_profile(
            app, account_ids=[first["id"], second["id"]], rotation="spread"
        )
        used = []
        sessions = [app.session(name=f"spread {index}") for index in range(3)]
        for session in sessions + sessions[:1]:
            start = len(self.provider.requests)
            self.turn(app, session)
            requests = self.provider.requests[start:]
            self.assertEqual(len(requests), 1, f"expected one request for {session}")
            used.append(requests[0]["authorization"])
        # Sessions take turns, and a session's later turns keep its key.
        self.assertEqual(used[0], used[2])
        self.assertNotEqual(used[0], used[1])
        self.assertEqual(used[3], used[0])
        self.assertEqual(set(used), {"Bearer first-secret", "Bearer second-secret"})

    def test_first_never_leaves_the_first_key(self):
        app = self.app_for(lambda _request: quota_error())
        _, first = self.save_key(app, "first-secret", label="first")
        _, second = self.save_key(app, "second-secret", label="second")
        self.patch_profile(
            app, account_ids=[first["id"], second["id"]], rotation="first"
        )
        session = self.turn(app)
        self.turn(app, session)
        self.assertTrue(self.provider.requests)
        self.assertEqual(
            {r["authorization"] for r in self.provider.requests},
            {"Bearer first-secret"},
        )

    def test_hand_edited_key_rows_leave_the_other_accounts_usable(self):
        app = self.app_for()
        _, valid = self.save_key(app, "valid-secret", label="valid")
        creds = json.loads((app.home / "creds.json").read_text())
        rows = creds["accounts"]["openai"]
        rows = rows if isinstance(rows, list) else [rows]
        # A key edited into a byte list keeps the label its bytes give.
        bytes_id, number_id = operation_id(), operation_id()
        rows.append(
            {"type": "key", "_albedo_account_id": bytes_id, "apiKey": [115, 107]}
        )
        # A key with no bytes and no label cannot be described, so it is left out.
        rows.append({"type": "key", "_albedo_account_id": number_id, "apiKey": 42})
        app.store_secrets("accounts", {"openai": rows})
        accounts = {row["id"]: row for row in self.accounts(app)}
        self.assertEqual(accounts[valid["id"]]["label"], "valid")
        self.assertEqual(
            accounts[bytes_id]["label"], hashlib.sha256(b"sk").hexdigest()[:8]
        )
        self.assertNotIn(number_id, accounts)
        route = f"/auth/accounts/{bytes_id}"
        with app.api(route, {"label": "edited"}, method="PATCH") as response:
            self.assertEqual(json.load(response)["label"], "edited")
        with app.api(route, method="DELETE") as response:
            self.assertEqual(response.status, 204)
        self.assertEqual(sorted(row["id"] for row in self.accounts(app)), [valid["id"]])
