"""Installed skills follow package symlinks and keep resource bases across
reloads, and every skill a session loads stays recorded for it."""

import json
import os
from pathlib import Path
import shutil
import unittest

from harness import Albedo, Provider, exclusive, operation_id, python, text, wait_until
from fake_provider import title_input


class SkillSymlinkTests(unittest.TestCase):
    def setUp(self):
        self.code = ""
        self.provider = Provider(self.reply)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses")
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.external = self.app.root / f"packages-{self.app.workspace.name}"
        self.external.mkdir()
        self.addCleanup(shutil.rmtree, self.external)
        self.installed = self.app.workspace / ".agents/skills"
        self.installed.mkdir(parents=True)
        self.session = self.app.session()
        self.route = f"/sessions/{self.session}/catalog?kind=skills"

    def reply(self, request):
        if request["input"][-1].get("type") == "function_call_output":
            return text("done")
        return python(self.code) if self.code else text("ok")

    def request(self, path, body=None):
        with self.app.api(path, body) as response:
            return json.load(response)

    def skill(self, directory, name, body="INSTRUCTIONS", named=True):
        directory.mkdir(parents=True, exist_ok=True)
        source = directory / "SKILL.md"
        field = f"name: {name}\n" if named else ""
        source.write_text(f"---\n{field}description: {name}\n---\n{body}\n")
        return source

    def reload(self):
        self.request(
            f"/sessions/{self.session}/reload",
            {"target": "session"},
        )

    def probe(self, code):
        self.code = code + "\nprint('SKILL_PROBE_OK')"
        before = len(self.provider.requests)
        self.app.prompt(self.session, "probe installed skills").close()
        self.app.idle(self.session)
        requests = [item["request"] for item in self.provider.requests[before:]]
        output = next(
            item["output"]
            for item in reversed(requests[-1]["input"])
            if item.get("type") == "function_call_output"
        )
        self.assertIn("SKILL_PROBE_OK", output, output)
        return requests[0]

    def test_imagegen_skill_activates_and_keeps_its_attributed_resources(self):
        source = (
            Path(__file__).resolve().parents[1] / "apps/albedo/priv/skills/imagegen"
        )
        shutil.copytree(source, self.installed / "imagegen")
        self.reload()
        request = self.probe(
            "activation = await commands.invoke('/imagegen')\n"
            "assert 'imagegen.generate' in activation['instructions'], activation\n"
            "skill_resources = (await skills.resources('imagegen')).resources\n"
            "for path in ['SKILL.md', 'SOURCES.md', 'LICENSE.txt', 'references/art-direction.md']:\n"
            "    assert path in skill_resources, skill_resources\n"
            "direction = await skills.read('imagegen', resource='references/art-direction.md')\n"
            "assert 'Diagnose before revising' in direction.content\n"
            "sources = await skills.read('imagegen', resource='SOURCES.md')\n"
            "assert '49f948faa9258a0c61caceaf225e179651397431' in sources.content\n"
            "assert '2c5958ecac7cee2b583967a2c4981d0f4a75c579' in sources.content\n"
            "licence = await skills.read('imagegen', resource='LICENSE.txt')\n"
            "assert 'Apache License' in licence.content"
        )
        self.assertIn("imagegen", request["instructions"])

    def test_external_directory_links_discover_activate_and_read_resources(self):
        for name, relative in [("absolute", False), ("relative", True)]:
            source = self.skill(
                self.external / f"hash-{name}-package", name, f"BODY_{name}"
            )
            link = self.installed / name
            target = (
                os.path.relpath(source.parent, link.parent)
                if relative
                else source.parent
            )
            link.symlink_to(target, target_is_directory=True)
            (source.parent / "reference.txt").write_text(f"REFERENCE_{name}")
        catalog = self.request(self.route)
        for name in ("absolute", "relative"):
            row = next(
                row
                for row in catalog["discovery"]["candidates"]
                if row["title"] == name
            )
            self.assertEqual(row["source"], str(self.installed / name / "SKILL.md"))
            self.assertEqual(
                row["resolved_source"],
                str((self.installed / name / "SKILL.md").resolve()),
            )
        self.reload()
        request = self.probe(
            "for name in ['absolute', 'relative']:\n"
            "    activation = await commands.invoke('/' + name)\n"
            "    assert 'BODY_' + name in activation['instructions'], activation\n"
            f"    assert activation['source'] == {str(self.installed)!r} + '/' + name + '/SKILL.md', activation\n"
            "    res = await skills.resources(name)\n"
            "    assert 'reference.txt' in res.resources, res\n"
            "    page = await skills.read(name, resource='reference.txt')\n"
            "    assert page.content == 'REFERENCE_' + name, page"
        )
        for name in ("absolute", "relative"):
            self.assertIn(
                str(self.installed / name / "SKILL.md"), request["instructions"]
            )

    def test_a_skill_without_a_name_takes_its_directory_name(self):
        self.skill(self.installed / "unnamed", "unnamed", "BODY_unnamed", named=False)
        self.skill(self.installed / "Not_A_Name", "x", named=False)
        catalog = self.request(self.route)
        rows = {row["title"]: row for row in catalog["discovery"]["candidates"]}
        self.assertTrue(rows["unnamed"]["valid"], rows["unnamed"])
        self.assertIsNone(rows["unnamed"]["diagnostic"])
        self.reload()
        self.probe(
            "activation = await commands.invoke('/unnamed')\n"
            "assert 'BODY_unnamed' in activation['instructions'], activation"
        )
        # A directory that is no valid skill name cannot stand in for one.
        details = [item["detail"] for item in catalog["discovery"]["diagnostics"]]
        self.assertTrue(
            any("directory name is not a valid skill name" in text for text in details),
            details,
        )

    def test_metadata_edits_require_reload_without_replacing_the_file(self):
        source = self.skill(self.installed / "metadata", "metadata")
        self.reload()
        original_inode = source.stat().st_ino
        source.write_text(
            source.read_text().replace("description: metadata", "description: updated")
        )
        self.assertEqual(source.stat().st_ino, original_inode)
        self.probe(
            "for operation in [lambda: commands.invoke('/metadata'), lambda: skills.resources('metadata'), lambda: skills.read('metadata')]:\n"
            "    try:\n"
            "        await operation()\n"
            "        assert False, 'changed metadata must require reload'\n"
            "    except (CommandsError, SkillsError) as error:\n"
            "        assert 'metadata changed' in str(error), error"
        )
        self.reload()
        self.probe(
            "activation = await commands.invoke('/metadata')\n"
            "assert activation['description'] == 'updated', activation"
        )

    def test_linked_instructions_keep_installed_siblings_and_follow_resource_links(
        self,
    ):
        source = self.skill(self.external / "hash-instructions", "file-linked")
        renamed = source.with_name("package-instructions.md")
        source.rename(renamed)
        source = renamed
        directory = self.installed / "file-linked"
        directory.mkdir()
        (directory / "SKILL.md").symlink_to(source)
        (directory / "local.txt").write_text("INSTALLED_SIBLING")
        (source.parent / "local.txt").write_text("WRONG_TARGET_SIBLING")
        resources = self.external / "hash-resources"
        resources.mkdir()
        (resources / "reference.txt").write_text("LINKED_RESOURCE")
        (resources / "cycle").symlink_to(resources, target_is_directory=True)
        (directory / "references").symlink_to(resources, target_is_directory=True)
        (directory / "other-references").symlink_to(resources, target_is_directory=True)
        (directory / "asset.txt").symlink_to(
            os.path.relpath(resources / "reference.txt", directory)
        )
        self.reload()
        self.probe(
            "activation = await commands.invoke('/file-linked')\n"
            f"assert activation['source'] == {str(directory / 'SKILL.md')!r}, activation\n"
            "res = await skills.resources('file-linked')\n"
            "assert set(res.resources) == {'SKILL.md', 'local.txt', 'asset.txt', 'references/reference.txt', 'other-references/reference.txt'}, res\n"
            "assert (await skills.read('file-linked', resource='local.txt')).content == 'INSTALLED_SIBLING'\n"
            "assert (await skills.read('file-linked', resource='references/reference.txt')).content == 'LINKED_RESOURCE'\n"
            "assert (await skills.read('file-linked', resource='asset.txt')).content == 'LINKED_RESOURCE'\n"
            "for path in ['../SKILL.md', '/etc/passwd']:\n"
            "    try:\n"
            "        await skills.read('file-linked', resource=path)\n"
            "        assert False, path\n"
            "    except SkillsError:\n"
            "        pass"
        )

        replacement = self.external / "replacement-resource.txt"
        replacement.write_text("UPDATED_RESOURCE")
        (directory / "asset.txt").unlink()
        (directory / "asset.txt").symlink_to(replacement)
        self.probe(
            "assert (await skills.read('file-linked', resource='asset.txt')).content == 'UPDATED_RESOURCE'"
        )

    def test_changed_selections_require_reload(self):
        for change in ("directory", "instructions", "replacement"):
            with self.subTest(change=change):
                name = f"pinned-{change}"
                first = self.skill(self.external / f"first-{change}", name)
                installed = self.installed / name
                if change == "instructions":
                    installed.mkdir()
                    link = installed / "SKILL.md"
                    link.symlink_to(first)
                else:
                    link = installed
                    link.symlink_to(first.parent, target_is_directory=True)
                (installed / "resource.txt").write_text("FIRST_RESOURCE")
                self.reload()
                initial = self.request(self.route)

                if change == "replacement":
                    replacement = first.with_name("replacement.md")
                    replacement.write_bytes(first.read_bytes())
                    replacement.replace(first)
                    expected_resource = "FIRST_RESOURCE"
                    current = first
                else:
                    current = self.skill(self.external / f"second-{change}", name)
                    link.unlink()
                    if change == "directory":
                        link.symlink_to(current.parent, target_is_directory=True)
                        (current.parent / "resource.txt").write_text("SECOND_RESOURCE")
                        expected_resource = "SECOND_RESOURCE"
                    else:
                        link.symlink_to(current)
                        expected_resource = "FIRST_RESOURCE"
                self.assertNotEqual(
                    initial["discovery"]["revision"],
                    self.request(self.route)["discovery"]["revision"],
                )
                self.probe(
                    f"for operation in [lambda: commands.invoke('/' + {name!r}), lambda: skills.resources({name!r}), lambda: skills.read({name!r})]:\n"
                    "    try:\n"
                    "        await operation()\n"
                    "        assert False, 'changed selection must require reload'\n"
                    "    except (CommandsError, SkillsError) as error:\n"
                    "        assert 'reload' in str(error).lower(), error"
                )
                self.reload()
                self.probe(
                    f"assert 'INSTRUCTIONS' in (await commands.invoke('/' + {name!r}))['instructions']\n"
                    f"assert (await skills.read({name!r}, resource='resource.txt')).content == {expected_resource!r}"
                )
                current.write_text(
                    current.read_text().replace("INSTRUCTIONS", "NEW_BODY")
                )
                self.probe(
                    f"assert 'NEW_BODY' in (await commands.invoke('/' + {name!r}))['instructions']"
                )


