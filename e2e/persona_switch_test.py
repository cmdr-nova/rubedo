"""Live identity changes must preserve settings and historical fork identities."""

import json
import threading
import unittest
import urllib.error

from harness import (
    Albedo,
    Provider,
    exclusive,
    operation_id,
    peer_daemon,
    text,
    wait_until,
)
from persona_switch_support import transfer_session


class PersonaSwitchTest(unittest.TestCase):
    def setUp(self):
        self.provider = Provider(
            lambda _request: text("persona switch fixture answer"),
            catalog={
                "data": [
                    {"id": model}
                    for model in ("fixture-model", "persona-default", "override-model")
                ]
            },
        )
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def api(self, path, body=None, **options):
        with self.app.api(path, body, **options) as response:
            return json.load(response)

    def import_persona(self, slug, body, *, etag=None, defaults=""):
        directory = self.app.workspace / ".albedo" / "personas"
        directory.mkdir(parents=True, exist_ok=True)
        path = directory / f"{slug}.md"
        path.write_text(f"---\nname: {slug}\n{defaults}---\n{body}")
        with self.app.api(
            "/extensions/personas/import",
            {"workspace": str(self.app.workspace), "path": str(path)},
            method="POST",
            headers={"If-Match": etag} if etag else {"If-None-Match": "*"},
        ) as response:
            return json.load(response), response.headers["ETag"]

    def create(self, persona=None):
        session = operation_id()
        body = {
            "kind": "new",
            "workspace": str(self.app.workspace),
            "provider_profile": self.app.profile,
        }
        if persona is not None:
            body["persona"] = persona
        self.api(
            f"/sessions/{session}", body, method="PUT", headers={"If-None-Match": "*"}
        )
        return session

    def configuration(self, session):
        with self.app.api(f"/sessions/{session}/configuration") as response:
            return json.load(response), response.headers["ETag"]

    def switch(self, session, body, *, etag=None):
        if etag is None:
            _, etag = self.configuration(session)
        return self.api(
            f"/sessions/{session}/configuration",
            body,
            method="PATCH",
            headers={"If-Match": etag},
        )["resource"]["value"]

    def turn(self, session, prompt="persona switch probe"):
        self.app.prompt(session, prompt).close()
        self.app.idle(session)
        return self.provider.requests[-1]["request"]

    def system(self, request):
        messages = request.get("input", request.get("messages", []))
        return str(request.get("instructions", "")) + json.dumps(
            [item for item in messages if item.get("role") in ("system", "developer")]
        )

    def speakers(self, entries):
        return [
            next(
                (
                    part["value"]
                    for part in entry["content"]
                    if part["kind"] == "json" and part.get("field") == "speaker"
                ),
                "albedo",
            )
            for entry in entries
            if entry["kind"] == "assistant"
        ]

    def checkpoint(self, session):
        return next(
            item["checkpoint_id"]
            for item in reversed(self.app.history(session)["items"])
            if item["kind"] == "assistant" and item["checkpoint_id"]
        )

    def fork(self, source, checkpoint):
        target = operation_id()
        self.api(
            f"/sessions/{target}",
            {
                "kind": "fork",
                "source_session_id": source,
                "checkpoint_id": checkpoint,
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        return target

    def test_switch_replaces_system_identity_immediately_and_clear_restores_legacy(
        self,
    ):
        self.import_persona("first", "FIRST_IDENTITY_MARKER")
        self.import_persona("second", "SECOND_IDENTITY_MARKER")
        (self.app.workspace / "SYSTEM.md").write_text("LEGACY_IDENTITY_MARKER")
        (self.app.workspace / "APPEND_SYSTEM.md").write_text("LEGACY_APPEND_MARKER")
        session = self.create("first")
        self.assertIn("FIRST_IDENTITY_MARKER", self.system(self.turn(session)))
        before, _ = self.configuration(session)
        self.switch(session, {"persona": "second"})
        selected, _ = self.configuration(session)
        self.assertEqual(selected["persona"]["id"], "second")
        self.assertEqual(
            (selected["model"], selected["effort"]), (before["model"], before["effort"])
        )
        request = self.turn(session)
        self.assertIn("SECOND_IDENTITY_MARKER", self.system(request))
        self.assertNotIn("FIRST_IDENTITY_MARKER", self.system(request))
        self.assertNotIn("LEGACY_IDENTITY_MARKER", self.system(request))
        self.assertIn("Persona switched to second", json.dumps(request))
        self.switch(session, {"persona": None})
        cleared, _ = self.configuration(session)
        self.assertIsNone(cleared["persona"])
        request = self.turn(session)
        self.assertIn("LEGACY_IDENTITY_MARKER", self.system(request))
        self.assertIn("LEGACY_APPEND_MARKER", json.dumps(request))
        self.assertNotIn("SECOND_IDENTITY_MARKER", self.system(request))
        self.assertEqual(
            self.speakers(self.app.history(session)["items"]),
            ["first", "second", "albedo"],
        )

    def test_same_slug_refreshes_and_past_forks_copy_the_selected_revision(self):
        original, etag = self.import_persona("guide", "ORIGINAL_GUIDE_MARKER")
        session = self.create("guide")
        self.turn(session)
        original_checkpoint = self.checkpoint(session)
        revised, _ = self.import_persona("guide", "REVISED_GUIDE_MARKER", etag=etag)
        self.assertGreater(revised["revision"], original["revision"])
        self.switch(session, {"name": "renamed without refreshing identity"})
        unchanged, _ = self.configuration(session)
        self.assertEqual(unchanged["persona"]["revision"], original["revision"])
        self.assertIn("ORIGINAL_GUIDE_MARKER", self.system(self.turn(session)))
        self.switch(session, {"persona": "guide"})
        self.assertIn("REVISED_GUIDE_MARKER", self.system(self.turn(session)))
        revised_checkpoint = self.checkpoint(session)
        self.switch(session, {"persona": None})
        self.turn(session)
        cleared_checkpoint = self.checkpoint(session)
        for checkpoint, expected in (
            (original_checkpoint, original),
            (revised_checkpoint, revised),
            (cleared_checkpoint, None),
        ):
            with self.subTest(checkpoint=checkpoint):
                branch = self.fork(session, checkpoint)
                selected, _ = self.configuration(branch)
                if expected is None:
                    self.assertIsNone(selected["persona"])
                else:
                    self.assertEqual(
                        selected["persona"]["revision"], expected["revision"]
                    )
                    self.assertIn(
                        expected["instructions"], self.system(self.turn(branch))
                    )
                speakers = self.speakers(self.app.history(branch)["items"])
                self.assertEqual(speakers[0], "guide")
                self.assertEqual(
                    speakers[-1], "albedo" if expected is None else "guide"
                )
                # A fork's own old checkpoints must use its remapped timeline.
                nested_checkpoint = self.checkpoint(branch)
                nested = self.fork(branch, nested_checkpoint)
                nested_config, _ = self.configuration(nested)
                self.assertEqual(nested_config["persona"], selected["persona"])

    def test_defaults_are_opt_in_explicit_edits_win_and_bad_defaults_are_atomic(self):
        self.import_persona(
            "defaults",
            "DEFAULTS_GUIDE_MARKER",
            defaults=f"model: {self.app.profile}/persona-default\neffort: default\n",
        )
        self.import_persona("bad", "BAD_GUIDE_MARKER", defaults="effort: unsupported\n")
        session = self.create()
        before, _ = self.configuration(session)
        self.turn(session, "initial identity without persona")
        self.switch(session, {"persona": "defaults"})
        self.turn(session, "selected identity after plain initial turn")
        self.assertEqual(
            self.speakers(self.app.history(session)["items"]), ["albedo", "defaults"]
        )
        kept, _ = self.configuration(session)
        self.assertEqual(
            (kept["model"], kept["effort"]), (before["model"], before["effort"])
        )
        self.switch(session, {"persona": "defaults", "apply_persona_defaults": True})
        defaulted, _ = self.configuration(session)
        self.assertEqual(
            (defaulted["model"], defaulted["effort"]), ("persona-default", "default")
        )
        self.switch(
            session,
            {
                "persona": "defaults",
                "apply_persona_defaults": True,
                "model": "override-model",
                "effort": "inherit",
            },
        )
        explicit, _ = self.configuration(session)
        self.assertEqual(
            (explicit["model"], explicit["effort"]), ("override-model", "inherit")
        )
        history = self.app.history(session)
        with self.assertRaises(urllib.error.HTTPError) as rejected:
            self.switch(
                session,
                {
                    "persona": "bad",
                    "apply_persona_defaults": True,
                    "name": "must not save",
                },
            )
        self.assertEqual(rejected.exception.code, 400)
        self.assertEqual(self.configuration(session)[0], explicit)
        self.assertEqual(self.app.history(session), history)

    def test_unknown_stale_and_busy_edits_leave_configuration_and_notes_unchanged(self):
        self.import_persona("guide", "GUIDE_MARKER")
        session = self.create()
        before, etag = self.configuration(session)
        history = self.app.history(session)
        for body, validator in (
            ({"persona": "missing", "name": "not saved"}, etag),
            ({"persona": "guide"}, '"stale"'),
        ):
            with self.subTest(body=body), self.assertRaises(urllib.error.HTTPError):
                self.switch(session, body, etag=validator)
            self.assertEqual(self.configuration(session)[0], before)
            self.assertEqual(self.app.history(session), history)
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        def held(_request):
            entered.set()
            release.wait(10)
            return text("released")

        self.provider.script = held
        self.app.prompt(session, "hold this turn").close()
        self.assertTrue(entered.wait(10), "provider request did not start")
        before, etag = self.configuration(session)
        history = self.app.history(session)
        try:
            with self.assertRaises(urllib.error.HTTPError) as busy:
                self.switch(
                    session, {"persona": "guide", "name": "not saved"}, etag=etag
                )
            self.assertEqual(busy.exception.code, 409)
            self.assertEqual(self.configuration(session)[0], before)
            self.assertEqual(self.app.history(session), history)
        finally:
            release.set()
        self.app.idle(session)

    @exclusive
    def test_switched_snapshot_and_historical_forks_survive_restart_and_compaction(
        self,
    ):
        self.import_persona("first", "RESTART_FIRST_MARKER")
        self.import_persona("second", "RESTART_SECOND_MARKER")
        session = self.create("first")
        self.turn(session, "old checkpoint " + "x" * 6000)
        checkpoint = self.checkpoint(session)
        self.switch(session, {"persona": "second"})
        self.turn(session, "current checkpoint " + "y" * 6000)
        self.app.restart()
        self.assertIn("RESTART_SECOND_MARKER", self.system(self.turn(session)))
        branch = self.fork(session, checkpoint)
        self.assertIn("RESTART_FIRST_MARKER", self.system(self.turn(branch)))
        for index in range(3):
            self.turn(session, f"compaction input {index} " + "z" * 6000)
        compacted = self.app.compact(session, {"strategy": "coding-lcm"})
        self.assertEqual(compacted["state"], "compacted")
        self.app.idle(session)
        self.assertIn("RESTART_SECOND_MARKER", self.system(self.turn(session)))
        latest = self.fork(session, self.checkpoint(session))
        self.assertIn("RESTART_SECOND_MARKER", self.system(self.turn(latest)))

    def test_transfer_preserves_current_and_historical_snapshots_without_target_catalog(
        self,
    ):
        self.import_persona("first", "TRANSFER_FIRST_MARKER")
        self.import_persona("second", "TRANSFER_SECOND_MARKER")
        session = self.create("first")
        self.turn(session, "source old checkpoint")
        self.switch(session, {"persona": "second"})
        self.turn(session, "source new checkpoint")

        def configure(daemon):
            (daemon.home / "config.json").write_text(
                json.dumps(
                    {
                        "active": self.app.profile,
                        "providers": {
                            self.app.profile: {
                                "extension": "openai",
                                "baseUrl": self.provider.url,
                                "apiKey": "fixture-key",
                                "model": "fixture-model",
                                "protocol": "chat_completions",
                            }
                        },
                    }
                )
            )

        target = peer_daemon("persona-switch-target", prepare=configure)

        def api(path, body=None, **options):
            with target.api(path, body, **options) as response:
                return json.load(response)

        def turn(target_session, prompt):
            api(
                f"/sessions/{target_session}/inputs/{operation_id()}",
                {"kind": "message", "text": prompt},
                method="PUT",
            )

            def settled():
                snapshot = api(f"/sessions/{target_session}?tail=0")
                return (
                    snapshot["status"]["phase"] == "idle"
                    and not snapshot["pending_inputs"]
                )

            wait_until(
                settled,
                30,
                "transferred persona turn did not finish",
            )
            return self.provider.requests[-1]["request"]

        neighbour = operation_id()
        api(
            f"/sessions/{neighbour}",
            {
                "kind": "new",
                "workspace": str(target.root),
                "provider_profile": self.app.profile,
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        turn(neighbour, "allocate target transcript positions")
        transfer_session(self.app.daemon, target, session)
        selected = api(f"/sessions/{session}/configuration")
        self.assertEqual(selected["persona"]["id"], "second")
        self.assertIn(
            "TRANSFER_SECOND_MARKER",
            self.system(turn(session, "transferred current persona")),
        )
        history = api(f"/sessions/{session}/history")["items"]
        self.assertEqual(self.speakers(history), ["first", "second", "second"])
        # The first assistant predates the switch; its target checkpoint has shifted.
        checkpoint = next(
            item["checkpoint_id"]
            for item in history
            if item["kind"] == "assistant" and item["checkpoint_id"]
        )
        branch = operation_id()
        forked = api(
            f"/sessions/{branch}",
            {"kind": "fork", "source_session_id": session, "checkpoint_id": checkpoint},
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        self.assertEqual(forked["persona"]["id"], "first")
        self.assertIn(
            "TRANSFER_FIRST_MARKER",
            self.system(turn(branch, "transferred historical persona")),
        )
        self.assertEqual(
            self.speakers(api(f"/sessions/{branch}/history")["items"]),
            ["first", "first"],
        )

    def test_rewind_restores_kept_persona_and_archives_the_discarded_timeline(self):
        self.import_persona("first", "REWIND_FIRST_MARKER")
        self.import_persona("second", "REWIND_SECOND_MARKER")
        session = self.create("first")
        self.turn(session, "keep this first-persona turn")
        self.turn(session, "cut before this first-persona turn")
        cut = next(
            entry["checkpoint_id"]
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "user"
            and any(
                part.get("text") == "cut before this first-persona turn"
                for part in entry["content"]
            )
        )
        self.switch(
            session,
            {"persona": "second", "model": "override-model", "effort": "default"},
        )
        self.assertIn("REWIND_SECOND_MARKER", self.system(self.turn(session)))
        before, etag = self.configuration(session)
        rewound = self.api(f"/sessions/{session}/rewind", {"checkpoint_id": cut})
        restored, new_etag = self.configuration(session)
        self.assertEqual(restored["persona"]["id"], "first")
        self.assertNotEqual(new_etag, etag)
        self.assertEqual(
            (restored["model"], restored["effort"]), (before["model"], before["effort"])
        )
        self.assertIn(
            "REWIND_FIRST_MARKER",
            self.system(self.turn(session, "continue after rewind")),
        )
        branch = self.fork(session, self.checkpoint(session))
        self.assertIn("REWIND_FIRST_MARKER", self.system(self.turn(branch)))
        nested = self.fork(branch, self.checkpoint(branch))
        self.assertIn("REWIND_FIRST_MARKER", self.system(self.turn(nested)))
        self.assertEqual(
            self.speakers(self.app.history(session)["items"]), ["first", "first"]
        )
        self.assertTrue(
            all(
                name == "first"
                for name in self.speakers(self.app.history(nested)["items"])
            )
        )

        archive = rewound["archive_session_id"]
        archived, _ = self.configuration(archive)
        self.assertEqual(archived["persona"]["id"], "second")
        archive_history = self.app.history(archive)["items"]
        self.assertEqual(self.speakers(archive_history), ["first", "first", "second"])
        assistant_checkpoints = [
            entry["checkpoint_id"]
            for entry in archive_history
            if entry["kind"] == "assistant" and entry["checkpoint_id"]
        ]
        for checkpoint, marker in (
            (assistant_checkpoints[0], "REWIND_FIRST_MARKER"),
            (assistant_checkpoints[-1], "REWIND_SECOND_MARKER"),
        ):
            with self.subTest(marker=marker):
                archived_branch = self.fork(archive, checkpoint)
                self.assertIn(marker, self.system(self.turn(archived_branch)))
