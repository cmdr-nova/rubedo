"""Renaming a provider profile carries its key, the default and its sessions.

Sessions and transcript rows name the profile they ran under, and sealed
reasoning only replays to the profile that wrote it, so a rename that left any
of them behind would strand a session or silently drop its reasoning.
"""

import json
import sqlite3
import unittest
import urllib.error

from harness import Albedo, Provider, Reply, exclusive, operation_id


def sealed_reply(sealed):
    return Reply(
        "raw",
        events=[
            {
                "type": "response.completed",
                "response": {
                    "id": "rename-response",
                    "status": "completed",
                    "output": [
                        {
                            "type": "reasoning",
                            "id": "rename-reasoning",
                            "summary": [],
                            "encrypted_content": sealed,
                        },
                        {
                            "type": "message",
                            "role": "assistant",
                            "content": [{"type": "output_text", "text": "done"}],
                        },
                    ],
                    "usage": {"input_tokens": 31, "output_tokens": 2},
                },
            }
        ],
    )


# exclusive: renames a profile in config.json and restarts the daemon
@exclusive
class ProfileRenameTest(unittest.TestCase):
    def setUp(self):
        # Each turn seals its reasoning as sealed-<n>, n counting requests.
        self.provider = Provider(
            lambda _request: sealed_reply(f"sealed-{len(self.provider.requests)}")
        )
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses").__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()
        self.turn()

    def read(self, path):
        with self.app.api(path) as response:
            return json.load(response), response.headers["ETag"]

    def patch(self, path, body):
        _, etag = self.read(path)
        with self.app.api(
            path, body, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response)

    def rename(self, renames, profiles=None):
        body = {"renames": renames} | ({"profiles": profiles} if profiles else {})
        return self.patch("/settings/providers", body)

    def turn(self):
        self.app.prompt(self.session, "think about it").close()
        self.app.idle(self.session)

    def replayed(self):
        sent = self.provider.requests[-1]["request"]["input"]
        return {
            item["encrypted_content"] for item in sent if "encrypted_content" in item
        }

    def test_a_renamed_profile_keeps_its_key_default_and_loaded_sessions(self):
        old = self.app.profile
        self.rename({old: "renamed"})

        providers, _ = self.read("/settings/providers")
        self.assertEqual(providers["default_profile"], "renamed")
        self.assertNotIn(old, providers["profiles"])
        self.assertTrue(providers["profiles"]["renamed"]["has_key"])
        configuration, _ = self.read(f"/sessions/{self.session}/configuration")
        self.assertEqual(configuration["provider_profile"], "renamed")

        self.turn()
        self.assertEqual(
            self.provider.requests[-1]["authorization"], "Bearer fixture-key"
        )
        self.assertEqual(self.replayed(), {"sealed-1"})

    def test_a_session_reloaded_after_a_rename_keeps_its_reasoning(self):
        self.rename({self.app.profile: "renamed"})
        self.app.restart()

        self.turn()
        self.assertEqual(self.replayed(), {"sealed-1"})
        configuration, _ = self.read(f"/sessions/{self.session}/configuration")
        self.assertEqual(configuration["provider_profile"], "renamed")

    def test_a_session_that_moved_off_the_profile_keeps_its_reasoning(self):
        old = self.app.profile
        providers, _ = self.read("/settings/providers")
        other = {
            key: providers["profiles"][old][key]
            for key in ("extension", "endpoint", "protocol", "model")
        }
        self.patch(
            "/settings/providers",
            {"profiles": {"other": other | {"api_key": "k"}}},
        )
        route = f"/sessions/{self.session}/configuration"
        self.patch(route, {"provider_profile": "other"})
        self.turn()

        def forget_profiles(app):
            # A store from before session_profiles existed: the next start
            # has to find the profiles in the rows themselves.
            with sqlite3.connect(app.home / "albedo.sqlite") as db:
                db.execute("DROP TRIGGER transcript_profile_insert")
                db.execute("DELETE FROM session_profiles")

        self.app.restart(prepare=forget_profiles)
        self.rename({old: "renamed"})
        self.patch(route, {"provider_profile": "renamed"})

        self.turn()
        self.assertEqual(
            self.provider.requests[-1]["authorization"], "Bearer fixture-key"
        )
        self.assertIn("sealed-1", self.replayed())

    def test_a_branch_forked_after_a_rename_keeps_its_reasoning(self):
        self.rename({self.app.profile: "renamed"})
        checkpoint = [
            entry["checkpoint_id"]
            for entry in self.app.history(self.session)["items"]
            if entry["kind"] == "assistant"
        ][-1]
        source, self.session = self.session, operation_id()
        self.app.api(
            f"/sessions/{self.session}",
            {
                "kind": "fork",
                "source_session_id": source,
                "checkpoint_id": checkpoint,
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        ).close()

        self.turn()
        self.assertEqual(self.replayed(), {"sealed-1"})

    def test_a_name_reused_after_a_rename_keeps_only_its_own_reasoning(self):
        old = self.app.profile
        providers, _ = self.read("/settings/providers")
        reused = {
            key: providers["profiles"][old][key]
            for key in ("extension", "endpoint", "protocol", "model")
        }
        self.rename({old: "renamed"}, {old: reused | {"api_key": "k"}})
        self.patch(f"/sessions/{self.session}/configuration", {"provider_profile": old})
        self.turn()
        self.assertEqual(self.provider.requests[-1]["authorization"], "Bearer k")
        self.assertEqual(self.replayed(), set())
        self.app.restart()

        self.turn()
        self.assertEqual(self.replayed(), {"sealed-2"})

    def test_a_profile_created_again_after_a_delete_keeps_none_of_its_reasoning(self):
        # Rows follow the profile that wrote them: a new profile that takes a
        # deleted one's name is another profile.
        old = self.app.profile
        providers, _ = self.read("/settings/providers")
        fields = {
            key: providers["profiles"][old][key]
            for key in ("extension", "endpoint", "protocol", "model")
        }
        route = f"/sessions/{self.session}/configuration"
        self.patch("/settings/providers", {"profiles": {"other": fields}})
        self.patch(route, {"provider_profile": "other"})
        self.patch(
            "/settings/providers",
            {"profiles": {old: None}, "default_profile": "other"},
        )
        self.patch(
            "/settings/providers",
            {"profiles": {old: fields | {"api_key": "k"}}},
        )
        self.patch(route, {"provider_profile": old})

        self.turn()
        self.assertEqual(self.provider.requests[-1]["authorization"], "Bearer k")
        self.assertEqual(self.replayed(), set())
        self.app.restart()
        self.turn()
        self.assertEqual(self.replayed(), {"sealed-2"})

    def test_a_rename_onto_a_taken_name_or_from_a_missing_one_changes_nothing(self):
        before, _ = self.read("/settings/providers")
        for renames, code in (
            ({"missing": "renamed"}, "unknown_profile"),
            ({self.app.profile: self.app.profile}, "profile_exists"),
        ):
            with self.assertRaises(urllib.error.HTTPError) as refused:
                self.rename(renames)
            self.assertEqual(refused.exception.code, 409)
            self.assertEqual(json.load(refused.exception)["code"], code)
        after, _ = self.read("/settings/providers")
        self.assertEqual(after, before)


if __name__ == "__main__":
    unittest.main()
