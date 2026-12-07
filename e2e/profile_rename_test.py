"""Renaming a provider profile carries its key, the default and its sessions.

Sessions and transcript rows name the profile they ran under, and sealed
reasoning only replays to the profile that wrote it, so a rename that left any
of them behind would strand a session or silently drop its reasoning.

Which profile owns each row through renames, deletions, reused names and forks
is checked without a daemon by the identity model in
apps/albedo/test/albedo/history/profile_attribution_test.gleam, and the refused
renames by settings_refusal_test. These scenarios keep what only the daemon
wires: the settings patch reaching loaded sessions, the credential and the
default, a restart, and a store from before session_profiles existed.
"""

import json
import sqlite3
import unittest
from typing import Any

from harness import Albedo, Provider, Reply, exclusive


def sealed_reply(sealed: str) -> Reply:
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
    def setUp(self) -> None:
        # Each turn seals its reasoning as sealed-<n>, n counting requests.
        self.provider = Provider(
            lambda _request: sealed_reply(f"sealed-{len(self.provider.requests)}")
        )
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses").__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()
        self.turn()

    def read(self, path: str) -> tuple[dict[str, Any], str]:
        with self.app.api(path) as response:
            return json.load(response), response.headers["ETag"]

    def patch(self, path: str, body: dict[str, Any]) -> dict[str, Any]:
        _, etag = self.read(path)
        with self.app.api(
            path, body, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response)

    def rename(
        self, renames: dict[str, str], profiles: dict[str, Any] | None = None
    ) -> dict[str, Any]:
        body: dict[str, Any] = {"renames": renames} | (
            {"profiles": profiles} if profiles else {}
        )
        return self.patch("/settings/providers", body)

    def turn(self) -> None:
        self.app.prompt(self.session, "think about it").close()
        self.app.idle(self.session)

    def replayed(self) -> set[str]:
        sent = self.provider.requests[-1]["request"]["input"]
        return {
            item["encrypted_content"] for item in sent if "encrypted_content" in item
        }

    def test_a_renamed_profile_keeps_its_key_default_and_loaded_sessions(self) -> None:
        old = self.app.profile
        assert old is not None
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

        # Reloaded from storage, the session keeps the new name and its rows
        # still replay to it.
        self.app.restart()
        self.turn()
        self.assertEqual(self.replayed(), {"sealed-1", "sealed-2"})
        configuration, _ = self.read(f"/sessions/{self.session}/configuration")
        self.assertEqual(configuration["provider_profile"], "renamed")

    def test_a_session_that_moved_off_the_profile_keeps_its_reasoning(self) -> None:
        old = self.app.profile
        assert old is not None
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

        def forget_profiles(app: Albedo) -> None:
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

    def test_a_profile_created_again_after_a_delete_keeps_none_of_its_reasoning(
        self,
    ) -> None:
        # Rows follow the profile that wrote them: a new profile that takes a
        # deleted one's name is another profile.
        old = self.app.profile
        assert old is not None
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


if __name__ == "__main__":
    unittest.main()
