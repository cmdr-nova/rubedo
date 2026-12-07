"""Human persona catalog flows and generic prompt-value session contracts."""

import json
import sqlite3
import unittest
import urllib.error
import urllib.parse
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    exclusive,
    fresh_prompt,
    operation_id,
    python,
    text,
    wait_until,
)


class PersonasTest(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(
            lambda _request: text("persona fixture answer"),
            catalog={
                "data": [
                    {"id": model}
                    for model in ("fixture-model", "persona-default", "override-model")
                ]
            },
        )
        self.app = Albedo(self.provider).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.addCleanup(self.provider.close)
        self.workspace = str(self.app.workspace)

    def api(
        self, path: str, body: dict[str, Any] | None = None, **options: Any
    ) -> dict[str, Any]:
        with self.app.api(path, body, **options) as response:
            return json.load(response)

    def import_persona(
        self,
        slug: str,
        content: str,
        *,
        workspace: str | None = None,
        etag: str | None = None,
    ) -> tuple[dict[str, Any], str]:
        directory = self.app.workspace / ".albedo" / "personas"
        directory.mkdir(parents=True, exist_ok=True)
        path = directory / f"{slug}.md"
        path.write_text(content)
        headers = {"If-Match": etag} if etag else {"If-None-Match": "*"}
        with self.app.api(
            "/extensions/personas/import",
            {
                "workspace": self.workspace if workspace is None else workspace,
                "path": str(path),
            },
            method="POST",
            headers=headers,
        ) as response:
            return json.load(response), response.headers["ETag"]

    def detail(
        self, slug: str, *, workspace: str | None = None
    ) -> tuple[dict[str, Any], str]:
        query = urllib.parse.urlencode(
            {"workspace": self.workspace if workspace is None else workspace}
        )
        with self.app.api(f"/extensions/personas/items/{slug}?{query}") as response:
            return json.load(response), response.headers["ETag"]

    def create(
        self,
        *,
        prompts: dict[str, Any] | None = None,
        assistant_name: str | None = None,
        workspace: str | None = None,
        provider_profile: str | None = None,
    ) -> tuple[str, dict[str, Any]]:
        session = operation_id()
        body: dict[str, Any] = {
            "kind": "new",
            "workspace": self.workspace if workspace is None else workspace,
            "provider_profile": provider_profile or self.app.profile,
        }
        if prompts is not None:
            body["prompts"] = prompts
        if assistant_name is not None:
            body["assistant_name"] = assistant_name
        created = self.api(
            f"/sessions/{session}",
            body,
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        return session, created

    def turn(
        self, session: str, prompt: str = "prompt composition probe"
    ) -> dict[str, Any]:
        before = len(self.provider.requests)
        self.app.prompt(session, prompt).close()
        self.app.idle(session)
        requests = [
            record["request"]
            for record in self.provider.requests[before:]
            if fresh_prompt(record["request"]) == prompt
        ]
        self.assertTrue(requests, self.provider.requests[before:])
        return requests[0]

    def execute_python(self, session: str, source: str) -> dict[str, Any]:
        marker = "execute prompt-value test cell " + operation_id()
        original = self.provider.script

        def dispatch(request: dict[str, Any]) -> Reply:
            messages = request.get("messages", request.get("input", []))
            if messages and messages[-1].get("role") == "user":
                if marker in json.dumps(messages[-1].get("content", "")):
                    return python(source)
            return original(request)

        self.provider.script = dispatch
        try:
            self.app.prompt(session, marker).close()
            self.app.idle(session)
        finally:
            self.provider.script = original
        result = next(
            item
            for item in reversed(self.app.history(session)["items"])
            if item["kind"] == "tool_result"
        )
        execution = next(
            json.loads(part["value"])
            for part in result["content"]
            if part["kind"] == "json" and part["field"] == "result"
        )
        self.assertEqual(execution["status"], "ok", execution)
        return json.loads(execution["output"])

    def test_import_uses_filename_id_and_composes_ordered_includes_into_request(
        self,
    ) -> None:
        directory = self.app.workspace / ".albedo" / "personas"
        blocks = self.app.workspace / ".albedo" / "persona-blocks"
        directory.mkdir(parents=True, exist_ok=True)
        blocks.mkdir(parents=True, exist_ok=True)
        (blocks / "first.md").write_text("First included instruction.")
        (blocks / "second.md").write_text("Second included instruction.")
        imported, _ = self.import_persona(
            "field-guide",
            "---\nname: Field Guide\ndescription: concise\n"
            "includes: [../persona-blocks/first.md, ../persona-blocks/second.md]\n"
            "---\nPersona body instruction.",
        )
        self.assertEqual(imported["id"], "field-guide")
        listed = self.api(
            "/extensions/personas/items?"
            + urllib.parse.urlencode({"workspace": self.workspace})
        )["items"]
        persona = next(item for item in listed if item["id"] == "field-guide")
        self.assertEqual(persona["name"], "Field Guide")
        (self.app.workspace / "SYSTEM.md").write_text("LEGACY_BASE_MUST_BE_REPLACED")
        (self.app.workspace / "APPEND_SYSTEM.md").write_text(
            "LEGACY_APPEND_MUST_BE_REPLACED"
        )
        (self.app.workspace / "AGENTS.md").write_text("PROJECT_CONVENTION_REMAINS")
        prompt_value = {
            "system": imported["instructions"],
            "compaction": imported.get("compaction"),
            "sources": [
                {
                    "name": imported["name"],
                    "path": imported["source"],
                    "workspace": imported["workspace"],
                    "id": imported["id"],
                    "revision": imported["revision"],
                }
            ],
        }
        session, created = self.create(
            prompts=prompt_value, assistant_name="Field Guide"
        )
        self.assertTrue(created["prompts"]["has_system"])
        self.assertEqual(created["prompts"]["sources"][0]["id"], "field-guide")
        request = self.turn(session)
        instructions = json.dumps(request)
        for text_fragment in (
            "First included instruction.",
            "Second included instruction.",
            "Persona body instruction.",
        ):
            self.assertIn(text_fragment, instructions)
        self.assertLess(
            instructions.index("First included instruction."),
            instructions.index("Second included instruction."),
        )
        self.assertLess(
            instructions.index("Second included instruction."),
            instructions.index("Persona body instruction."),
        )
        self.assertNotIn("LEGACY_BASE_MUST_BE_REPLACED", instructions)
        self.assertNotIn("LEGACY_APPEND_MUST_BE_REPLACED", instructions)
        self.assertIn("PROJECT_CONVENTION_REMAINS", instructions)
        self.assertIn("<extension-context name=", instructions)

    def test_session_without_prompt_override_keeps_legacy_behavior(self) -> None:
        (self.app.workspace / "SYSTEM.md").write_text("LEGACY_BASE_REMAINS")
        (self.app.workspace / "APPEND_SYSTEM.md").write_text("LEGACY_APPEND_REMAINS")
        _, created = self.create()
        self.assertIsNone(created["prompts"])
        self.assertIsNone(created["assistant_name"])
        request = self.turn(created["id"])
        instructions = json.dumps(request)
        self.assertIn("LEGACY_BASE_REMAINS", instructions)
        self.assertIn("LEGACY_APPEND_REMAINS", instructions)

    def test_generic_prompts_and_file_loader_work_without_personas_extension(
        self,
    ) -> None:
        file_prompt = self.app.workspace / "callback-prompt.md"
        file_prompt.write_text("FILE_CALLBACK_PROMPT_MARKER")
        session, _ = self.create(
            prompts={
                "system": "DIRECT_PROMPT_MARKER",
                "compaction": None,
                "sources": [],
            }
        )
        route = f"/sessions/{session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        self.api(
            route,
            {"selection": {"extensions": {"personas": False}}},
            method="PATCH",
            headers={"If-Match": etag},
        )
        snapshot = self.api(f"/sessions/{session}?tail=0")
        self.assertFalse(snapshot["selection"]["effective"]["extensions"]["personas"])

        request = self.turn(session, "direct prompt with optional extension disabled")
        self.assertIn("DIRECT_PROMPT_MARKER", json.dumps(request))
        loaded = self.execute_python(
            session,
            "import json\n"
            "from albedo import prompts\n"
            f"loaded = await prompts.load_files([{str(file_prompt)!r}])\n"
            "assert loaded.system == 'FILE_CALLBACK_PROMPT_MARKER'\n"
            "assert len(loaded.sources) == 1\n"
            f"assert loaded.sources[0].path == {str(file_prompt)!r}\n"
            "print(json.dumps({'system': loaded.system, 'path': "
            "loaded.sources[0].path}))",
        )
        self.assertEqual(loaded["system"], "FILE_CALLBACK_PROMPT_MARKER")
        self.assertEqual(loaded["path"], str(file_prompt))

    def test_reimport_requires_current_etag_and_unchanged_content_keeps_revision(
        self,
    ) -> None:
        definition, etag = self.import_persona(
            "revisioned", "---\nname: Revisioned\n---\nFirst body."
        )
        same, same_etag = self.import_persona(
            "revisioned", "---\nname: Revisioned\n---\nFirst body.", etag=etag
        )
        self.assertEqual(same["revision"], definition["revision"])
        self.assertEqual(same_etag, etag)
        with self.assertRaises(urllib.error.HTTPError) as stale:
            self.import_persona(
                "revisioned", "---\nname: New Name\n---\nChanged body.", etag='"stale"'
            )
        self.assertEqual(stale.exception.code, 412)
        changed, next_etag = self.import_persona(
            "revisioned", "---\nname: New Name\n---\nChanged body.", etag=etag
        )
        self.assertGreater(changed["revision"], definition["revision"])
        self.assertNotEqual(next_etag, etag)
        exported = self.api(
            "/extensions/personas/items/revisioned/export?"
            + urllib.parse.urlencode({"workspace": self.workspace})
        )
        self.assertEqual(exported["filename"], "revisioned.md")
        self.assertIn("Changed body.", exported["content"])

    def test_invalid_imports_do_not_change_catalog_or_existing_revision(self) -> None:
        original, etag = self.import_persona(
            "stable", "---\nname: Stable\n---\nOriginal instruction."
        )
        nested_block = self.app.workspace / ".albedo" / "personas" / "nested-block.md"
        nested_block.write_bytes(b"---\r\nname: Nested\r\n---\r\nNested instructions.")
        for slug, content in (
            ("broken", "---\nincludes: [missing.md]\n---\nMissing include."),
            ("stable", "---\nincludes: [missing.md]\n---\nReplacement attempt."),
            ("claimed", "---\nid: other-persona\n---\nID is filename-derived."),
            ("duplicate", "---\nname: First\nname: Second\n---\nDuplicate field."),
            ("unknown", "---\nunknown: value\n---\nUnknown field."),
            ("nested", "---\nincludes: [nested-block.md]\n---\nFlat composition only."),
        ):
            with self.subTest(slug=slug), self.assertRaises(urllib.error.HTTPError):
                self.import_persona(
                    slug, content, etag=etag if slug == "stable" else None
                )
        with self.assertRaises(urllib.error.HTTPError) as invalid_scope:
            self.api(
                "/extensions/personas/import",
                {
                    "workspace": self.workspace + "\n",
                    "path": str(nested_block.with_name("stable.md")),
                },
                method="POST",
                headers={"If-None-Match": "*"},
            )
        self.assertEqual(invalid_scope.exception.code, 400)
        unchanged, unchanged_etag = self.detail("stable")
        self.assertEqual(unchanged["revision"], original["revision"])
        self.assertEqual(unchanged["instructions"], "Original instruction.")
        self.assertEqual(unchanged_etag, etag)
        listed = self.api(
            "/extensions/personas/items?"
            + urllib.parse.urlencode({"workspace": self.workspace})
        )["items"]
        self.assertNotIn("broken", [item["id"] for item in listed])
        self.assertNotIn("claimed", [item["id"] for item in listed])

    def test_oversized_encoded_definition_does_not_replace_current_revision(
        self,
    ) -> None:
        original, etag = self.import_persona(
            "bounded", "---\nname: Bounded\n---\nKept instruction."
        )
        blocks = self.app.workspace / ".albedo" / "persona-blocks"
        blocks.mkdir(parents=True, exist_ok=True)
        for name in ("one", "two", "three"):
            (blocks / f"{name}.md").write_text("\\" * 180_000)
        includes = ", ".join(
            f"../persona-blocks/{name}.md" for name in ("one", "two", "three")
        )
        source = f"---\nincludes: [{includes}]\n---\nBody."
        self.assertLess(len(source.encode()) + 3 * 180_000, 1_048_576)
        with self.assertRaises(urllib.error.HTTPError):
            self.import_persona("bounded", source, etag=etag)
        current, current_etag = self.detail("bounded")
        self.assertEqual(current["revision"], original["revision"])
        self.assertEqual(current["instructions"], "Kept instruction.")
        self.assertEqual(current_etag, etag)

    def test_large_persona_creates_reconfigures_and_roundtrips_export_over_http(
        self,
    ) -> None:
        blocks = self.app.workspace / ".albedo" / "persona-blocks"
        blocks.mkdir(parents=True, exist_ok=True)
        (blocks / "part-one.md").write_text("PART_ONE " + "a" * 150_000)
        (blocks / "part-two.md").write_text("PART_TWO " + "b" * 150_000)
        source = (
            "---\n"
            "name: Large Guide\n"
            "includes:\n"
            "  - ../persona-blocks/part-one.md\n"
            "  - ../persona-blocks/part-two.md\n"
            "---\n"
            "LARGE_TAIL_MARKER"
        )
        imported, _ = self.import_persona("large-guide", source)
        self.assertGreater(len(imported["instructions"].encode()), 300_000)

        # Exporting a multi-file persona over 256 KiB produces a standalone file
        # that imports back cleanly.
        query = urllib.parse.urlencode({"workspace": self.workspace})
        exported = self.api(f"/extensions/personas/items/large-guide/export?{query}")
        self.assertGreater(len(exported["content"].encode()), 262_144)
        reimported, _ = self.import_persona("large-guide-copy", exported["content"])
        self.assertEqual(reimported["instructions"], imported["instructions"])

        prompt_value = {
            "system": imported["instructions"],
            "compaction": None,
            "sources": [
                {
                    "name": imported["name"],
                    "path": imported["source"],
                    "workspace": self.workspace,
                    "id": imported["id"],
                    "revision": imported["revision"],
                }
            ],
        }
        # Both PUT /sessions/:id and PATCH /sessions/:id/configuration accept a
        # prompt body well above the 64 KiB ordinary HTTP limit.
        created_id, created = self.create(
            prompts=prompt_value, assistant_name=imported["name"]
        )
        self.assertEqual(created["assistant_name"], "Large Guide")
        self.assertEqual(created["prompts"]["sources"][0]["id"], "large-guide")

        plain_id, _ = self.create()
        route = f"/sessions/{plain_id}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        patched = self.api(
            route,
            {"prompts": prompt_value, "assistant_name": imported["name"]},
            method="PATCH",
            headers={"If-Match": etag},
        )["resource"]["value"]
        self.assertEqual(patched["assistant_name"], "Large Guide")
        self.assertEqual(patched["prompts"]["sources"][0]["id"], "large-guide")
        self.assertNotEqual(created_id, plain_id)

        # Admission rejects the declared size before reading the request body.
        with self.assertRaises(urllib.error.HTTPError) as rejected:
            self.api(
                f"/sessions/{operation_id()}",
                method="PUT",
                headers={"If-None-Match": "*", "Content-Length": "1120000"},
            )
        self.assertEqual(rejected.exception.code, 413)

    def test_yaml_aliases_and_non_file_import_paths_are_rejected(self) -> None:
        with self.assertRaises(urllib.error.HTTPError):
            self.import_persona(
                "alias",
                (
                    "---\nname: &persona_name Alias\ndescription: *persona_name\n---\n"
                    "No aliases."
                ),
            )
        directory = self.app.workspace / ".albedo" / "personas"
        directory.mkdir(parents=True, exist_ok=True)
        with self.assertRaises(urllib.error.HTTPError):
            self.api(
                "/extensions/personas/import",
                {"workspace": self.workspace, "path": str(directory)},
                method="POST",
                headers={"If-None-Match": "*"},
            )
        listed = self.api(
            "/extensions/personas/items?"
            + urllib.parse.urlencode({"workspace": self.workspace})
        )["items"]
        self.assertNotIn("alias", [item["id"] for item in listed])

    # exclusive: adds a non-active provider profile to distinguish parent routing.
    @exclusive
    def test_new_child_does_not_inherit_parent_prompt_or_identity(self) -> None:
        with self.app.api("/settings/providers") as response:
            json.load(response)
            provider_etag = response.headers["ETag"]
        self.api(
            "/settings/providers",
            {
                "profiles": {
                    "parent-route": {
                        "extension": "openai",
                        "endpoint": self.provider.url,
                        "api_key": "fixture-key",
                        "model": "fixture-model",
                        "protocol": "chat_completions",
                    }
                }
            },
            method="PATCH",
            headers={"If-Match": provider_etag},
        )
        parent_prompts = {
            "system": "PARENT_ONLY_PROMPT",
            "compaction": None,
            "sources": [],
        }
        parent, _ = self.create(
            prompts=parent_prompts,
            assistant_name="Parent Guide",
            provider_profile="parent-route",
        )
        parent_config = self.api(f"/sessions/{parent}/configuration")
        for requested in (None, parent_config["model"]):
            with self.subTest(model=requested):
                child = operation_id()
                body = {
                    "kind": "child",
                    "parent_id": parent,
                    "address": "plain-child-"
                    + ("inherited" if requested is None else "bare"),
                    "name": "plain-child",
                    "initial_input_id": operation_id(),
                    "task": "no inherited prompt",
                }
                if requested is not None:
                    body["model"] = requested
                created = self.api(
                    f"/sessions/{child}",
                    body,
                    method="PUT",
                    headers={"If-None-Match": "*"},
                )
                self.assertIsNone(created["prompts"])
                self.assertIsNone(created["assistant_name"])
                self.assertEqual(
                    created["provider_profile"], parent_config["provider_profile"]
                )
                self.assertEqual(created["model"], parent_config["model"])
                request = self.turn(child, "child prompt")
                self.assertNotIn("PARENT_ONLY_PROMPT", json.dumps(request))

    def test_prompt_loaders_feed_generic_spawn_and_start_without_side_effects(
        self,
    ) -> None:
        definition, etag = self.import_persona(
            "agent-guide",
            f"---\nname: Agent Guide\nmodel: {self.app.profile}/persona-default\n"
            "---\nNAMED_PROMPT_ORIGINAL",
        )
        first_file = self.app.workspace / "first-prompt.md"
        second_file = self.app.workspace / "second-prompt.md"
        first_file.write_text("FILE_PROMPT_FIRST")
        second_file.write_text("FILE_PROMPT_SECOND")
        root, _ = self.create()
        ordinary = self.api(f"/sessions/{root}/configuration")

        loaded = self.execute_python(
            root,
            "import json\n"
            "from albedo import personas, prompts\n"
            "named = await personas.load('agent-guide')\n"
            "listed = await personas.list()\n"
            f"loaded_files = await prompts.load_files([{str(first_file)!r}, "
            f"{str(second_file)!r}])\n"
            "print(json.dumps({'catalog': [dict(item) for item in listed]}))",
        )
        self.import_persona(
            "agent-guide",
            "---\nname: Agent Guide Revised\n---\nNAMED_PROMPT_REVISED",
            etag=etag,
        )
        first_file.write_text("FILE_PROMPT_REVISED_FIRST")
        second_file.write_text("FILE_PROMPT_REVISED_SECOND")

        spawned = self.execute_python(
            root,
            "import json\n"
            "child = await agents.self.spawn('named prompt task', name='named-child', "
            "prompts=named, assistant_name='Named Voice')\n"
            "peer = await agents.start('file prompt task', 'file-peer', "
            "prompts=loaded_files, assistant_name='File Voice')\n"
            "literal = await agents.self.spawn('literal prompt task', "
            "name='literal-child', prompts='LITERAL_PROMPT_VALUE', "
            "assistant_name='Literal Voice')\n"
            "print(json.dumps({'ids': [child.id, peer.id, literal.id]}))",
        )
        ids = spawned["ids"]
        tasks = ("named prompt task", "file prompt task", "literal prompt task")

        def agent_requests() -> dict[str, dict[str, Any]] | None:
            matched = {}
            for task in tasks:
                request = next(
                    (
                        record["request"]
                        for record in self.provider.requests
                        if f"\n{task}\n" in fresh_prompt(record["request"])
                    ),
                    None,
                )
                if request is None:
                    return None
                matched[task] = request
            return matched

        for child_id in ids:
            child_configuration = self.api(f"/sessions/{child_id}/configuration")
            self.assertEqual(
                child_configuration["provider_profile"], ordinary["provider_profile"]
            )
            self.assertEqual(child_configuration["model"], ordinary["model"])
        requests = wait_until(
            agent_requests, 10, "agent task mail did not reach the provider"
        )
        for session in ids:
            self.app.idle(session)

        sessions = self.api("/sessions?scope=all")["items"]
        by_id = {item["id"]: item for item in sessions}
        cases = (
            (
                ids[0],
                "named prompt task",
                "NAMED_PROMPT_ORIGINAL",
                "NAMED_PROMPT_REVISED",
                "Named Voice",
            ),
            (
                ids[1],
                "file prompt task",
                "FILE_PROMPT_FIRST",
                "FILE_PROMPT_REVISED_FIRST",
                "File Voice",
            ),
            (
                ids[2],
                "literal prompt task",
                "LITERAL_PROMPT_VALUE",
                "FILE_PROMPT_REVISED_SECOND",
                "Literal Voice",
            ),
        )
        all_requests = json.dumps(requests)
        for session, task, expected, revised, identity in cases:
            with self.subTest(session=session):
                request = json.dumps(requests[task])
                self.assertIn(expected, request)
                self.assertNotIn(revised, all_requests)
                self.assertEqual(by_id[session]["assistant_name"], identity)
                self.assertEqual(by_id[session]["model"], ordinary["model"])
                self.assertEqual(by_id[session]["effort"], ordinary["effort"])
        file_request = json.dumps(requests["file prompt task"])
        self.assertLess(
            file_request.index("FILE_PROMPT_FIRST"),
            file_request.index("FILE_PROMPT_SECOND"),
        )
        catalog_entry = next(
            item for item in loaded["catalog"] if item["id"] == "agent-guide"
        )
        self.assertNotIn("instructions", catalog_entry)
        self.assertEqual(
            by_id[ids[0]]["prompts"]["sources"][0]["revision"],
            definition["revision"],
        )

    @exclusive
    def test_legacy_session_persona_snapshot_upgrades_without_catalog_lookup(
        self,
    ) -> None:
        session, _ = self.create()
        self.turn(session, "legacy snapshot checkpoint " + "x" * 6000)
        checkpoint = next(
            item["checkpoint_id"]
            for item in self.app.history(session)["items"]
            if item["kind"] == "assistant" and item["checkpoint_id"]
        )
        definition = {
            "id": "removed-guide",
            "revision": 7,
            "name": "Legacy Guide",
            "description": "stored before prompt values",
            "workspace": self.workspace,
            "model": None,
            "effort": None,
            "source": str(self.app.workspace / ".albedo/personas/removed-guide.md"),
            "instructions": "LEGACY_STORED_INSTRUCTION",
            "includes": [],
            "archived": True,
            "compaction": {
                "mode": "replace_system",
                "instructions": "LEGACY_STORED_COMPACTION",
            },
        }
        metadata = {
            key: definition[key]
            for key in (
                "id",
                "revision",
                "name",
                "description",
                "workspace",
                "model",
                "effort",
                "source",
            )
        }

        def prepare(app: Albedo) -> None:
            with sqlite3.connect(app.home / "albedo.sqlite") as database:
                snapshot_json = json.dumps(definition)
                metadata_json = json.dumps(metadata)
                database.execute(
                    (
                        "UPDATE sessions SET persona_snapshot=?,persona_metadata=? "
                        "WHERE id=?"
                    ),
                    (snapshot_json, metadata_json, session),
                )
                changed = database.execute(
                    "UPDATE session_personas SET snapshot=?,metadata=? WHERE session=?",
                    (snapshot_json, metadata_json, session),
                ).rowcount
                if changed == 0:
                    raise AssertionError(
                        "session has no persisted persona timeline row"
                    )

        self.app.restart(prepare=prepare)
        configuration = self.api(f"/sessions/{session}/configuration")
        self.assertEqual(configuration["assistant_name"], "Legacy Guide")
        self.assertEqual(configuration["prompts"]["sources"][0]["id"], "removed-guide")
        self.assertEqual(configuration["prompts"]["sources"][0]["revision"], 7)
        request = self.turn(session, "legacy snapshot after restart")
        self.assertIn("LEGACY_STORED_INSTRUCTION", json.dumps(request))

        def latest_speaker(target: str) -> str:
            assistant = next(
                item
                for item in reversed(self.api(f"/sessions/{target}/history")["items"])
                if item["kind"] == "assistant"
            )
            return next(
                (
                    part["value"]
                    for part in assistant["content"]
                    if part["kind"] == "json" and part.get("field") == "speaker"
                ),
                "albedo",
            )

        self.assertEqual(latest_speaker(session), "Legacy Guide")

        def compact_with_legacy_policy(target: str, marker: str) -> None:
            def system_text(call: dict[str, Any]) -> str:
                if call.get("instructions") is not None:
                    return call["instructions"]
                return "\n".join(
                    message["content"]
                    for message in call.get("messages", [])
                    if message.get("role") in ("system", "developer")
                )

            for index in range(3):
                self.turn(target, f"{marker} {index} " + "z" * 6000)
            start = len(self.provider.requests)
            outcome = self.app.compact(target, {"strategy": "coding-lcm"})
            self.assertEqual(outcome["state"], "compacted")
            self.app.idle(target)
            summary_calls = [
                record["request"]
                for record in self.provider.requests[start:]
                if record["request"].get("tool_choice") == "none"
                and marker
                in json.dumps(
                    record["request"].get(
                        "input", record["request"].get("messages", [])
                    )
                )
                and not system_text(record["request"]).startswith(
                    "You are keeping notes for yourself across a compaction."
                )
            ]
            self.assertTrue(
                summary_calls, "no history summarizer included the selected source"
            )
            for call in summary_calls:
                self.assertEqual(system_text(call), "LEGACY_STORED_COMPACTION")
                self.assertEqual(call.get("tool_choice"), "none")

        compact_with_legacy_policy(session, "legacy restart compaction")

        # The historical checkpoint must retain the old bound prompt even though
        # its named catalog file is absent and the persisted snapshot is upgraded.
        branch = operation_id()
        fork = self.api(
            f"/sessions/{branch}",
            {
                "kind": "fork",
                "source_session_id": session,
                "checkpoint_id": checkpoint,
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        self.assertEqual(fork["assistant_name"], "Legacy Guide")
        fork_request = self.turn(branch, "legacy historical fork")
        self.assertIn("LEGACY_STORED_INSTRUCTION", json.dumps(fork_request))
        self.assertEqual(latest_speaker(branch), "Legacy Guide")
        compact_with_legacy_policy(branch, "legacy fork compaction")
