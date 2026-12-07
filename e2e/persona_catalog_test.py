"""Catalog editing and explicit file reload preserve CAS, provenance, and pinned
sessions."""

import concurrent.futures
import json
import sqlite3
import unittest
import urllib.error
import urllib.parse
from pathlib import Path
from typing import Any

from harness import Albedo, exclusive, operation_id


class PersonaCatalogTest(unittest.TestCase):
    def setUp(self) -> None:
        self.app = Albedo().__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.workspace = str(self.app.workspace)
        self.directory = self.app.workspace / ".albedo" / "personas"
        self.directory.mkdir(parents=True)

    def api(
        self, path: str, body: dict[str, Any] | None = None, **options: Any
    ) -> tuple[dict[str, Any], Any]:
        with self.app.api(path, body, **options) as response:
            return json.load(response), response.headers.get("ETag")

    def detail(
        self, slug: str, *, workspace: str | None = None
    ) -> tuple[dict[str, Any], Any]:
        query = urllib.parse.urlencode(
            {"workspace": self.workspace if workspace is None else workspace}
        )
        return self.api(f"/extensions/personas/items/{slug}?{query}")

    def edit(
        self,
        slug: str,
        body: str,
        *,
        etag: str | None = None,
        workspace: str | None = None,
        **fields: Any,
    ) -> tuple[dict[str, Any], Any]:
        return self.api(
            f"/extensions/personas/items/{slug}",
            {
                "workspace": self.workspace if workspace is None else workspace,
                "name": "Catalog Guide",
                "description": "",
                "model": None,
                "effort": None,
                "body": body,
                "includes": [],
                **fields,
            },
            method="PUT",
            headers={"If-Match": etag} if etag else {"If-None-Match": "*"},
        )

    def reload(self, workspace: str | None = None) -> dict[str, Any]:
        return self.api(
            "/extensions/personas/reload",
            {"workspace": self.workspace if workspace is None else workspace},
            method="POST",
        )[0]

    def import_file(
        self, path: Path | str, *, etag: str | None = None
    ) -> tuple[dict[str, Any], Any]:
        return self.api(
            "/extensions/personas/import",
            {"workspace": self.workspace, "path": str(path)},
            method="POST",
            headers={"If-Match": etag} if etag else {"If-None-Match": "*"},
        )

    def archive(self, slug: str, etag: str) -> None:
        query = urllib.parse.urlencode({"workspace": self.workspace})
        with self.app.api(
            f"/extensions/personas/items/{slug}?{query}",
            method="DELETE",
            headers={"If-Match": etag},
        ) as response:
            self.assertEqual(response.status, 204)

    def test_editor_and_preview_resolve_includes_without_a_persona_directory(
        self,
    ) -> None:
        self.directory.rmdir()
        block = self.directory.parent / "fresh-block.md"
        block.write_text("Instruction outside the unwritten source directory.")
        payload = {
            "workspace": self.workspace,
            "name": "Fresh Guide",
            "description": "",
            "model": None,
            "effort": None,
            "body": "Draft instruction.",
            "includes": ["../fresh-block.md"],
        }
        preview, _ = self.api(
            "/extensions/personas/items/fresh-guide/preview", payload, method="POST"
        )
        saved, _ = self.edit(
            "fresh-guide", payload["body"], includes=payload["includes"]
        )
        self.assertEqual(saved["instructions"], preview["instructions"])
        self.assertIn(block.read_text(), saved["instructions"])
        self.assertFalse(self.directory.exists())

    def test_editor_resolves_includes_without_creating_or_rewriting_sources(
        self,
    ) -> None:
        block = self.app.workspace / ".albedo" / "guide.md"
        block.write_text("Included instruction.")
        body = "An editable body. " * 2000  # Exceeds the former path-only request cap.
        saved, etag = self.edit("editor-guide", body, includes=["../guide.md"])
        self.assertEqual(saved["source"], str(self.directory / "editor-guide.md"))
        self.assertFalse((self.directory / "editor-guide.md").exists())
        self.assertEqual(saved["body"], body)
        self.assertEqual(saved["includes"], ["../guide.md"])
        self.assertEqual(saved["instructions"], "Included instruction.\n\n" + body)
        self.assertEqual(self.detail("editor-guide"), (saved, etag))
        updated, next_etag = self.edit(
            "editor-guide", "Revised body.", etag=etag, includes=["../guide.md"]
        )
        self.assertGreater(updated["revision"], saved["revision"])
        self.assertNotEqual(next_etag, etag)
        self.assertFalse((self.directory / "editor-guide.md").exists())
        self.assertEqual(block.read_text(), "Included instruction.")
        included_only, _ = self.edit(
            "editor-guide", "", etag=next_etag, includes=["../guide.md"]
        )
        self.assertEqual(included_only["body"], "")
        self.assertEqual(included_only["instructions"], "Included instruction.\n\n")

        other = self.app.workspace / "explicit"
        other.mkdir()
        source = other / "custom-guide.md"
        source.write_text("Imported body.")
        (other / "block.md").write_text("Source-relative include.")
        imported, imported_etag = self.import_file(source)
        edited, _ = self.edit(
            "custom-guide",
            "Catalog-only body.",
            etag=imported_etag,
            includes=["block.md"],
        )
        self.assertEqual(edited["source"], imported["source"])
        self.assertEqual(
            edited["instructions"], "Source-relative include.\n\nCatalog-only body."
        )
        self.assertEqual(source.read_text(), "Imported body.")

    def test_composed_preview_is_read_only_for_saved_and_unsaved_personas(self) -> None:
        source = self.directory / "preview-guide.md"
        source.write_text("Original imported instructions.")
        _, imported_etag = self.import_file(source)
        saved, etag = self.edit(
            "preview-guide", "Saved editor instructions.", etag=imported_etag
        )
        block = self.directory.parent / "preview-block.md"
        block.write_text("Included preview instructions.")
        payload = {
            "workspace": self.workspace,
            "name": "Unsaved preview name",
            "description": "",
            "model": None,
            "effort": None,
            "body": "",
            "includes": ["../preview-block.md"],
        }
        preview, _ = self.api(
            "/extensions/personas/items/preview-guide/preview",
            payload,
            method="POST",
            headers={"If-Match": etag},
        )
        self.assertEqual(
            preview, {"instructions": "Included preview instructions.\n\n"}
        )
        self.assertEqual(self.detail("preview-guide"), (saved, etag))
        self.assertEqual(source.read_text(), "Original imported instructions.")
        self.assertEqual(
            [item["id"] for item in self.reload()["conflicts"]], ["preview-guide"]
        )
        with self.assertRaises(urllib.error.HTTPError) as stale:
            self.api(
                "/extensions/personas/items/preview-guide/preview",
                payload,
                method="POST",
                headers={"If-Match": imported_etag},
            )
        self.assertEqual(stale.exception.code, 412)
        draft, _ = self.api(
            "/extensions/personas/items/unsaved-preview/preview",
            payload,
            method="POST",
        )
        self.assertEqual(draft, preview)
        self.assertFalse((self.directory / "unsaved-preview.md").exists())
        with self.assertRaises(urllib.error.HTTPError) as absent:
            self.detail("unsaved-preview")
        self.assertEqual(absent.exception.code, 404)
        self.assertEqual(self.detail("preview-guide"), (saved, etag))

    def test_editor_stale_concurrent_and_invalid_writes_preserve_current_head(
        self,
    ) -> None:
        initial, etag = self.edit("conditional-guide", "Initial body.")
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            futures = [
                pool.submit(self.edit, "conditional-guide", body, etag=etag)
                for body in ("First competing body.", "Second competing body.")
            ]
            results = []
            for future in futures:
                try:
                    results.append((200, future.result()))
                except urllib.error.HTTPError as error:
                    results.append((error.code, None))
        self.assertEqual(sorted(status for status, _ in results), [200, 412])
        saved, current_etag = self.detail("conditional-guide")
        self.assertEqual(saved["revision"], initial["revision"] + 1)
        invalid_cases: tuple[tuple[str, dict[str, Any]], ...] = (
            ("Invalid include.", {"includes": ["missing.md"]}),
            ("", {}),
            ("x" * 1_048_577, {}),
            ("Invalid model.", {"model": "without-provider"}),
        )
        for body, fields in invalid_cases:
            with (
                self.subTest(fields=fields),
                self.assertRaises(urllib.error.HTTPError) as invalid,
            ):
                self.edit("conditional-guide", body, etag=current_etag, **fields)
            self.assertEqual(invalid.exception.code, 400)
        with self.assertRaises(urllib.error.HTTPError) as stale:
            self.edit("conditional-guide", "Stale body.", etag=etag)
        self.assertEqual(stale.exception.code, 412)
        self.assertEqual(self.detail("conditional-guide"), (saved, current_etag))

    def test_reload_recomposes_changed_includes_but_keeps_session_snapshot(
        self,
    ) -> None:
        block = self.app.workspace / ".albedo" / "shared.md"
        block.write_text("First included instruction.")
        source = self.directory / "reload-guide.md"
        source.write_text(
            "---\nname: Reload Guide\nincludes: [../shared.md]\n---\nFile body."
        )
        first = self.reload()
        self.assertEqual([item["id"] for item in first["imported"]], ["reload-guide"])
        before, _ = self.detail("reload-guide")
        session = operation_id()
        created, _ = self.api(
            f"/sessions/{session}",
            {
                "kind": "new",
                "workspace": self.workspace,
                "provider_profile": self.app.profile,
                "prompts": {
                    "system": before["instructions"],
                    "compaction": before.get("compaction"),
                    "sources": [
                        {
                            "name": before["name"],
                            "path": before["source"],
                            "workspace": before["workspace"] or None,
                            "id": before["id"],
                            "revision": before["revision"],
                        }
                    ],
                },
                "assistant_name": before["name"],
            },
            method="PUT",
            headers={"If-None-Match": "*"},
        )
        self.assertIn("reload-guide", self.reload()["unchanged"])
        block.write_text("Second included instruction.")
        changed = self.reload()
        self.assertEqual([item["id"] for item in changed["imported"]], ["reload-guide"])
        after, _ = self.detail("reload-guide")
        self.assertGreater(after["revision"], before["revision"])
        self.assertEqual(
            after["instructions"], "Second included instruction.\n\nFile body."
        )
        configuration, _ = self.api(f"/sessions/{session}/configuration")
        self.assertEqual(configuration["prompts"], created["prompts"])
        self.assertEqual(
            configuration["prompts"]["sources"][0]["revision"], before["revision"]
        )
        self.assertEqual(configuration["assistant_name"], before["name"])

    @exclusive
    def test_reload_conflicts_survive_restart_and_explicit_import_resolves_them(
        self,
    ) -> None:
        source = self.directory / "diverged-guide.md"
        source.write_text("Initial file instructions.")
        imported, etag = self.import_file(source)
        edited, current_etag = self.edit(
            "diverged-guide", "UI instructions.", etag=etag
        )
        self.app.restart()
        source.write_text("Changed file instructions.")
        outcome = self.reload()
        self.assertEqual(outcome["imported"], [])
        self.assertEqual(
            [(item["id"], item["workspace"]) for item in outcome["conflicts"]],
            [("diverged-guide", self.workspace)],
        )
        self.assertEqual(self.detail("diverged-guide"), (edited, current_etag))
        resolved, _ = self.import_file(source, etag=current_etag)
        self.assertGreater(resolved["revision"], imported["revision"])
        source.write_text("A later file instruction.")
        self.assertEqual(
            [item["id"] for item in self.reload()["imported"]], ["diverged-guide"]
        )
        self.assertEqual(
            self.detail("diverged-guide")[0]["instructions"],
            "A later file instruction.",
        )

    def test_reload_invalid_deleted_and_archived_sources_do_not_erase_heads(
        self,
    ) -> None:
        source = self.directory / "kept-guide.md"
        source.write_text("Kept instructions.")
        before, etag = self.import_file(source)
        long_include = "🪶" * 1000 + ".md"
        source.write_text(
            "---\nincludes: ["
            + json.dumps(long_include, ensure_ascii=False)
            + "]\n---\nBroken file."
        )
        valid = self.directory / "valid-neighbor.md"
        valid.write_text("Valid neighboring instructions.")
        result = self.reload()
        self.assertEqual([item["path"] for item in result["errors"]], [str(source)])
        self.assertLessEqual(len(result["errors"][0]["message"]), 257)
        self.assertLessEqual(
            len(
                json.dumps(result["errors"][0]["message"], ensure_ascii=False).encode()
            ),
            1542,
        )
        self.assertEqual(
            [item["id"] for item in result["imported"]], ["valid-neighbor"]
        )
        self.assertEqual(self.detail("kept-guide"), (before, etag))
        source.unlink()
        self.reload()
        self.assertEqual(self.detail("kept-guide"), (before, etag))
        self.archive("kept-guide", etag)
        source.write_text("Do not resurrect these instructions.")
        self.assertEqual(self.reload()["imported"], [])
        with self.assertRaises(urllib.error.HTTPError) as missing:
            self.detail("kept-guide")
        self.assertEqual(missing.exception.code, 404)

    @exclusive
    def test_reload_uses_private_daemon_home_and_exact_workspace_scope(self) -> None:
        personal = self.app.home / "personas"
        personal.mkdir()
        (personal / "scope-guide.md").write_text("Private personal instructions.")
        (self.directory / "scope-guide.md").write_text("Workspace instructions.")
        # A conventional user-home directory must not leak into a private daemon.
        user_personal = self.app.home.parent / "user-home" / ".albedo" / "personas"
        user_personal.mkdir(parents=True)
        (user_personal / "unwanted-guide.md").write_text("Wrong home.")
        outcome = self.reload()
        self.assertEqual(
            {item["workspace"] for item in outcome["imported"]}, {"", self.workspace}
        )
        self.assertEqual(
            self.detail("scope-guide")[0]["instructions"], "Workspace instructions."
        )
        self.assertEqual(
            self.detail("scope-guide", workspace="")[0]["instructions"],
            "Private personal instructions.",
        )
        with self.assertRaises(urllib.error.HTTPError) as unwanted:
            self.detail("unwanted-guide", workspace="")
        self.assertEqual(unwanted.exception.code, 404)
        self.assertEqual(self.reload(workspace="")["imported"], [])

    @exclusive
    def test_old_catalog_definitions_upgrade_without_losing_reload_provenance(
        self,
    ) -> None:
        source = self.directory / "legacy-guide.md"
        blocks = self.app.workspace / ".albedo" / "legacy-blocks"
        blocks.mkdir()
        for index in range(3):
            (blocks / f"part-{index}.md").write_text(str(index) * 180_000)
        source.write_text(
            "---\nincludes: [../legacy-blocks/part-0.md, "
            "../legacy-blocks/part-1.md, ../legacy-blocks/part-2.md]\n---\n"
            "Legacy imported body."
        )
        original, _ = self.import_file(source)
        self.assertGreater(len(original["instructions"].encode()), 524_288)

        def prepare(app: Albedo) -> None:
            with sqlite3.connect(app.home / "albedo.sqlite") as database:
                old = dict(original)
                old.pop("body", None)
                old.pop("includes")
                database.execute(
                    (
                        "UPDATE persona_definitions SET definition=? WHERE workspace=? "
                        "AND id=?"
                    ),
                    (json.dumps(old), self.workspace, "legacy-guide"),
                )
                database.execute("DROP TABLE persona_file_baselines")

        self.app.restart(prepare=prepare)
        decoded, _ = self.detail("legacy-guide")
        self.assertNotIn("body", decoded)
        self.assertEqual(
            decoded.get("body", decoded["instructions"]), original["instructions"]
        )
        self.assertEqual(decoded["includes"], [])
        self.assertLess(len(json.dumps(decoded).encode()), 1_048_576)
        source.write_text("Updated legacy file instructions.")
        outcome = self.reload()
        self.assertEqual(outcome["conflicts"], [])
        self.assertEqual([item["id"] for item in outcome["imported"]], ["legacy-guide"])
        self.assertEqual(
            self.detail("legacy-guide")[0]["instructions"],
            "Updated legacy file instructions.",
        )
        _, current_etag = self.detail("legacy-guide")
        large_edit, _ = self.edit(
            "legacy-guide", decoded["instructions"], etag=current_etag
        )
        self.assertNotIn("body", large_edit)
        self.assertEqual(large_edit["instructions"], original["instructions"])
        self.assertEqual(source.read_text(), "Updated legacy file instructions.")

    @exclusive
    def test_plain_editor_heads_do_not_gain_file_import_provenance_on_restart(
        self,
    ) -> None:
        saved, etag = self.edit("editor-only-guide", "Catalog-only instructions.")
        self.assertNotIn("body", saved)
        self.assertEqual(saved["includes"], [])
        source = self.directory / "editor-only-guide.md"
        source.write_text("An independently authored source file.")
        self.app.restart()
        result = self.reload()
        self.assertEqual(result["imported"], [])
        self.assertEqual(
            [item["id"] for item in result["conflicts"]], ["editor-only-guide"]
        )
        self.assertEqual(self.detail("editor-only-guide"), (saved, etag))

    def test_session_reload_personas_bridge_imports_files_without_selecting_one(
        self,
    ) -> None:
        session = self.app.session()
        source = self.directory / "bridge-guide.md"
        source.write_text("Bridge-imported instructions.")
        report, _ = self.api(
            f"/sessions/{session}/reload", {"target": "personas"}, method="POST"
        )
        self.assertEqual([item["id"] for item in report["imported"]], ["bridge-guide"])
        self.assertEqual(report["conflicts"], [])
        self.assertEqual(report["errors"], [])
        self.assertEqual(
            self.detail("bridge-guide")[0]["instructions"],
            "Bridge-imported instructions.",
        )
        configuration, _ = self.api(f"/sessions/{session}/configuration")
        self.assertIsNone(configuration["prompts"])
        unchanged, _ = self.api(
            f"/sessions/{session}/reload", {"target": "personas"}, method="POST"
        )
        self.assertEqual(unchanged["imported"], [])
        self.assertIn("bridge-guide", unchanged["unchanged"])

    @exclusive
    def test_real_cli_reload_select_refresh_and_clear_persona(self) -> None:
        # harness.cli runs from ROOT, not this fixture's workspace. There is no
        # root workspace flag; --global keeps reload on this private daemon home.
        personal = self.app.home / "personas"
        personal.mkdir()
        source = personal / "cli-guide.md"
        source.write_text("---\nname: CLI Guide\n---\nFirst CLI instructions.")
        output = self.app.cli("personas", "reload", "--global")
        self.assertIn("1 imported", output)
        first, _ = self.detail("cli-guide", workspace="")
        session = self.app.session()
        self.app.cli("personas", "select", session, "cli-guide", "--apply-defaults")
        selected, _ = self.api(f"/sessions/{session}/configuration")
        selected_source = selected["prompts"]["sources"][0]
        self.assertEqual(selected_source["id"], "cli-guide")
        self.assertEqual(selected_source["workspace"], "")
        self.assertEqual(selected_source["revision"], first["revision"])
        self.assertEqual(selected["assistant_name"], "CLI Guide")
        source.write_text("---\nname: CLI Guide\n---\nUpdated CLI instructions.")
        self.app.cli("personas", "reload", "--global")
        reloaded, _ = self.detail("cli-guide", workspace="")
        self.assertGreater(reloaded["revision"], first["revision"])
        unchanged, _ = self.api(f"/sessions/{session}/configuration")
        self.assertEqual(unchanged["prompts"], selected["prompts"])
        self.assertEqual(unchanged["assistant_name"], selected["assistant_name"])
        self.app.cli("personas", "select", session, "cli-guide")
        refreshed, _ = self.api(f"/sessions/{session}/configuration")
        self.assertEqual(
            refreshed["prompts"]["sources"][0]["revision"], reloaded["revision"]
        )
        self.assertEqual(refreshed["assistant_name"], "CLI Guide")
        self.app.cli("personas", "select", session, "--clear")
        cleared, _ = self.api(f"/sessions/{session}/configuration")
        self.assertIsNone(cleared["prompts"])
        self.assertIsNone(cleared["assistant_name"])

    def test_reload_rejects_oversized_scan_before_importing_any_files(self) -> None:
        for index in range(201):
            (self.directory / f"bounded-{index}.md").write_text(
                "Candidate instruction."
            )
        with self.assertRaises(urllib.error.HTTPError) as invalid:
            self.reload()
        self.assertEqual(invalid.exception.code, 400)
        with self.assertRaises(urllib.error.HTTPError) as absent:
            self.detail("bounded-0")
        self.assertEqual(absent.exception.code, 404)
