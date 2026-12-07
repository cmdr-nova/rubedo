"""Saved reasoning intent reaches the provider wire through a real adapter.

The command and configuration rules (refusals, defaults left alone, busy
sessions, restarts) are checked in process by
apps/albedo/test/albedo/session/session_configure_test.gleam against the
effort the runtime resolves; here a real OpenAI-compatible adapter encodes it,
across a model switch and a restart, and a summary asks for medium.
"""

import json
import unittest
from typing import Any

from harness import Albedo, Provider, exclusive_class, text


@exclusive_class
class SessionConfigureTest(unittest.TestCase):
    """Isolated global defaults, catalog, and inspection."""

    def setUp(self) -> None:
        self.provider = Provider(lambda _request: text("done"))
        self.addCleanup(self.provider.close)

        def prepare(app: Albedo) -> None:
            catalog = {
                "fixture-cloud": {
                    "api": self.provider.url,
                    "models": {
                        model: {
                            "id": model,
                            "reasoning_options": [
                                {"type": "effort", "values": efforts}
                            ],
                        }
                        for model, efforts in {
                            "first": ["low", "high"],
                            "second": ["medium", "high"],
                            "third": ["low", "medium"],
                        }.items()
                    },
                }
            }
            (app.home / "models.json").write_text(json.dumps(catalog))
            app.write_extensions({"models": {"refreshHours": 0}})

        self.app = Albedo(
            self.provider,
            prepare=prepare,
            providers={
                "fixture": {
                    "extension": "openai",
                    "baseUrl": self.provider.url,
                    "apiKey": "fixture-key",
                    "model": "first",
                    "effort": "high",
                    "protocol": "responses",
                }
            },
        ).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    def read(self, path: str) -> dict[str, Any]:
        with self.app.api(path) as response:
            return json.load(response)

    def configuration(self) -> dict[str, Any]:
        return self.read(f"/sessions/{self.session}/configuration")

    def turn(self) -> None:
        self.app.prompt(self.session, "prepare a request").close()
        self.app.idle(self.session)

    def test_default_intent_reaches_the_wire_across_a_switch_and_a_restart(
        self,
    ) -> None:
        # A profile override applies to inheritance, but never to an explicit
        # request for the model's own default. Unknown defaults omit the wire
        # control instead of guessing from the catalog's effort order.
        self.assertEqual(self.configuration()["effort"], "inherit")
        self.turn()
        self.assertEqual(
            self.provider.requests[-1]["request"]["reasoning"]["effort"], "high"
        )
        self.app.patch_session(self.session, {"effort": "default"})
        self.assertEqual(self.configuration()["effort"], "default")
        self.turn()
        self.assertNotIn(
            "effort", self.provider.requests[-1]["request"].get("reasoning", {})
        )
        self.app.patch_session(self.session, {"effort": "low"})
        self.turn()
        self.assertEqual(
            self.provider.requests[-1]["request"]["reasoning"]["effort"], "low"
        )
        self.app.patch_session(self.session, {"effort": "inherit"})
        self.turn()
        self.assertEqual(
            self.provider.requests[-1]["request"]["reasoning"]["effort"], "high"
        )
        # `default` survives a model switch and a restart.
        self.app.patch_session(self.session, {"effort": "default"})
        self.app.patch_session(self.session, {"model": "third"})
        self.assertEqual(self.configuration()["effort"], "default")
        self.turn()
        self.assertNotIn(
            "effort", self.provider.requests[-1]["request"].get("reasoning", {})
        )
        self.app.restart()
        self.assertEqual(self.configuration()["effort"], "default")
        self.turn()
        self.assertNotIn(
            "effort", self.provider.requests[-1]["request"].get("reasoning", {})
        )

    def summary_effort(self, user_text: str) -> str | None:
        """Rewinds to `user_text` with a summary and returns the effort the
        summarizer's request sent."""
        items = self.read(f"/sessions/{self.session}/history?view=checkpoints")["items"]
        checkpoint = next(
            item["checkpoint_id"]
            for item in items
            if item["preview"]["text"] == user_text
        )
        start = len(self.provider.requests)
        with self.app.api(
            f"/sessions/{self.session}/rewind",
            {"checkpoint_id": checkpoint, "summary": {}},
            method="POST",
        ) as response:
            json.load(response)
        asked = next(
            record["request"]
            for record in self.provider.requests[start:]
            if "<newly-evicted-history>" in json.dumps(record["request"])
        )
        return asked["reasoning"].get("effort")

    def test_a_summary_asks_for_medium_at_the_nearest_level_the_model_lists(
        self,
    ) -> None:
        # Turns keep the session's effort; a summary of its own asks for
        # medium, which a model without it gets as its nearest lower level.
        self.app.prompt(self.session, "first question").close()
        self.app.idle(self.session)
        self.turn()
        self.assertEqual(
            self.provider.requests[-1]["request"]["reasoning"]["effort"], "high"
        )
        self.assertEqual(self.summary_effort("prepare a request"), "low")
        self.app.patch_session(self.session, {"model": "second"})
        self.turn()
        self.assertEqual(
            self.provider.requests[-1]["request"]["reasoning"]["effort"], "high"
        )
        self.assertEqual(self.summary_effort("prepare a request"), "medium")


if __name__ == "__main__":
    unittest.main()
