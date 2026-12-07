"""Prompt-value edits preserve settings, pinned history, and assistant identity."""

import json
import unittest
from typing import Any

from harness import (
    Albedo,
    Daemon,
    Provider,
    exclusive,
    operation_id,
    peer_daemon,
    text,
    wait_until,
)
from persona_switch_support import transfer_session


class PromptValueSwitchTest(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(
            lambda _request: text("prompt value fixture answer"),
            catalog={"data": [{"id": "fixture-model"}]},
        )
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)

    def api(
        self, path: str, body: dict[str, Any] | None = None, **options: Any
    ) -> dict[str, Any]:
        with self.app.api(path, body, **options) as response:
            return json.load(response)

    def create(
        self,
        prompts: dict[str, Any] | None = None,
        assistant_name: str | None = None,
    ) -> tuple[str, dict[str, Any]]:
        session = operation_id()
        body: dict[str, Any] = {
            "kind": "new",
            "workspace": str(self.app.workspace),
            "provider_profile": self.app.profile,
        }
        if prompts is not None:
            body["prompts"] = prompts
        if assistant_name is not None:
            body["assistant_name"] = assistant_name
        created = self.api(
            f"/sessions/{session}", body, method="PUT", headers={"If-None-Match": "*"}
        )
        return session, created

    def configuration(self, session: str) -> tuple[dict[str, Any], str]:
        with self.app.api(f"/sessions/{session}/configuration") as response:
            return json.load(response), response.headers["ETag"]

    def patch(
        self, session: str, body: dict[str, Any], *, etag: str | None = None
    ) -> dict[str, Any]:
        if etag is None:
            _, etag = self.configuration(session)
        return self.api(
            f"/sessions/{session}/configuration",
            body,
            method="PATCH",
            headers={"If-Match": etag},
        )["resource"]["value"]

    def turn(self, session: str, prompt: str = "prompt value probe") -> dict[str, Any]:
        before = len(self.provider.requests)
        self.app.prompt(session, prompt).close()
        self.app.idle(session)
        requests = [
            record["request"]
            for record in self.provider.requests[before:]
            if prompt in json.dumps(record["request"])
        ]
        self.assertTrue(requests, self.provider.requests[before:])
        return requests[-1]

    def system(self, request: dict[str, Any]) -> str:
        if request.get("instructions") is not None:
            return request["instructions"]
        return "\n".join(
            item["content"]
            for item in request.get("messages", [])
            if item.get("role") in ("system", "developer")
        )

    def speakers(self, entries: list[dict[str, Any]]) -> list[str]:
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

    def checkpoint(self, session: str) -> str:
        return next(
            item["checkpoint_id"]
            for item in reversed(self.app.history(session)["items"])
            if item["kind"] == "assistant" and item["checkpoint_id"]
        )

    def fork(self, source: str, checkpoint: str) -> tuple[str, dict[str, Any]]:
        target = operation_id()
        result = self.api(
            f"/sessions/{target}",
            {"kind": "fork", "source_session_id": source, "checkpoint_id": checkpoint},
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        return target, result

    def prompt_set(
        self,
        system: str | None,
        *,
        mode: str | None = None,
        instructions: str | None = None,
        source: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        compaction = None
        if mode is not None:
            compaction = {"mode": mode, "instructions": instructions}
        return {
            "system": system,
            "compaction": compaction,
            "sources": [] if source is None else [source],
        }

    def test_prompt_and_identity_patch_independently_without_model_side_effects(
        self,
    ) -> None:
        first = self.prompt_set("FIRST_PROMPT_MARKER")
        session, created = self.create(first, "Moss")
        self.assertEqual(created["assistant_name"], "Moss")
        before, _ = self.configuration(session)
        request = self.turn(session, "initial explicit prompt")
        self.assertIn("FIRST_PROMPT_MARKER", self.system(request))

        self.patch(session, {"prompts": None})
        cleared, _ = self.configuration(session)
        self.assertIsNone(cleared["prompts"])
        self.assertEqual(cleared["assistant_name"], "Moss")
        self.assertEqual(
            (cleared["model"], cleared["effort"]), (before["model"], before["effort"])
        )
        self.assertNotIn(
            "FIRST_PROMPT_MARKER", self.system(self.turn(session, "cleared prompt"))
        )

        second = self.prompt_set("SECOND_PROMPT_MARKER")
        self.patch(session, {"prompts": second})
        self.patch(session, {"assistant_name": "Clover"})
        updated, _ = self.configuration(session)
        self.assertTrue(updated["prompts"]["has_system"])
        self.assertEqual(updated["assistant_name"], "Clover")
        self.assertIn(
            "SECOND_PROMPT_MARKER",
            self.system(self.turn(session, "identity is separate")),
        )
        self.assertEqual(
            self.speakers(self.app.history(session)["items"]),
            ["Moss", "Moss", "Clover"],
        )
        self.assertEqual(
            (updated["model"], updated["effort"]), (before["model"], before["effort"])
        )

        self.patch(session, {"assistant_name": None})
        unnamed, _ = self.configuration(session)
        self.assertIsNone(unnamed["assistant_name"])
        self.assertTrue(unnamed["prompts"]["has_system"])
        self.assertIn(
            "SECOND_PROMPT_MARKER",
            self.system(self.turn(session, "identity cleared independently")),
        )

    def test_compaction_only_prompt_keeps_legacy_main_files_separate(self) -> None:
        (self.app.workspace / "SYSTEM.md").write_text("LEGACY_MAIN_FILE")
        session, created = self.create(
            self.prompt_set(None, mode="augment", instructions="SUMMARY_ONLY_MARKER"),
            "File-backed Guide",
        )
        self.assertFalse(created["prompts"]["has_system"])
        self.assertTrue(created["prompts"]["has_compaction"])
        main = self.system(self.turn(session, "compaction-only ordinary turn"))
        self.assertIn("LEGACY_MAIN_FILE", main)
        self.assertNotIn("SUMMARY_ONLY_MARKER", main)

    # exclusive: restarts the daemon to verify persisted prompt snapshots survive.
    @exclusive
    def test_prompt_snapshots_survive_restart_and_historical_forks(self) -> None:
        first = self.prompt_set("PINNED_FIRST_MARKER")
        session, _ = self.create(first, "Guide")
        self.turn(session, "old prompt checkpoint")
        old_checkpoint = self.checkpoint(session)
        self.patch(session, {"prompts": self.prompt_set("PINNED_SECOND_MARKER")})
        self.patch(session, {"assistant_name": "Updated Guide"})
        self.turn(session, "current prompt checkpoint")

        self.app.restart()
        configuration, _ = self.configuration(session)
        self.assertEqual(configuration["assistant_name"], "Updated Guide")
        self.assertIn(
            "PINNED_SECOND_MARKER", self.system(self.turn(session, "after restart"))
        )

        branch, forked = self.fork(session, old_checkpoint)
        self.assertEqual(forked["assistant_name"], "Guide")
        self.assertIn(
            "PINNED_FIRST_MARKER", self.system(self.turn(branch, "historical fork"))
        )
        self.assertEqual(
            self.speakers(self.app.history(branch)["items"]), ["Guide", "Guide"]
        )

    def test_compaction_policy_is_pinned_and_replacement_keeps_sources_and_task(
        self,
    ) -> None:
        main = "ORDINARY_SYSTEM_ONLY_MARKER"
        augment = "AUGMENTED_SUMMARY_ONLY_MARKER"
        replacement = "REPLACEMENT_SUMMARIZER_ONLY_MARKER"
        source = {
            "name": "Saved Guide",
            "path": str(self.app.workspace / ".albedo/personas/guide.md"),
            "workspace": str(self.app.workspace),
            "id": "guide",
            "revision": 4,
        }

        def compact(session: str, marker: str) -> list[dict[str, Any]]:
            for index in range(3):
                request = self.turn(session, f"{marker} {index} " + "z" * 6000)
                self.assertIn(main, self.system(request))
                self.assertNotIn(augment, self.system(request))
                self.assertNotIn(replacement, self.system(request))
            start = len(self.provider.requests)
            outcome = self.app.compact(session, {"strategy": "coding-lcm"})
            self.assertEqual(outcome["state"], "compacted")
            self.app.idle(session)
            return [
                call["request"]
                for call in self.provider.requests[start:]
                if call["request"].get("tool_choice") == "none"
            ]

        session, _ = self.create(self.prompt_set(main, source=source), "Summary Guide")
        first = compact(session, "FIRST_SUMMARY_SOURCE")
        self.assertTrue(first)
        strategy_tasks = {self.system(call) for call in first}
        self.assertTrue(strategy_tasks)
        self.patch(
            session,
            {
                "prompts": self.prompt_set(
                    main, mode="augment", instructions=augment, source=source
                )
            },
        )
        augmented = compact(session, "AUGMENTED_SUMMARY_SOURCE")
        self.assertTrue(any(augment in self.system(call) for call in augmented))

        self.patch(
            session,
            {
                "prompts": self.prompt_set(
                    main, mode="replace_system", instructions=replacement, source=source
                )
            },
        )
        branch, _ = self.fork(session, self.checkpoint(session))
        pinned = compact(branch, "PINNED_SUMMARY_SOURCE")
        self.assertTrue(any(augment in self.system(call) for call in pinned))
        self.assertFalse(any(replacement in self.system(call) for call in pinned))

        refreshed = compact(session, "REPLACEMENT_SUMMARY_SOURCE")
        replaced = [call for call in refreshed if replacement in self.system(call)]
        self.assertTrue(replaced, "replacement did not reach the summarizer")
        for call in replaced:
            self.assertEqual(self.system(call), replacement)
            self.assertEqual(call.get("tool_choice"), "none")
            rendered = json.dumps(call.get("input", call.get("messages", [])))
            self.assertIn("REPLACEMENT_SUMMARY_SOURCE", rendered)
            self.assertTrue(
                any(json.dumps(task)[1:-1] in rendered for task in strategy_tasks),
                "strategy task missing from replacement input",
            )
            self.assertNotIn(main, self.system(call))

    def test_transfer_preserves_current_and_historical_prompt_snapshots(self) -> None:
        first = self.prompt_set("TRANSFER_FIRST_MARKER")
        session, _ = self.create(first, "Transfer Guide")
        self.turn(session, "source old checkpoint")
        self.patch(session, {"prompts": self.prompt_set("TRANSFER_SECOND_MARKER")})
        self.patch(session, {"assistant_name": "Transfer Guide 2"})
        self.turn(session, "source new checkpoint")

        def configure(daemon: Daemon) -> None:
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

        target = peer_daemon("prompt-value-transfer-target", prepare=configure)

        def api(
            path: str, body: dict[str, Any] | None = None, **options: Any
        ) -> dict[str, Any]:
            with target.api(path, body, **options) as response:
                return json.load(response)

        def target_turn(target_session: str, prompt: str) -> dict[str, Any]:
            api(
                f"/sessions/{target_session}/inputs/{operation_id()}",
                {"kind": "message", "text": prompt},
                method="PUT",
            )

            def settled() -> bool:
                snapshot = api(f"/sessions/{target_session}?tail=0")
                return (
                    snapshot["status"]["phase"] == "idle"
                    and not snapshot["pending_inputs"]
                )

            wait_until(settled, 30, "transferred prompt-value turn did not finish")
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
        target_turn(neighbour, "allocate target transcript positions")
        transfer_session(self.app.daemon, target, session)
        selected = api(f"/sessions/{session}/configuration")
        self.assertEqual(selected["assistant_name"], "Transfer Guide 2")
        self.assertIn(
            "TRANSFER_SECOND_MARKER",
            json.dumps(target_turn(session, "transferred current prompt")),
        )

        target_history = api(f"/sessions/{session}/history")["items"]
        old_checkpoint = next(
            item["checkpoint_id"]
            for item in target_history
            if item["kind"] == "assistant" and item["checkpoint_id"]
        )
        branch = operation_id()
        forked = api(
            f"/sessions/{branch}",
            {
                "kind": "fork",
                "source_session_id": session,
                "checkpoint_id": old_checkpoint,
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        self.assertEqual(forked["assistant_name"], "Transfer Guide")
        self.assertIn(
            "TRANSFER_FIRST_MARKER",
            json.dumps(target_turn(branch, "transferred historical prompt")),
        )

    def test_rewind_restores_kept_prompt_and_archives_discarded_timeline(self) -> None:
        session, _ = self.create(self.prompt_set("REWIND_FIRST_MARKER"), "First Guide")
        self.turn(session, "keep this first-prompt turn")
        self.turn(session, "cut before this first-prompt turn")
        cut = next(
            entry["checkpoint_id"]
            for entry in self.app.history(session)["items"]
            if entry["kind"] == "user"
            and any(
                part.get("text") == "cut before this first-prompt turn"
                for part in entry["content"]
            )
        )
        self.patch(session, {"prompts": self.prompt_set("REWIND_SECOND_MARKER")})
        self.patch(session, {"assistant_name": "Second Guide"})
        self.turn(session, "discarded prompt timeline")
        before, etag = self.configuration(session)
        rewound = self.api(f"/sessions/{session}/rewind", {"checkpoint_id": cut})
        restored, new_etag = self.configuration(session)
        self.assertEqual(restored["assistant_name"], "First Guide")
        self.assertTrue(restored["prompts"]["has_system"])
        self.assertNotEqual(new_etag, etag)
        self.assertEqual(
            (restored["model"], restored["effort"]), (before["model"], before["effort"])
        )
        self.assertIn(
            "REWIND_FIRST_MARKER",
            self.system(self.turn(session, "continue after rewind")),
        )

        branch, _ = self.fork(session, self.checkpoint(session))
        self.assertIn("REWIND_FIRST_MARKER", self.system(self.turn(branch)))
        archive = rewound["archive_session_id"]
        archived, _ = self.configuration(archive)
        self.assertEqual(archived["assistant_name"], "Second Guide")
        self.assertIn(
            "REWIND_SECOND_MARKER", self.system(self.turn(archive, "archived timeline"))
        )