@exclusive
class SkillLoadTests(unittest.TestCase):
    """A skill load is a durable fact of the session: the cell that loaded it
    names it in its trace, a user's slash activation names it in its entry,
    and the session's list of loads survives a restart."""

    def setUp(self):
        self.codes: list[str] = []
        self.provider = Provider(self.reply)
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider, protocol="responses")
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.source = self.app.workspace / ".agents/skills/demo/SKILL.md"
        self.source.parent.mkdir(parents=True)
        self.source.write_text("---\nname: demo\ndescription: demo\n---\nDEMO_BODY\n")
        (self.source.parent / "notes.txt").write_text("NOTES")
        self.session = self.app.session()

    def reply(self, request):
        if request["input"][-1].get("type") == "function_call_output":
            return text("done")
        return python(self.codes.pop(0)) if self.codes else text("ok")

    def cell(self, code):
        self.codes.append(code + "\nprint('LOAD_PROBE_OK')")
        self.app.prompt(self.session, "use the demo skill").close()
        self.app.idle(self.session)

    def activate(self, arguments):
        """Runs /demo as the person would, through a skill input."""
        with self.app.api(f"/sessions/{self.session}/catalog?kind=skills") as response:
            discovery = json.load(response)["discovery"]
        candidate = next(r for r in discovery["candidates"] if r["title"] == "demo")
        with self.app.api(
            f"/sessions/{self.session}/inputs/{operation_id()}",
            {
                "kind": "skill",
                "candidate_id": candidate["id"],
                "catalog_revision": discovery["revision"],
                "arguments": arguments,
            },
            method="PUT",
        ):
            pass
        self.app.idle(self.session)

    def traces(self):
        return [
            part["trace"]
            for entry in self.app.history(self.session)["items"]
            if entry["kind"] == "tool_result"
            for part in entry["content"]
            if part["kind"] == "trace"
        ]

    def skill_activities(self, trace):
        return [a for a in trace["activities"] if a["kind"] == "skill"]

    def loads(self):
        path = f"/extensions/skills/loads?session_id={self.session}"
        with self.app.api(path) as response:
            return json.load(response)["items"]

    def glance(self):
        with self.app.api(f"/sessions/{self.session}?view=status") as response:
            glances = json.load(response)["glances"]
        return next(g for g in glances if g["title"] == "skills")

    def test_loads_are_traced_listed_and_survive_a_restart(self):
        expected = {"scope": "workspace", "source": str(self.source)}
        # a resource, or a later page of SKILL.md, is no load
        self.cell(
            "await skills.read('demo', 'notes.txt')\n"
            "await skills.read('demo', offset=4)"
        )
        self.assertEqual(self.skill_activities(self.traces()[-1]), [])
        self.assertEqual(self.loads(), [])
        # reading SKILL.md from the start loads it, noted once per cell and
        # counted per read; the model's page carries nothing extra
        self.cell(
            "page = await skills.read('demo')\n"
            "assert 'DEMO_BODY' in page.content and 'skill' not in page, page\n"
            "await skills.read('demo')"
        )
        self.assertEqual(
            self.skill_activities(self.traces()[-1]),
            [{"kind": "skill", "target": "demo", "skill": expected}],
        )
        self.cell(
            "activation = await commands.demo()\n"
            "assert activation['scope'] == 'workspace', activation"
        )
        self.assertEqual(
            self.skill_activities(self.traces()[-1]),
            [{"kind": "skill", "target": "demo", "skill": expected}],
        )
        # a user's slash activation names the skill in its own entry
        self.activate("go")

        def user_skill():
            return [
                part["value"]
                for entry in self.app.history(self.session)["items"]
                if entry["kind"] == "user"
                for part in entry["content"]
                if part["kind"] == "json" and part["field"] == "skill"
            ]

        self.assertEqual(user_skill(), [{"name": "demo", **expected}])
        self.assertEqual(
            [(row["name"], row["scope"], row["count"]) for row in self.loads()],
            [("demo", "workspace", 4)],
        )
        self.assertEqual(
            [(row["text"], row["badge"]) for row in self.glance()["rows"]],
            [("demo", "workspace")],
        )

        self.app.restart()
        self.assertEqual(len(self.skill_activities(self.traces()[1])), 1)
        self.assertEqual(user_skill(), [{"name": "demo", **expected}])
        self.assertEqual([row["name"] for row in self.loads()], ["demo"])

    def test_inline_mentions_load_each_available_skill_once_and_keep_the_message(self):
        for name, body in [
            ("second", "SECOND_BODY"),
            ("late", "LATE_BODY"),
            ("unused", "UNUSED_BODY"),
        ]:
            source = self.source.parent.parent / name / "SKILL.md"
            source.parent.mkdir()
            source.write_text(f"---\nname: {name}\ndescription: {name}\n---\n{body}\n")
        message = (
            'Check this with "$demo" and **$second**, then $demo again. '
            "Leave $unknown, cost$unused, \\$unused and `$unused` alone.\n"
            # an indented marker is code: it neither opens nor closes a fence
            "    ~~~\n"
            "    $unused\n"
            "\n"
            "Then $late.\n"
            "```\n    ```\n$unused\n```\n"
            # a fence closes only on a bare marker run of at least its length
            "~~~\n~~~not-a-close\n$unused\n~~~\n"
        )
        self.app.prompt(self.session, message).close()
        self.app.idle(self.session)
        forwarded = json.dumps(
            self.provider.requests[0]["request"]["input"], ensure_ascii=False
        )
        self.assertEqual(forwarded.count("Check this with"), 1)
        self.assertEqual(forwarded.count("DEMO_BODY"), 1)
        self.assertEqual(forwarded.count("SECOND_BODY"), 1)
        self.assertEqual(forwarded.count("LATE_BODY"), 1)
        self.assertNotIn("UNUSED_BODY", forwarded)
        self.assertEqual(
            sorted((row["name"], row["count"]) for row in self.loads()),
            [("demo", 1), ("late", 1), ("second", 1)],
        )
        users = [
            part["text"]
            for entry in self.app.history(self.session)["items"]
            if entry["kind"] == "user"
            for part in entry["content"]
            if part["kind"] == "text"
        ]
        self.assertEqual(users, [message])
        self.app.prompt(self.session, "Use $demo and $demo again.").close()
        self.app.idle(self.session)
        self.assertEqual(
            sorted((row["name"], row["count"]) for row in self.loads()),
            [("demo", 2), ("late", 1), ("second", 1)],
        )

    def test_attached_filenames_do_not_activate_skills_but_prose_still_does(self):
        for message, expected in [
            ("Read the report.", []),
            ("Use $demo to read the report.", [("demo", 1)]),
        ]:
            with self.subTest(message=message):
                before = len(self.provider.requests)
                self.app.api(
                    f"/sessions/{self.session}/inputs/{operation_id()}",
                    {
                        "kind": "message",
                        "text": message,
                        "files": [
                            {"name": "report $demo.txt", "data": "ZmlsZSBieXRlcw=="}
                        ],
                    },
                    method="PUT",
                ).close()
                self.app.idle(self.session)
                self.assertEqual(
                    [(row["name"], row["count"]) for row in self.loads()], expected
                )
                forwarded = json.dumps(
                    self.provider.requests[before]["request"]["input"]
                )
                self.assertEqual("DEMO_BODY" in forwarded, bool(expected))

    def test_inline_mentions_name_the_session_by_the_original_message(self):
        message = "Review with $demo."
        self.app.prompt(self.session, message).close()
        self.app.idle(self.session)
        with self.app.api(f"/sessions/{self.session}?tail=0") as response:
            session = json.load(response)
        self.assertEqual(session["name"], message)
        wait_until(lambda: self.provider.title_requests, 5, "no title request arrived")
        self.assertEqual(
            title_input(self.provider.title_requests[0]["request"])["message"], message
        )

    def test_a_slash_activation_names_the_session_by_its_command(self):
        self.activate("how other daemons stream zstd")
        with self.app.api(f"/sessions/{self.session}?tail=0") as response:
            session = json.load(response)
        self.assertEqual(session["name"], "/demo how other daemons stream zstd")
        wait_until(lambda: self.provider.title_requests, 5, "no title request arrived")
        self.assertEqual(
            title_input(self.provider.title_requests[0]["request"])["message"],
            "/demo how other daemons stream zstd",
        )
