"""Extension catalog, commands, live reload, and compaction through a real daemon.

The work note, compaction, prompt pin, and kernel-binding cases moved to the
in-process turn harness: apps/albedo/test/albedo/session/work_note_test,
compaction_turn_test, prompt_pin_test, and model_loop/binding_call_test.
"""

import json
import sqlite3
import threading
import time
import unittest
import urllib.error
import urllib.parse
from pathlib import Path
from typing import Any

from harness import (
    Albedo,
    Provider,
    Reply,
    cell_output,
    conversation,
    exclusive,
    latest_user,
    operation_id,
    python,
    system_prompt,
    text,
)

SKILL = (
    "---\nname: demo\ndescription: catalog-only fixture description\n---\n"
    "BODY_MUST_NOT_AUTOLOAD\n"
)


def scripted(request: dict[str, Any]) -> Reply:
    messages = request["input"]
    prompt = next(
        (
            str(item.get("content", ""))
            for item in reversed(messages)
            if item.get("role") == "user"
        ),
        "",
    )
    if "<newly-evicted-history>" in prompt:
        return text("older conversation summary")
    if messages[-1].get("type") == "function_call_output":
        return text("done")
    if "model probe via python" in prompt:
        return python(
            "selection = await commands.model()\n"
            "assert selection['model'] == 'fixture', selection\n"
            "try:\n"
            "    await commands.model('unreachable-model')\n"
            "    assert False, 'switch must refuse from the model'\n"
            "except CommandsError:\n"
            "    pass\n"
            "print('MODEL_COMMAND_OK')"
        )
    if "activate demo via python" in prompt:
        return python(
            "activation = await commands.demo('python argument')\n"
            "assert 'BODY_MUST_NOT_AUTOLOAD' in activation['instructions']\n"
            "assert activation['arguments'] == 'python argument'\n"
            "print('SKILL_PYTHON_ACTIVATION_OK')"
        )
    if "hot probe before reload" in prompt:
        return python(
            "names = [c['name'] for c in await commands.catalog()]\n"
            "assert '/late' not in names, names\n"
            "hot_marker = 'kernel-kept-running'\nprint('BEFORE_RELOAD_OK')"
        )
    if "discord status probe" in prompt:
        return python(
            "try:\n"
            "    await discord.status()\n"
            "except DiscordError as error:\n"
            "    assert error.code == 'not_found', error\n"
            "    print('DISCORD_NO_BOT_OK')\n"
            "else:\n"
            "    raise AssertionError('discord.status() must refuse with no bot')\n"
        )
    if "discord binding absence probe" in prompt:
        return python(
            "assert 'discord' not in globals(), 'discord binding survived disable'\n"
            "print('DISCORD_BINDING_ABSENT_OK')"
        )
    if "hold a cell across a crash" in prompt:
        return python(
            "import asyncio\nfrom pathlib import Path\n"
            "Path('held-cell-started').write_text('')\n"
            "await asyncio.sleep(30)"
        )
    if "lcm tool probe" in prompt:
        return python("print(json.dumps(await lcm.grep('first turn')))")
    if "fold list probe" in prompt:
        return python("print(json.dumps(await lcm.list()))")
    return text("older conversation summary")


def assert_result_follows_call(
    test: unittest.TestCase, request: dict[str, Any]
) -> None:
    """The call's result comes right after it, and the capability note saved
    while the call ran comes after that."""
    items = request["input"]
    (call,) = [i for i, item in enumerate(items) if item.get("type") == "function_call"]
    following = items[call + 1]
    test.assertEqual(
        (following.get("type"), following.get("call_id")),
        ("function_call_output", items[call]["call_id"]),
    )
    (note,) = [
        i
        for i, item in enumerate(items)
        if "capabilities changed" in str(item.get("content", ""))
    ]
    test.assertGreater(note, call + 1)


class ExtensionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.provider = Provider(scripted)
        self.addCleanup(self.provider.close)
        self.app = Albedo(
            self.provider,
            protocol="responses",
            providers={
                f"fixture-{self.provider.route}": {
                    "extension": "openai",
                    "baseUrl": self.provider.url,
                    "apiKey": "fixture-key",
                    "model": "fixture",
                    "protocol": "responses",
                }
            },
        )
        self.app.__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.skill = self.app.workspace / ".albedo/skills/demo/SKILL.md"
        self.skill.parent.mkdir(parents=True)
        self.skill.write_text(SKILL)
        self.sid = self.app.session()

    def get(self, path: str) -> dict[str, Any]:
        with self.app.api(path) as response:
            return json.load(response)

    def post(self, path: str, body: dict[str, Any]) -> dict[str, Any]:
        with self.app.api(path, body) as response:
            return json.load(response)

    def catalog(self) -> dict[str, Any]:
        return self.get(f"/sessions/{self.sid}/catalog")

    def commands(self) -> list[dict[str, Any]]:
        return self.catalog()["loaded"]["commands"]

    def reload(self) -> dict[str, Any]:
        return self.post(f"/sessions/{self.sid}/reload", {"target": "session"})

    def compact(self, strategy: str | None = None) -> dict[str, Any]:
        return self.app.compact(
            self.sid,
            {"strategy": strategy} if strategy else {},
        )

    def change(
        self, fields: dict[str, Any], session: str | None = None
    ) -> dict[str, Any]:
        route = f"/sessions/{session or self.sid}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        with self.app.api(
            route, fields, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response)

    def snapshot(self) -> dict[str, Any]:
        return self.get(f"/sessions/{self.sid}?tail=0")

    def extensions(self) -> dict[str, Any]:
        return self.snapshot()["selection"]["effective"]["extensions"]

    def activate(
        self, name: str, *, arguments: str = "", client_id: str | None = None
    ) -> dict[str, Any]:
        catalog = self.get(f"/sessions/{self.sid}/catalog?kind=skills")["discovery"]
        candidate = next(
            row
            for row in catalog["candidates"]
            if row["kind"] == "skill"
            and row["preference_key"] == name.removeprefix("/")
        )
        body = {
            "kind": "skill",
            "candidate_id": candidate["id"],
            "catalog_revision": catalog["revision"],
            "arguments": arguments,
        }
        if client_id is not None:
            body["client_id"] = client_id
        with self.app.api(
            f"/sessions/{self.sid}/inputs/{operation_id()}", body, method="PUT"
        ) as response:
            return json.load(response)

    def turn(
        self, prompt: str, session: str | None = None, *, expected: int = 1
    ) -> list[dict[str, Any]]:
        sid = session or self.sid
        before = len(self.provider.requests)
        self.app.prompt(sid, prompt).close()
        self.app.idle(sid)
        self.assertEqual(len(self.provider.requests) - before, expected)
        return [entry["request"] for entry in self.provider.requests[before:]]

    def restart(self) -> None:
        self.app.restart()

    def output(self, request: dict[str, Any]) -> str:
        return next(
            item["output"]
            for item in reversed(request["input"])
            if item.get("type") == "function_call_output"
        )

    def test_workspace_system_files_replace_base_and_append_before_project_instructions(
        self,
    ) -> None:
        (self.app.workspace / "SYSTEM.md").write_text("CUSTOM_BASE_ONLY")
        (self.app.workspace / "APPEND_SYSTEM.md").write_text("CUSTOM_APPEND_ONLY")
        (self.app.workspace / "AGENTS.md").write_text("PROJECT_CONVENTION_ONLY")
        (self.app.workspace / ".agents").mkdir()
        (self.app.workspace / ".agents/big.md").write_text("X" * (1024 * 1024 + 1))
        before = self.app.stream_page(self.sid)
        (request,) = self.turn("inspect system files")
        # A skipped instruction file reaches the session as a warning note.
        warnings = [
            event["data"]["text"]
            for event in self.app.stream_page(self.sid, before)["events"]
            if event["type"] == "note" and "big.md" in event["data"]["text"]
        ]
        self.assertEqual(len(warnings), 1, warnings)
        prompt = system_prompt(request)
        self.assertTrue(prompt.startswith("CUSTOM_BASE_ONLY\n"))
        self.assertNotIn("You are a coding agent operating inside albedo", prompt)
        self.assertLess(
            prompt.index("<extension-context name="),
            prompt.index("CUSTOM_APPEND_ONLY"),
        )
        self.assertLess(
            prompt.index('name="commands"'), prompt.index("CUSTOM_APPEND_ONLY")
        )
        self.assertLess(
            prompt.index("CUSTOM_APPEND_ONLY"), prompt.index("PROJECT_CONVENTION_ONLY")
        )
        self.assertNotIn("CUSTOM_APPEND_ONLY", json.dumps(conversation(request)))
        (self.app.workspace / "SYSTEM.md").write_text("NEW_BASE_ONLY")
        (self.app.workspace / "APPEND_SYSTEM.md").write_text("NEW_APPEND_ONLY")
        self.reload()
        (pinned,) = self.turn("after system file reload")
        self.assertEqual(system_prompt(pinned), prompt)
        self.assertIn("NEW_BASE_ONLY", json.dumps(conversation(pinned)))
        self.assertIn("NEW_APPEND_ONLY", json.dumps(conversation(pinned)))
        self.compact()
        (current,) = self.turn("after prompt compaction")
        self.assertTrue(system_prompt(current).startswith("NEW_BASE_ONLY\n"))
        self.assertIn("NEW_APPEND_ONLY", system_prompt(current))
        self.assertNotIn("CUSTOM_APPEND_ONLY", system_prompt(current))

    def test_catalog_is_lazy_and_activation_submits_one_turn(self) -> None:
        initial = self.catalog()
        self.assertFalse(self.provider.requests)
        self.assertIsNone(self.get(f"/sessions/{self.sid}/context")["snapshot_id"])
        (request,) = self.turn("first turn")
        context = system_prompt(request)
        # With no SYSTEM.md the base prompt is albedo's own.
        self.assertTrue(
            context.startswith("You are a coding agent operating inside albedo")
        )
        self.assertIn("catalog-only fixture description", context)
        self.assertIn(str(self.skill.resolve()), context)
        self.assertNotIn("BODY_MUST_NOT_AUTOLOAD", json.dumps(request))
        skills = next(
            row
            for row in initial["discovery"]["candidates"]
            if row["kind"] == "extension" and row["preference_key"] == "skills"
        )
        self.assertEqual(skills["dependencies"], ["commands"])
        self.assertEqual(skills["extension"]["tools"], [])
        catalog = self.commands()
        demo = next(row for row in catalog if row["slash_name"] == "/demo")
        self.assertEqual(demo["delivery"], "input")
        self.assertTrue({"human", "model"} <= set(demo["caller_permissions"]))
        before = len(self.provider.requests)
        receipt = self.activate(
            "/demo", arguments="one  two", client_id="fixture-client"
        )
        self.assertEqual(
            (receipt["admission"], receipt["client_id"]), ("accepted", "fixture-client")
        )
        self.app.idle(self.sid)
        self.assertEqual(len(self.provider.requests), before + 1)
        activation = json.dumps(conversation(self.provider.requests[-1]["request"]))
        for marker in ("BODY_MUST_NOT_AUTOLOAD", "one  two", str(self.skill.resolve())):
            self.assertIn(marker, activation)
        self.assertEqual(self.commands(), catalog)
        self.skill.write_text(
            SKILL.replace("catalog-only fixture description", "changed on disk")
        )
        self.assertEqual(self.commands(), catalog)
        self.skill.write_text(SKILL)
        before = len(self.provider.requests)
        self.activate("/demo", arguments="slash argument")
        self.app.idle(self.sid)
        self.assertEqual(len(self.provider.requests), before + 1)
        user = latest_user(self.provider.requests[-1]["request"])
        activation = json.loads(user.split("\n", 1)[1])
        self.assertEqual(
            (activation["name"], activation["arguments"], activation["source"]),
            ("demo", "slash argument", str(self.skill.resolve())),
        )
        self.assertIn("BODY_MUST_NOT_AUTOLOAD", activation["instructions"])

    def test_discord_binding_is_discoverable_and_follows_reloads(self) -> None:
        # Native discovery is lazy: before any turn or prepared kernel it
        # already reports Discord's Python module. A managed declaration
        # would only expose that module after preparation, so this fails
        # while Discord is declared that way.
        catalog = self.get(f"/sessions/{self.sid}/catalog?kind=extensions&limit=200")
        discord = next(
            row
            for row in catalog["discovery"]["candidates"]
            if row["kind"] == "extension" and row["preference_key"] == "discord"
        )
        self.assertIn("discord", discord["extension"]["python_modules"])
        self.assertFalse(self.provider.requests)
        self.assertIsNone(catalog["loaded"]["revision"])
        self.assertEqual(self.snapshot()["kernel"]["state"], "none")
        self.assertFalse(self.extensions()["discord"])

        # Saving the choice is desired state only; nothing is loaded yet.
        self.change({"selection": {"extensions": {"discord": True}}})
        self.assertTrue(self.extensions()["discord"])
        pending = self.snapshot()["composition"]
        self.assertFalse(pending["availability"]["discord"], pending)
        self.assertIsNone(pending["loaded_revision"], pending)

        self.assertEqual(self.reload()["session"]["state"], "applied")
        applied = self.snapshot()["composition"]
        self.assertTrue(applied["availability"]["discord"], applied)

        # No bot is configured for this session, so the routed call refuses
        # through the binding as DiscordError with the no-bot error code.
        requests = self.turn("discord status probe", expected=2)
        self.assertIn("DISCORD_NO_BOT_OK", self.output(requests[-1]))

        # Disabling is likewise saved first and applied only by the reload.
        self.change({"selection": {"extensions": {"discord": False}}})
        self.assertFalse(self.extensions()["discord"])
        self.assertTrue(self.snapshot()["composition"]["availability"]["discord"])
        self.assertEqual(self.reload()["session"]["state"], "applied")
        self.assertFalse(self.snapshot()["composition"]["availability"]["discord"])

        requests = self.turn("discord binding absence probe", expected=2)
        self.assertIn("DISCORD_BINDING_ABSENT_OK", self.output(requests[-1]))

    # exclusive: writes models.json and /model saves global defaults
    # exclusive: model catalog seeded on disk
    @exclusive
    def test_python_activation_and_user_only_model_switch(self) -> None:
        (self.app.home / "models.json").write_text("{}")
        requests = self.turn("activate demo via python", expected=2)
        self.assertIn("SKILL_PYTHON_ACTIVATION_OK", self.output(requests[-1]))
        session = self.app.session()
        requests = self.turn("model probe via python", session, expected=2)
        self.assertIn("MODEL_COMMAND_OK", self.output(requests[-1]))
        selected = self.change({"model": "switched-model"}, session)["resource"][
            "value"
        ]
        self.assertEqual(
            (selected["model"], selected["provider_profile"]),
            ("switched-model", self.app.profile),
        )
        selected = self.change({"model": "o3-mini"}, session)["resource"]["value"]
        self.assertEqual(
            (selected["model"], selected["effort"]), ("o3-mini", "inherit")
        )
        with self.assertRaises(urllib.error.HTTPError):
            self.change({"effort": "bogus"}, session)
        selected = self.change({"effort": "high"}, session)["resource"]["value"]
        self.assertEqual(selected["effort"], "high")
        self.assertEqual(
            self.change({"model": "o3-mini", "effort": "low"}, session)["resource"][
                "value"
            ]["effort"],
            "low",
        )
        for fields in (
            {"model": "o3-mini", "effort": "max"},
            {"model": "switched-model", "effort": "low"},
        ):
            with self.assertRaises(urllib.error.HTTPError):
                self.change(fields, session)
        self.assertEqual(self.get(f"/sessions/{session}")["model"], "o3-mini")

    def test_builtin_skill_is_listed_and_yields_to_a_workspace_skill_of_the_same_name(
        self,
    ) -> None:
        def description() -> str:
            return next(
                c["description"]
                for c in self.commands()
                if c["slash_name"] == "/customize-albedo"
            )

        self.reload()
        # One page holds 50 rows and the extensions come first; ask for skills.
        catalog_route = f"/sessions/{self.sid}/catalog?kind=skills"
        builtin = next(
            row
            for row in self.get(catalog_route)["discovery"]["candidates"]
            if row["preference_key"] == "customize-albedo"
        )
        self.assertTrue(builtin["valid"])
        self.assertTrue(builtin["eligible"])
        self.assertEqual(description(), builtin["description"])
        override = self.app.workspace / ".agents/skills/customize-albedo/SKILL.md"
        override.parent.mkdir(parents=True)
        override.write_text(
            "---\nname: customize-albedo\ndescription: workspace override\n---\nmine\n"
        )
        self.reload()
        self.assertEqual(description(), "workspace override")
        candidates = [
            row
            for row in self.get(catalog_route)["discovery"]["candidates"]
            if row["preference_key"] == "customize-albedo"
        ]
        selected = next(row for row in candidates if row["source"] == str(override))
        shipped = next(row for row in candidates if row["id"] == builtin["id"])
        self.assertTrue(selected["eligible"])
        self.assertTrue(shipped["valid"])
        self.assertFalse(shipped["eligible"])
        self.assertEqual(shipped["shadowed_by"], selected["id"])
        (request,) = self.turn("after override")
        self.assertNotIn("duplicate skill", json.dumps(conversation(request)))

    # exclusive: crashes and restarts the daemon
    @exclusive
    def test_a_capability_note_saved_during_a_call_follows_its_result(self) -> None:
        self.app.prompt(self.sid, "hold a cell across a crash").close()
        started = self.app.workspace / "held-cell-started"
        deadline = time.monotonic() + 15
        while not started.exists():
            self.assertLess(time.monotonic(), deadline, "the held cell never started")
            time.sleep(0.05)
        self.skill.write_text(
            SKILL.replace("catalog-only fixture description", "edited during a call")
        )
        before = len(self.provider.requests)
        # The reattached kernel brings the edited prompt, whose note is saved
        # before the resumed turn records the interrupted call's result.
        self.app.restart(crash=True)
        self.app.idle(self.sid)
        assert_result_follows_call(self, self.provider.requests[before]["request"])
        self.restart()
        (request,) = self.turn("after a clean restart")
        assert_result_follows_call(self, request)

        def follows_call(db: sqlite3.Connection) -> list[int]:
            (call,) = db.execute(
                "SELECT seq FROM transcript_calls WHERE session=?", (self.sid,)
            ).fetchone()
            return [
                seq
                for (seq,) in db.execute(
                    (
                        "SELECT seq FROM transcript WHERE session=? AND seq>? ORDER BY "
                        "seq LIMIT 2"
                    ),
                    (self.sid, call),
                )
            ]

        # A transcript saved before this fix keeps the note between them.
        def unsettle(app: Albedo) -> None:
            columns = (
                "payload,timestamp,provider,thought_ms,row_class,turn_id,calls_indexed,"
                "summary_indexed"
            )
            with sqlite3.connect(app.home / "albedo.sqlite") as db:
                result, note = follows_call(db)
                saved = {
                    seq: db.execute(
                        f"SELECT {columns} FROM transcript WHERE seq=?", (seq,)
                    ).fetchone()
                    for seq in (result, note)
                }
                assignments = ",".join(f"{c}=?" for c in columns.split(","))
                for seq, other in ((result, note), (note, result)):
                    db.execute(
                        f"UPDATE transcript SET {assignments} WHERE seq=?",
                        (*saved[other], seq),
                    )

        self.app.restart(prepare=unsettle)
        (request,) = self.turn("after an unsettled restart")
        assert_result_follows_call(self, request)
        with sqlite3.connect(self.app.home / "albedo.sqlite") as db:
            classes = [
                db.execute(
                    "SELECT row_class FROM transcript WHERE seq=?", (seq,)
                ).fetchone()[0]
                for seq in follows_call(db)
            ]
        self.assertEqual(classes, ["other", "user"])

    @exclusive
    def test_failed_snapshot_retains_kernel_and_saved_choice_for_retry(self) -> None:
        self.turn("hot probe before reload", expected=2)
        before = self.snapshot()["kernel"]["instance_id"]
        with sqlite3.connect(self.app.home / "albedo.sqlite") as db:
            (run_dir,) = db.execute(
                "SELECT run_dir FROM kernel_links WHERE session=?", (self.sid,)
            ).fetchone()
        blocked = Path(run_dir) / "namespace.state" / "taken"
        blocked.mkdir(parents=True)
        self.change({"selection": {"extensions": {"skills": False}}})
        refused = self.reload()["session"]
        self.assertEqual(refused["state"], "failed", refused)
        self.assertFalse(self.extensions()["skills"], "the desired choice stays saved")
        self.assertEqual(self.snapshot()["kernel"]["instance_id"], before)
        self.assertIsNotNone(refused["loaded_revision"])
        blocked.rmdir()
        blocked.parent.rmdir()
        applied = self.reload()["session"]
        self.assertEqual(applied["state"], "applied", applied)
        self.assertNotEqual(self.snapshot()["kernel"]["instance_id"], before)
        self.assertNotIn("/demo", [entry["slash_name"] for entry in self.commands()])

    # exclusive: writes global defaults and restarts the daemon
    @exclusive
    def test_python_is_in_every_session_whatever_a_saved_selection_says(self) -> None:
        """python was a deselectable extension. Choices an earlier release saved
        for it, omitting it or listing it, still give the session the python
        tool and a kernel. selection_test checks that a new global default
        for it is accepted and changes nothing."""
        omits, lists = self.sid, self.app.session()

        def saved(app: Albedo) -> None:
            path = app.home / "extensions.json"
            settings = json.loads(path.read_text())
            settings.setdefault("enabled", {})["python"] = False
            path.write_text(json.dumps(settings))
            with sqlite3.connect(app.home / "albedo.sqlite") as db:
                db.executemany(
                    (
                        "INSERT INTO session_extensions(session,name,enabled) "
                        "VALUES(?,?,?)"
                    ),
                    [(omits, "python", 0), (lists, "python", 1)],
                )

        self.app.restart(prepare=saved)

        def runs_python(session: str) -> None:
            first, second = self.turn("hot probe before reload", session, expected=2)
            self.assertEqual([tool["name"] for tool in first["tools"]], ["python"])
            self.assertIn("BEFORE_RELOAD_OK", self.output(second))
            snapshot = self.get(f"/sessions/{session}?tail=0")
            self.assertNotIn("python", snapshot["selection"]["effective"]["extensions"])
            self.assertNotEqual(snapshot["kernel"]["state"], "none")
            commands = self.get(f"/sessions/{session}/catalog")["loaded"]["commands"]
            self.assertIn(
                "python:/kernel:kernelAction", [row["id"] for row in commands]
            )

        for session in (omits, lists):
            runs_python(session)
        candidates = self.get(f"/sessions/{omits}/catalog")["discovery"]["candidates"]
        self.assertNotIn(
            "python", [row["id"] for row in candidates if row["kind"] == "extension"]
        )
        # A client of an earlier release may still send a session choice for
        # it, which is accepted and recorded nowhere.
        for enabled in (False, True):
            self.change({"selection": {"extensions": {"python": enabled}}}, lists)
        snapshot = self.get(f"/sessions/{lists}?tail=0")
        self.assertNotIn("python", snapshot["selection"]["effective"]["extensions"])

    # exclusive: restarts the daemon
    @exclusive
    def test_live_toggles_guard_dependencies_busy_turns_and_persist(self) -> None:
        self.turn("first turn")
        installed = self.extensions()
        with self.assertRaises(urllib.error.HTTPError):
            self.change({"selection": {"extensions": {"not-installed": False}}})
        self.assertEqual(self.extensions(), installed)
        self.change({"selection": {"extensions": {"skills": False}}})
        self.reload()
        disabled = self.extensions()
        self.assertFalse(disabled["skills"])
        with self.assertRaises(urllib.error.HTTPError):
            self.activate("/demo", arguments="must not run")
        pid = self.app.connection["pid"]
        (request,) = self.turn("extension disabled")
        self.assertIn("Context removed: skills", json.dumps(conversation(request)))
        self.assertEqual(
            json.loads((self.app.home / "daemon.json").read_text())["pid"], pid
        )
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        def held(_request: dict[str, Any]) -> Reply:
            entered.set()
            release.wait(30)
            return text("done")

        self.provider.script = held
        self.app.prompt(self.sid, "hold this turn").close()
        self.assertTrue(entered.wait(10))
        for fields in (
            {"selection": {"extensions": {"skills": True}}},
            {"model": "mid-run"},
        ):
            with self.assertRaises(urllib.error.HTTPError) as caught:
                self.change(fields)
            self.assertEqual(caught.exception.code, 409)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.compact()
        self.assertEqual(caught.exception.code, 409)
        self.assertEqual(self.extensions(), disabled)
        release.set()
        self.app.idle(self.sid)
        self.provider.script = scripted
        self.restart()
        self.assertFalse(self.extensions()["skills"])
        self.skill.write_text(
            SKILL.replace(
                "catalog-only fixture description", "refreshed catalog description"
            )
        )
        self.change({"selection": {"extensions": {"skills": True}}})
        self.reload()
        refreshed = next(
            command for command in self.commands() if command["slash_name"] == "/demo"
        )
        self.assertEqual(refreshed["description"], "refreshed catalog description")
        (request,) = self.turn("extension reloaded")
        self.assertNotIn("BODY_MUST_NOT_AUTOLOAD", system_prompt(request))

    # exclusive: restarts the daemon
    @exclusive
    def test_compaction_strategies_preserve_lcm_folds_across_switch_and_restart(
        self,
    ) -> None:
        for prompt in ("first turn", "second turn", "third turn", "fourth turn"):
            self.turn(prompt)
        refused = self.compact("skills")
        self.assertEqual(refused["state"], "failed")
        self.assertFalse(refused["selection_applied"])
        self.assertIsNotNone(refused["failure"])
        self.assertFalse(self.extensions()["coding-lcm"])
        result = self.compact("coding-lcm")
        self.assertEqual(
            (result["effective_strategy"], result["state"]), ("coding-lcm", "compacted")
        )
        self.assertTrue(result["selection_applied"])
        self.assertIsNone(result["failure"])
        self.assertEqual(result["observation"]["strategy"], "coding-lcm")
        self.assertTrue(self.extensions()["coding-lcm"])
        self.assertFalse(self.extensions()["rolling"])
        self.change({"selection": {"extensions": {"coding-lcm": False}}})
        configured = self.get(f"/sessions/{self.sid}/configuration")
        self.assertFalse(configured["selection"]["extensions"]["coding-lcm"])
        refused_reload = self.reload()
        self.assertEqual(refused_reload["session"]["state"], "failed")
        self.assertIsNotNone(refused_reload["session"]["failure"])
        (request,) = self.turn("lcm preflight")
        self.assertIn("await lcm.grep(", system_prompt(request))
        requests = self.turn("lcm tool probe", expected=2)
        self.assertIn("LCM summary node #", json.dumps(conversation(requests[0])))
        self.assertIn("source_count", self.output(requests[-1]))
        self.assertIn("first turn", self.output(requests[-1]))
        self.change({"selection": {"extensions": {"coding-lcm": True}}})
        self.assertEqual(self.reload()["session"]["state"], "applied")
        configuration_url = f"/sessions/{self.sid}/configuration"
        before_conflict = self.get(configuration_url)
        with self.assertRaises(urllib.error.HTTPError) as conflict:
            self.change(
                {"selection": {"extensions": {"coding-lcm": True, "rolling": True}}}
            )
        self.assertEqual(conflict.exception.code, 400)
        self.assertEqual(json.load(conflict.exception)["code"], "selection_conflict")
        self.assertEqual(self.get(configuration_url), before_conflict)
        self.change({"selection": {"extensions": {"rolling": True}}})
        self.assertEqual(self.reload()["session"]["state"], "applied")
        self.assertTrue(self.extensions()["rolling"])
        self.assertFalse(self.extensions()["coding-lcm"])
        (request,) = self.turn("folded under rolling")
        self.assertIn("LCM summary node #", json.dumps(conversation(request)))
        requests = self.turn("fold list probe", expected=2)
        listed = json.loads(cell_output(self.output(requests[-1])))
        self.assertGreater(listed["total"], 0)
        self.assertEqual(
            self.get(f"/sessions/{self.sid}/context")["compaction"]["strategy"],
            "rolling",
        )
        self.restart()
        self.assertTrue(self.extensions()["rolling"])
        self.assertFalse(self.extensions()["coding-lcm"])
        (request,) = self.turn("folded after restart")
        self.assertIn("LCM summary node #", json.dumps(conversation(request)))

    def test_rest_extension_edits_compare_the_displayed_resource_at_commit(
        self,
    ) -> None:
        """Concurrent clients cannot overwrite a newer edit or delete its row."""
        cases = [
            (
                "/extensions/work/items?"
                + urllib.parse.urlencode({"workspace": str(self.app.workspace)}),
                {"title": "original"},
                "title",
                "😀" * 1025,
            ),
            (
                "/extensions/paperclips/items",
                {"message": "original"},
                "reply",
                "😀" * 4097,
            ),
            (
                "/extensions/schedule/jobs",
                {
                    "session_id": self.sid,
                    "kind": "once",
                    "prompt": "original",
                    "delay_seconds": 86400,
                },
                "prompt",
                "😀" * 1025,
            ),
        ]
        before = len(self.provider.requests)
        not_requested = {"state": "not_requested", "code": None, "detail": None}
        for collection, creation, field, oversize in cases:
            with self.subTest(collection=collection):
                body = self.post(collection, creation)
                created = body["resource"]
                route = created["url"]
                try:
                    self.assertEqual(body["notification"], not_requested)
                    listing = (
                        f"{collection}?session_id={self.sid}"
                        if "session_id" in creation
                        else collection
                    )
                    self.assertIn(created, self.get(listing)["items"])
                    with self.app.api(route) as response:
                        original = json.load(response)
                        observed = response.headers["ETag"]
                    self.assertEqual(observed, created["etag"])
                    self.assertEqual(original, created["value"])
                    for patch, status in (({field: "unguarded"}, 428),):
                        with self.assertRaises(urllib.error.HTTPError) as error:
                            self.app.api(route, patch, method="PATCH")
                        self.assertEqual(error.exception.code, status)
                    for patch in (
                        {"revision": "invented"},
                        {field: None},
                        {field: oversize},
                    ):
                        with self.assertRaises(urllib.error.HTTPError) as error:
                            self.app.api(
                                route,
                                patch,
                                method="PATCH",
                                headers={"If-Match": observed},
                            )
                        self.assertIn(error.exception.code, (400, 413))
                    self.assertEqual(self.get(route), original)

                    barrier = threading.Barrier(3)
                    outcomes: list[tuple[int, dict[str, Any]]] = []

                    def edit(
                        value: str,
                        barrier: threading.Barrier = barrier,
                        route: str = route,
                        field: str = field,
                        observed: str = observed,
                        outcomes: list[tuple[int, dict[str, Any]]] = outcomes,
                    ) -> None:
                        barrier.wait()
                        try:
                            with self.app.api(
                                route,
                                {field: value},
                                method="PATCH",
                                headers={"If-Match": observed},
                            ) as response:
                                outcomes.append((response.status, json.load(response)))
                        except urllib.error.HTTPError as error:
                            outcomes.append((error.code, json.load(error)))

                    threads = [
                        threading.Thread(target=edit, args=(value,))
                        for value in ("first", "second")
                    ]
                    for thread in threads:
                        thread.start()
                    barrier.wait()
                    for thread in threads:
                        thread.join(timeout=10)
                        self.assertFalse(thread.is_alive())
                    self.assertEqual(
                        sorted(status for status, _ in outcomes), [200, 412]
                    )
                    winner = next(
                        body["resource"] for status, body in outcomes if status == 200
                    )
                    self.assertEqual(self.get(route), winner["value"])
                    with self.assertRaises(urllib.error.HTTPError) as error:
                        self.app.api(
                            route, method="DELETE", headers={"If-Match": observed}
                        )
                    self.assertEqual(error.exception.code, 412)
                    self.assertEqual(self.get(route), winner["value"])
                finally:
                    with self.app.api(route) as response:
                        json.load(response)
                        current = response.headers["ETag"]
                    with self.app.api(
                        route, method="DELETE", headers={"If-Match": current}
                    ) as response:
                        deleted = json.load(response)
                    self.assertEqual(
                        (deleted["id"], deleted["notification"]),
                        (created["value"]["id"], not_requested),
                    )
        self.assertEqual(len(self.provider.requests), before)

    def test_links_validator_does_not_reappear_after_link_and_unlink(self) -> None:
        """An old singleton observation stays stale after membership returns."""
        other = self.app.root / "linked-rest-peer"
        other.mkdir()
        own = str(self.app.workspace)
        route = "/extensions/links/groups?" + urllib.parse.urlencode(
            {"workspace": own, "view": "configuration"}
        )
        peer = "/extensions/links/groups?" + urllib.parse.urlencode(
            {"workspace": str(other), "view": "configuration"}
        )
        with self.app.api(route) as response:
            before = json.load(response)
            old = response.headers["ETag"]
        with self.app.api(peer) as response:
            json.load(response)
            peer_etag = response.headers["ETag"]
        with self.app.api(
            route,
            {"other_workspace": str(other), "other_etag": peer_etag},
            headers={"If-Match": old},
        ) as response:
            merged = json.load(response)["resource"]
        self.assertEqual(set(merged["value"]["members"]), {own, str(other)})
        unlink = route + "&" + urllib.parse.urlencode({"member": str(other)})
        with self.app.api(
            unlink, method="DELETE", headers={"If-Match": merged["etag"]}
        ) as response:
            unlinked = json.load(response)["resource"]
        self.assertEqual(unlinked["value"]["members"], before["members"])
        self.assertNotEqual(unlinked["etag"], old)
        with self.app.api(peer) as response:
            json.load(response)
            peer_etag = response.headers["ETag"]
        with self.assertRaises(urllib.error.HTTPError) as error:
            self.app.api(
                route,
                {"other_workspace": str(other), "other_etag": peer_etag},
                headers={"If-Match": old},
            )
        self.assertEqual(error.exception.code, 412)
        self.assertEqual(self.get(route)["members"], before["members"])
