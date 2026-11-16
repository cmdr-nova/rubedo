"""Command mutations share conditional edits' checks, persistence, and context reset."""

import json
from harness import wait_until
import threading
import unittest

from harness import Albedo, Provider, ROOT, exclusive_class, text
from inspect_support import Inspection


@exclusive_class
class SessionConfigureTest(unittest.TestCase):
    """Isolated global defaults, catalog, and inspection."""

    def setUp(self):
        self.provider = Provider(lambda _request: text("done"))
        self.addCleanup(self.provider.close)

        def prepare(app):
            app.daemon.env["ALBEDO_INSPECT"] = "1"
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
        self.inspection = Inspection(
            self.app, ROOT / "test/e2e/albedo_session_configure_probe.erl"
        )

    def read(self, path):
        with self.app.api(path) as response:
            return json.load(response)

    def configuration(self):
        return self.read(f"/sessions/{self.session}?view=configuration")

    def defaults(self):
        return self.read("/settings?group=providers")

    def invoke(self, method, *values):
        arguments = [self.session, *values]
        erl = ", ".join(
            "null" if value is None else f"<<{json.dumps(value)}>>"
            for value in arguments
        )
        return self.inspection.call_json(method, f"[{erl}]")

    def model(self, model, provider=None, effort=None):
        return self.invoke("model", model, provider, effort)

    def turn(self):
        self.app.prompt(self.session, "prepare a request").close()
        self.app.idle(self.session)

    def context(self):
        return self.read(f"/sessions/{self.session}/context")

    def test_commands_change_only_session_and_reset_prepared_context(self):
        self.turn()
        self.assertEqual(self.context()["state"], "ready")
        defaults_before = self.defaults()
        cursor = self.app.stream_page(self.session)
        selected = self.model("second")["ok"]
        self.assertEqual((selected["model"], selected["effort"]), ("second", "inherit"))
        self.assertEqual(self.context()["state"], "pending")
        changes = self.app.stream_page(self.session, cursor)["events"]
        invalidated = {
            event["data"]["kind"] for event in changes if event["type"] == "invalidate"
        }
        self.assertTrue({"session", "context"}.issubset(invalidated), changes)
        new = self.read(f"/sessions/{self.app.session()}")
        self.assertEqual(new["model"], "first")
        self.assertEqual(self.defaults(), defaults_before)

        self.turn()
        defaults = self.defaults()
        self.assertEqual(
            self.invoke("effort", " LOW ")["error"],
            "unsupported reasoning effort: low; available: medium, high",
        )
        self.assertEqual(self.context()["state"], "ready")
        changed = self.invoke("effort", " MEDIUM ")["ok"]
        self.assertEqual(changed["effort"], "medium")
        self.assertEqual(self.defaults(), defaults)
        # Effort is not part of the prepared request's sections: a session
        # without a kernel may rebuild its context on demand.
        self.assertIn(self.context()["state"], ("pending", "ready"))

        before = self.configuration()
        rejected = self.model("third", effort="high")
        self.assertIn("unsupported reasoning effort", rejected["error"])
        self.assertEqual(self.configuration(), before)
        self.assertEqual(self.defaults(), defaults)
        self.invoke("effort", "high")
        before = self.configuration()
        self.assertIn("unsupported reasoning effort", self.model("third")["error"])
        self.assertEqual(self.configuration(), before)
        self.assertEqual(
            self.model("third", effort="default")["ok"]["effort"], "default"
        )
        self.assertEqual(self.configuration()["effort"], "default")

        # HTTP edits share mutation validation, but never remember defaults.
        route = f"/sessions/{self.session}?view=configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        defaults = self.defaults()
        with self.app.api(
            route,
            {"model": "second", "effort": "high"},
            method="PATCH",
            headers={"If-Match": etag},
        ) as response:
            json.load(response)
        self.assertEqual(self.defaults(), defaults)
        self.turn()
        self.assertEqual(
            self.provider.requests[-1]["request"]["reasoning"]["effort"], "high"
        )

    def test_default_intent_reaches_provider_and_bypasses_profile_override(self):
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

    def summary_effort(self, user_text):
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

    def test_a_summary_asks_for_medium_at_the_nearest_level_the_model_lists(self):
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

    def test_profile_edit_cannot_send_unsupported_inherited_effort(self):
        self.app.patch_session(self.session, {"effort": "default", "model": "third"})
        # Start with a valid inherited profile, then change it under the session.
        path = self.app.home / "config.json"
        config = json.loads(path.read_text())
        config["providers"]["fixture"]["effort"] = "low"
        path.write_text(json.dumps(config))
        self.app.patch_session(self.session, {"effort": "inherit"})
        self.turn()
        before = len(self.provider.requests)
        config["providers"]["fixture"]["effort"] = "high"
        path.write_text(json.dumps(config))
        self.app.prompt(self.session, "reject unsupported inherited effort").close()

        def blocked():
            snapshot = self.read(f"/sessions/{self.session}")
            return snapshot["status"]["blocking_reason"]

        wait_until(blocked, 5, "unsupported profile effort did not block input")
        self.assertIn("unsupported", blocked()["detail"])
        self.assertEqual(len(self.provider.requests), before)
        self.assertEqual(self.configuration()["effort"], "inherit")

    def test_legacy_null_effort_keeps_omission_after_restart(self):
        self.app.patch_session(self.session, {"effort": None})
        self.turn()
        self.assertNotIn(
            "effort", self.provider.requests[-1]["request"].get("reasoning", {})
        )
        self.app.restart()
        self.assertIsNone(self.configuration()["effort"])
        self.turn()
        self.assertNotIn(
            "effort", self.provider.requests[-1]["request"].get("reasoning", {})
        )

    def test_unsupported_inherited_profile_override_leaves_model_unchanged(self):
        before = self.configuration()
        rejected = self.model("third")
        self.assertIn("unsupported", rejected["error"])
        self.assertEqual(self.configuration(), before)

    def test_model_default_intent_survives_model_switch_and_restart(self):
        self.app.patch_session(self.session, {"effort": "default"})
        selected = self.model("third")["ok"]
        self.assertEqual((selected["model"], selected["effort"]), ("third", "default"))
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

    def test_commands_reject_even_unchanged_values_during_a_turn(self):
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        def script(_request):
            entered.set()
            release.wait(20)
            return text("done")

        self.provider.script = script
        self.app.prompt(self.session, "hold the turn").close()
        self.assertTrue(entered.wait(10))
        before, defaults = self.configuration(), self.defaults()
        try:
            self.assertEqual(
                self.model("first")["error"], "model must be nonempty and session idle"
            )
            self.assertEqual(
                self.invoke("effort", "high")["error"],
                "switching effort requires an idle session",
            )
            self.assertEqual(self.configuration(), before)
            self.assertEqual(self.defaults(), defaults)
            route = f"/sessions/{self.session}?view=configuration"
            with self.app.api(route) as response:
                json.load(response)
                etag = response.headers["ETag"]
            with self.app.api(
                route,
                {"model": "first", "effort": before["effort"]},
                method="PATCH",
                headers={"If-Match": etag},
            ) as response:
                json.load(response)
        finally:
            release.set()
            self.app.idle(self.session)


if __name__ == "__main__":
    unittest.main()
