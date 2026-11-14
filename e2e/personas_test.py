"""Persona import, session pinning, and provider-visible prompt composition."""

import json
import unittest
import urllib.error
import urllib.parse

from harness import (
    Albedo,
    Provider,
    exclusive,
    fresh_prompt,
    operation_id,
    python,
    text,
)
from vcs_support import sh as vcs


class PersonasTest(unittest.TestCase):
    def setUp(self):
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

    def api(self, path, body=None, **options):
        with self.app.api(path, body, **options) as response:
            return json.load(response)

    def import_persona(self, slug, content, *, workspace=None, etag=None):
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

    def detail(self, slug, *, workspace=None):
        query = urllib.parse.urlencode(
            {"workspace": self.workspace if workspace is None else workspace}
        )
        with self.app.api(f"/extensions/personas/items/{slug}?{query}") as response:
            return json.load(response), response.headers["ETag"]

    def create(self, *, persona=None, workspace=None):
        session = operation_id()
        body = {
            "kind": "new",
            "workspace": self.workspace if workspace is None else workspace,
            "provider_profile": self.app.profile,
        }
        if persona is not None:
            body["persona"] = persona
        created = self.api(
            f"/sessions/{session}",
            body,
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        return session, created

    def turn(self, session, prompt="persona composition probe"):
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

    def execute_python(self, session, source):
        marker = "execute persona test cell " + operation_id()
        original = self.provider.script

        def dispatch(request):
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

    def test_import_uses_filename_id_and_composes_ordered_includes_into_request(self):
        directory = self.app.workspace / ".albedo" / "personas"
        blocks = self.app.workspace / ".albedo" / "persona-blocks"
        directory.mkdir(parents=True, exist_ok=True)
        blocks.mkdir(parents=True, exist_ok=True)
        (blocks / "first.md").write_text("First included instruction.")
        (blocks / "second.md").write_text("Second included instruction.")
        imported, _ = self.import_persona(
            "field-guide",
            "---\nname: Field Guide\ndescription: concise\n"
            "includes: [../persona-blocks/first.md, ../persona-blocks/second.md]\n---\nPersona body instruction.",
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
        session, created = self.create(persona="field-guide")
        self.assertEqual(created["persona"]["id"], "field-guide")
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

    def test_session_without_persona_keeps_legacy_prompt_behavior(self):
        (self.app.workspace / "SYSTEM.md").write_text("LEGACY_BASE_REMAINS")
        (self.app.workspace / "APPEND_SYSTEM.md").write_text("LEGACY_APPEND_REMAINS")
        _, created = self.create()
        self.assertIsNone(created["persona"])
        request = self.turn(created["id"])
        instructions = json.dumps(request)
        self.assertIn("LEGACY_BASE_REMAINS", instructions)
        self.assertIn("LEGACY_APPEND_REMAINS", instructions)

    def test_reimport_requires_current_etag_and_unchanged_content_keeps_revision(self):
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

    def test_invalid_imports_do_not_change_catalog_or_existing_revision(self):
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

    def test_oversized_encoded_definition_does_not_replace_current_revision(self):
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

    def test_yaml_aliases_and_non_file_import_paths_are_rejected(self):
        with self.assertRaises(urllib.error.HTTPError):
            self.import_persona(
                "alias",
                "---\nname: &persona_name Alias\ndescription: *persona_name\n---\nNo aliases.",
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

    def test_archived_persona_remains_pinned_to_existing_session_and_fork(self):
        self.import_persona("pinned", "---\nname: Pinned\n---\nPinned instruction.")
        root, created = self.create(persona="pinned")
        pinned = created["persona"]
        self.assertIn(
            "Pinned instruction.", json.dumps(self.turn(root, "source checkpoint"))
        )
        checkpoint = next(
            item["checkpoint_id"]
            for item in self.app.history(root)["items"]
            if item["kind"] == "assistant" and item["checkpoint_id"]
        )
        _, etag = self.detail("pinned")
        query = urllib.parse.urlencode({"workspace": self.workspace})
        with self.app.api(
            "/extensions/personas/items/pinned?" + query,
            method="DELETE",
            headers={"If-Match": etag},
        ) as response:
            self.assertEqual(response.status, 204)

        with self.assertRaises(urllib.error.HTTPError) as replay:
            self.api(
                f"/sessions/{root}",
                {
                    "kind": "new",
                    "workspace": self.workspace,
                    "provider_profile": self.app.profile,
                    "persona": "pinned",
                },
                method="PUT",
                headers={"If-None-Match": "*"},
            )
        self.assertEqual(replay.exception.code, 412)
        revived, _ = self.import_persona(
            "pinned", "---\nname: Revised Persona\n---\nNew revision instruction."
        )
        self.assertGreater(revived["revision"], pinned["revision"])
        _, new_session = self.create(persona="pinned")
        self.assertEqual(new_session["persona"]["revision"], revived["revision"])
        configuration = self.api(f"/sessions/{root}/configuration")
        self.assertEqual(configuration["persona"], pinned)
        child = operation_id()
        fork = self.api(
            f"/sessions/{child}",
            {
                "kind": "fork",
                "source_session_id": root,
                "checkpoint_id": checkpoint,
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        self.assertEqual(fork["persona"], pinned)
        self.assertIn(
            "Pinned instruction.", json.dumps(self.turn(child, "fork prompt"))
        )

    def test_rejected_persona_spawn_removes_its_new_worktree(self):
        vcs(self.workspace, "git", "init", "-q", "-b", "main")
        (self.app.workspace / "README").write_text("persona worktree fixture\n")
        vcs(self.workspace, "git", "add", "README")
        vcs(self.workspace, "git", "commit", "-q", "-m", "fixture")
        self.import_persona(
            "bad-effort", "---\neffort: unsupported-level\n---\nPersona instruction."
        )
        root, _ = self.create()
        before = vcs(self.workspace, "git", "worktree", "list", "--porcelain")
        result = self.execute_python(
            root,
            "failure = None\n"
            "try:\n"
            "    await agents.self.spawn('must not start', name='bad-persona-child', persona='bad-effort', worktree=True)\n"
            "except Exception as error:\n"
            "    failure = str(error)\n"
            "print(json.dumps({'failure': failure, 'children': [child.id for child in await agents.self.children()]}))",
        )
        self.assertTrue(result["failure"])
        self.assertEqual(result["children"], [])
        self.assertEqual(
            vcs(self.workspace, "git", "worktree", "list", "--porcelain"), before
        )

    def test_new_child_does_not_inherit_parent_persona(self):
        self.import_persona(
            "parent-guide", "---\nname: Parent Guide\n---\nParent-only instruction."
        )
        parent, _ = self.create(persona="parent-guide")
        child = operation_id()
        created = self.api(
            f"/sessions/{child}",
            {
                "kind": "child",
                "parent_id": parent,
                "address": "plain-child",
                "name": "plain-child",
                "initial_input_id": operation_id(),
                "task": "no inherited persona",
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        self.assertIsNone(created["persona"])
        request = self.turn(child, "child prompt")
        self.assertNotIn("Parent-only instruction.", json.dumps(request))

    @exclusive
    def test_cold_persona_only_spawn_needs_no_models_call(self):
        self.import_persona(
            "cold-guide", "---\nname: Cold Guide\n---\nCold persona instruction."
        )
        root, _ = self.create()
        result = self.execute_python(
            root,
            "child = await agents.self.spawn('cold persona task', name='cold-persona-child', persona='cold-guide')\n"
            "print(json.dumps({'id': child.id, 'persona': dict(child.persona), 'hashable': child in {child}}))",
        )
        self.assertEqual(result["persona"]["id"], "cold-guide")
        self.assertTrue(result["hashable"])
        children = self.api("/sessions?scope=all")["items"]
        child = next(item for item in children if item["id"] == result["id"])
        self.app.idle(child["id"])
        child_requests = [
            record["request"]
            for record in self.provider.requests
            if any(
                message.get("role") == "system"
                and "Your selected persona is Cold Guide" in message.get("content", "")
                for message in record["request"].get("messages", [])
            )
        ]
        self.assertTrue(child_requests)
        self.assertIn("Cold persona instruction.", json.dumps(child_requests[0]))

    @exclusive
    def test_workspace_definition_shadows_global_definition(self):
        self.import_persona(
            "shared",
            "---\nname: Global Shared\n---\nGlobal persona instruction.",
            workspace="",
        )
        global_definition, _ = self.detail("shared", workspace="")
        self.import_persona(
            "shared", "---\nname: Project Shared\n---\nProject persona instruction."
        )
        project_definition, _ = self.detail("shared")
        self.assertEqual(global_definition["workspace"], "")
        self.assertEqual(project_definition["workspace"], self.workspace)
        _, selected = self.create(persona="shared")
        self.assertEqual(selected["persona"]["name"], "Project Shared")

        other_workspace = self.app.workspace / "other-workspace"
        other_workspace.mkdir()
        root, _ = self.create()
        result = self.execute_python(
            root,
            "catalog = await agents.personas()\n"
            f"peer = await agents.start('global fallback task', 'global-peer', persona='shared', cwd={str(other_workspace)!r})\n"
            "print(json.dumps({'catalog': [dict(item) for item in catalog], 'id': peer.id, 'persona': dict(peer.persona)}))",
        )
        project = next(item for item in result["catalog"] if item["id"] == "shared")
        self.assertEqual(project["name"], "Project Shared")
        self.assertEqual(result["persona"]["name"], "Global Shared")
        self.assertEqual(result["persona"]["workspace"], "")
        peer_snapshot = next(
            item
            for item in self.api("/sessions?scope=all")["items"]
            if item["id"] == result["id"]
        )
        self.assertEqual(peer_snapshot["workspace"], str(other_workspace))
        self.assertEqual(peer_snapshot["persona"]["name"], "Global Shared")
        self.app.idle(result["id"])
        self.assertTrue(
            any(
                "Global persona instruction." in json.dumps(record["request"])
                and "global fallback task" in json.dumps(record["request"])
                for record in self.provider.requests
            )
        )

    def test_python_agents_discover_and_select_personas_for_spawn_and_start(self):
        self.import_persona(
            "agent-guide",
            f"---\nname: Agent Guide\nmodel: {self.app.profile}/persona-default\n"
            "---\nAgent-specific instruction.",
        )
        root, _ = self.create()
        marker = "exercise agents personas " + operation_id()
        default_script = self.provider.script

        def dispatch(request):
            messages = request.get("messages", request.get("input", []))
            if messages and messages[-1].get("role") == "user":
                content = json.dumps(messages[-1].get("content", ""))
                if marker in content:
                    return python(
                        "import json\n"
                        "catalog = await agents.personas()\n"
                        "offered = await agents.models()\n"
                        "child = await agents.self.spawn('child task', name='persona-child', persona='agent-guide')\n"
                        f"peer = await agents.start('peer task', 'persona-peer', persona='agent-guide', model='{self.app.profile}/override-model')\n"
                        f"plain = await agents.self.spawn('plain task', name='plain-child', model='{self.app.profile}/fixture-model')\n"
                        "print(json.dumps({'catalog': [dict(item) for item in catalog], "
                        "'child': dict(child.persona), 'peer': dict(peer.persona), "
                        "'plain': plain.persona}))"
                    )
            return default_script(request)

        self.provider.script = dispatch
        try:
            self.app.prompt(root, marker).close()
            self.app.idle(root)
        finally:
            self.provider.script = default_script
        result = next(
            item
            for item in reversed(self.app.history(root)["items"])
            if item["kind"] == "tool_result"
        )
        execution = next(
            json.loads(part["value"])
            for part in result["content"]
            if part["kind"] == "json" and part["field"] == "result"
        )
        self.assertEqual(execution["status"], "ok", execution)
        output = json.loads(execution["output"])
        self.assertTrue(any(item["id"] == "agent-guide" for item in output["catalog"]))
        self.assertEqual(output["child"]["id"], "agent-guide")
        self.assertEqual(output["peer"]["id"], "agent-guide")
        self.assertIsNone(output["plain"])
        sessions = self.api("/sessions?scope=all")["items"]
        by_name = {item["name"]: item for item in sessions}
        self.app.idle(by_name["persona-child"]["id"])
        self.app.idle(by_name["persona-peer"]["id"])
        requests = [json.dumps(record["request"]) for record in self.provider.requests]
        child_requests = [
            request
            for request in requests
            if "Agent-specific instruction." in request and "child task" in request
        ]
        peer_requests = [
            request
            for request in requests
            if "Agent-specific instruction." in request and "peer task" in request
        ]
        self.assertTrue(child_requests, requests)
        self.assertTrue(peer_requests, requests)
        self.assertTrue(any("persona-default" in request for request in child_requests))
        self.assertTrue(any("override-model" in request for request in peer_requests))
        self.assertEqual(by_name["persona-child"]["persona"]["id"], "agent-guide")
        self.assertEqual(by_name["persona-peer"]["persona"]["id"], "agent-guide")
        self.assertIsNone(by_name["plain-child"]["persona"])
        self.assertEqual(by_name["persona-child"]["model"], "persona-default")
        self.assertEqual(by_name["persona-peer"]["model"], "override-model")

    @exclusive
    def test_persona_binding_survives_daemon_restart(self):
        self.import_persona(
            "restart-guide",
            "---\nname: Restart Guide\n---\nRestart-pinned instruction.",
        )
        session, created = self.create(persona="restart-guide")
        pinned = created["persona"]
        self.app.restart()
        configuration = self.api(f"/sessions/{session}/configuration")
        self.assertEqual(configuration["persona"], pinned)
        self.assertIn("Restart-pinned instruction.", json.dumps(self.turn(session)))

    def test_persona_effort_unsupported_by_model_is_rejected_without_session(self):
        self.import_persona(
            "unsupported-effort",
            "---\neffort: unsupported-level\n---\nInstruction.",
        )
        session = operation_id()
        with self.assertRaises(urllib.error.HTTPError) as rejected:
            self.api(
                f"/sessions/{session}",
                {
                    "kind": "new",
                    "workspace": self.workspace,
                    "provider_profile": self.app.profile,
                    "persona": "unsupported-effort",
                },
                method="PUT",
                headers={"If-None-Match": "*"},
            )
        self.assertEqual(rejected.exception.code, 400)
        with self.assertRaises(urllib.error.HTTPError):
            self.api(f"/sessions/{session}?tail=0")

    def test_unknown_persona_is_rejected_without_creating_session(self):
        session = operation_id()
        with self.assertRaises(urllib.error.HTTPError):
            self.api(
                f"/sessions/{session}",
                {
                    "kind": "new",
                    "workspace": self.workspace,
                    "provider_profile": self.app.profile,
                    "persona": "not-imported",
                },
                method="PUT",
                headers={"If-None-Match": "*"},
            )
        with self.assertRaises(urllib.error.HTTPError):
            self.api(f"/sessions/{session}?tail=0")
