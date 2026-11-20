"""Conditional settings saves, independent writers, and prepared-context recovery."""

from concurrent.futures import ThreadPoolExecutor
import errno
import json
import os
from pathlib import Path
import sys
import threading
import time
import unittest
import urllib.error

from harness import Albedo, Provider, exclusive, operation_id, text

SERVER = Path(__file__).with_name("fake_mcp_server.py")


class SettingsTest(unittest.TestCase):
    def setUp(self):
        self.provider = Provider(lambda _request: text("ok"))
        self.addCleanup(self.provider.close)
        self.app = Albedo(self.provider).__enter__()
        self.addCleanup(self.app.__exit__, None, None, None)
        self.session = self.app.session()

    @exclusive
    def test_global_extension_inventory_never_prepares_or_reconfigures_sessions(self):
        before = self.read(f"/sessions/{self.session}")
        inventory = self.read("/server?include=extensions")["extension_inventory"]
        skills = next(item for item in inventory if item["id"] == "skills")
        self.assertTrue(skills["enabled"])
        self.assertNotIn("extension_inventory", self.read("/server"))
        self.patch("extensions", {"defaults": {"skills": False}})
        inventory = self.read("/server?include=extensions")["extension_inventory"]
        self.assertFalse(
            next(item for item in inventory if item["id"] == "skills")["enabled"]
        )
        after = self.read(f"/sessions/{self.session}")
        self.assertEqual(
            before["configuration_resource"], after["configuration_resource"]
        )
        self.assertEqual(before["kernel"], after["kernel"])

    def read(self, path):
        with self.app.api(path) as response:
            return json.load(response)

    def group(self, group):
        return self.read("/settings/" + group)

    def patch(self, group, fields, *, etag=None):
        route = "/settings/" + group
        if etag is None:
            with self.app.api(route) as response:
                json.load(response)
                etag = response.headers["ETag"]
        with self.app.api(
            route, fields, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response)

    def change(self, fields, session=None):
        route = f"/sessions/{session or self.session}/configuration"
        with self.app.api(route) as response:
            json.load(response)
            etag = response.headers["ETag"]
        with self.app.api(
            route, fields, method="PATCH", headers={"If-Match": etag}
        ) as response:
            return json.load(response)

    def profile(self, **fields):
        return {
            "extension": "openai",
            "endpoint": self.provider.url,
            "model": "fixture-model",
            "protocol": "responses",
            **fields,
        }

    def discovery(self, session=None, kind=None):
        # One section is one page here; the whole discovery is longer than one.
        query = f"?kind={kind}" if kind else ""
        return self.read(f"/sessions/{session or self.session}/catalog{query}")[
            "discovery"
        ]

    def commands(self):
        return self.read(f"/sessions/{self.session}/catalog")["loaded"]["commands"]

    def choice(self, name, *, kind="instructions", enabled=False, global_default=False):
        catalog = self.discovery(kind=kind)
        row = next(
            row for row in catalog["candidates"] if row["preference_key"] == name
        )
        if global_default:
            return self.patch(
                "capabilities",
                {
                    "catalog_session_id": self.session,
                    "catalog_revision": catalog["revision"],
                    "choices": {row["id"]: enabled},
                },
            )
        return self.change(
            {
                "catalog_revision": catalog["revision"],
                "selection": {kind: {row["id"]: enabled}},
            }
        )

    def reload(self, *, session=None):
        with self.app.api(
            f"/sessions/{session or self.session}/reload", {"target": "session"}
        ) as response:
            return json.load(response)

    def turn(self, prompt="inspect settings", *, session=None):
        self.app.prompt(session or self.session, prompt).close()
        self.app.idle(session or self.session)
        return json.dumps(self.provider.requests[-1]["request"])

    def write_skill(self, name, description):
        path = self.app.workspace / ".albedo" / "skills" / name / "SKILL.md"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"---\nname: {name}\ndescription: {description}\n---\nbody\n")
        return path

    # exclusive: global group revisions are independent, session visits are idempotent
    @exclusive
    def test_concurrent_visits_and_preferences_keep_every_receipt(self):
        ids = [self.session, self.app.session()]
        with ThreadPoolExecutor(max_workers=4) as pool:
            list(
                pool.map(
                    lambda sid: self.change({"preferences": {"pinned": True}}, sid), ids
                )
            )
            visits = [operation_id() for _ in range(12)]

            def visit(identity):
                with self.app.api(
                    f"/sessions/{ids[0]}/visits/{identity}", {}, method="PUT"
                ) as response:
                    return json.load(response)

            receipts = list(pool.map(visit, visits))
        # After other visits, a lost acknowledgement returns its original count.
        first = next(receipt for receipt in receipts if receipt["opens"] == 1)
        self.assertEqual(visit(first["visit_id"]), first)
        self.assertEqual(self.read(f"/sessions/{ids[0]}")["preferences"]["opens"], 12)
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.app.api(
                f"/sessions/{ids[1]}/visits/{first['visit_id']}", {}, method="PUT"
            )
        self.assertEqual(caught.exception.code, 409)
        self.assertEqual(self.read(f"/sessions/{ids[1]}")["preferences"]["opens"], 0)
        self.assertTrue(
            all(self.read(f"/sessions/{sid}")["preferences"]["pinned"] for sid in ids)
        )

    def test_session_configuration_is_one_conditional_candidate(self):
        self.write_skill("compound-config", "COMPOUND_CONFIG_SKILL")
        self.assertIn("COMPOUND_CONFIG_SKILL", self.turn())
        discovery = self.discovery(kind="skills")
        skill = next(
            row
            for row in discovery["candidates"]
            if row["preference_key"] == "compound-config"
        )
        route = f"/sessions/{self.session}/configuration"
        with self.app.api(route) as response:
            before = json.load(response)
            observed = response.headers["ETag"]
        model = before["model"] or self.read(f"/sessions/{self.session}")["model"]
        candidate = {
            "name": "must not partially save",
            "preferences": {"pinned": True, "archived": True},
            "model": model,
            "effort": "unsupported-effort",
            "selection": {"skills": {skill["id"]: False}},
            "catalog_revision": discovery["revision"],
        }
        with self.assertRaises(urllib.error.HTTPError) as caught:
            self.app.api(
                route, candidate, method="PATCH", headers={"If-Match": observed}
            )
        self.assertEqual(caught.exception.code, 400)
        self.assertEqual(self.read(route), before)
        self.assertIn(
            "/compound-config", {row["slash_name"] for row in self.commands()}
        )

        del candidate["effort"]
        barrier = threading.Barrier(3)

        def save(name):
            barrier.wait()
            try:
                with self.app.api(
                    route,
                    {**candidate, "name": name},
                    method="PATCH",
                    headers={"If-Match": observed},
                ) as response:
                    return response.status, json.load(response)
            except urllib.error.HTTPError as error:
                return error.code, json.load(error)

        with ThreadPoolExecutor(max_workers=2) as pool:
            futures = [
                pool.submit(save, name)
                for name in ("first compound writer", "second compound writer")
            ]
            barrier.wait()
            outcomes = [future.result(timeout=10) for future in futures]
        self.assertEqual(sorted(status for status, _ in outcomes), [200, 412])
        winner = next(body for status, body in outcomes if status == 200)
        with self.app.api(route) as response:
            saved = json.load(response)
            observed = response.headers["ETag"]
        resource = winner["resource"]
        self.assertEqual(saved, resource["value"])
        self.assertEqual((resource["url"], resource["etag"]), (route, observed))
        self.assertNotIn("session", winner)
        self.assertIn("application", winner)
        self.assertTrue(saved["preferences"]["pinned"])
        self.assertTrue(saved["preferences"]["archived"])
        self.assertEqual(saved["model"], model)
        # Desired choices do not silently rewrite prepared commands.
        self.assertIn(
            "/compound-config", {row["slash_name"] for row in self.commands()}
        )
        self.assertEqual(self.reload()["session"]["state"], "applied")
        self.assertNotIn(
            "/compound-config", {row["slash_name"] for row in self.commands()}
        )
        # Null entry and null map both clear overrides back to inheritance.
        self.choice("compound-config", kind="skills", enabled=None)
        self.assertEqual(self.reload()["session"]["state"], "applied")
        self.assertIn("COMPOUND_CONFIG_SKILL", self.turn())
        self.choice("compound-config", kind="skills", enabled=False)
        self.change(
            {
                "selection": {"skills": None},
                "catalog_revision": self.discovery()["revision"],
            }
        )
        self.assertEqual(self.read(route)["selection"]["skills"], {})
        self.change(
            {
                "selection": {"skills": {}},
                "catalog_revision": self.discovery()["revision"],
            }
        )
        self.assertEqual(self.read(route)["selection"]["skills"], {})
        self.assertEqual(self.reload()["session"]["state"], "applied")
        self.assertIn("COMPOUND_CONFIG_SKILL", self.turn())

    # exclusive: restarts and deletes a session with persisted preferences
    @exclusive
    def test_preferences_and_visits_survive_restart_and_session_deletion(self):
        picker = self.app.home / "picker.json"
        picker.write_text(json.dumps({"unrelated": {"keep": True}}))
        self.patch("ui", {"thinking": True, "assistant_name": "Luna"})
        self.change({"preferences": {"pinned": True, "archived": True}})
        for _ in range(3):
            self.app.api(
                f"/sessions/{self.session}/visits/{operation_id()}", {}, method="PUT"
            ).close()
        self.app.restart()
        self.assertEqual(json.loads(picker.read_text())["unrelated"], {"keep": True})
        session = self.read(f"/sessions/{self.session}")
        ui = self.group("ui")
        self.assertTrue(ui["thinking"])
        self.assertEqual(ui["assistant_name"], "Luna")
        self.assertEqual(
            (
                session["preferences"]["pinned"],
                session["preferences"]["archived"],
                session["preferences"]["opens"],
            ),
            (True, True, 3),
        )
        resource = session["configuration_resource"]
        self.app.api(
            resource["url"].removesuffix("/configuration"),
            method="DELETE",
            headers={"If-Match": resource["etag"]},
        ).close()
        self.assertNotIn(
            self.session,
            [item["id"] for item in self.read("/sessions?archived=true")["items"]],
        )
        stored = json.loads(picker.read_text())
        self.assertNotIn(self.session, json.dumps(stored))

    # exclusive: changes daemon-wide extension and capability defaults
    @exclusive
    def test_capability_defaults_and_overrides_control_context_and_loaded_commands(
        self,
    ):
        extension_file = self.app.home / "extensions.json"
        before_bytes = extension_file.read_bytes()
        with self.app.api("/settings/extensions") as response:
            before_settings = json.load(response)
            before_etag = response.headers["ETag"]
        with self.assertRaises(urllib.error.HTTPError) as conflict:
            self.patch(
                "extensions", {"defaults": {"coding-lcm": True, "rolling": True}}
            )
        self.assertEqual(conflict.exception.code, 400)
        self.assertEqual(json.load(conflict.exception)["code"], "selection_conflict")
        self.assertEqual(extension_file.read_bytes(), before_bytes)
        with self.app.api("/settings/extensions") as response:
            self.assertEqual(json.load(response), before_settings)
            self.assertEqual(response.headers["ETag"], before_etag)
        for selected, displaced in [
            ("coding-lcm", "rolling"),
            ("rolling", "coding-lcm"),
        ]:
            self.patch("extensions", {"defaults": {selected: True}})
            session = self.app.session()
            effective = self.read(f"/sessions/{session}?tail=0")["selection"][
                "effective"
            ]["extensions"]
            self.assertTrue(effective[selected])
            self.assertFalse(effective[displaced])
        (self.app.workspace / "AGENTS.md").write_text("CAPABILITY_INSTRUCTION_MARKER")
        self.write_skill("preference-demo", "CAPABILITY_SKILL_MARKER")
        self.assertIn("CAPABILITY_INSTRUCTION_MARKER", self.turn())
        self.assertIn("CAPABILITY_SKILL_MARKER", self.turn())
        self.choice("project:AGENTS.md", global_default=True)
        self.choice("preference-demo", kind="skills", global_default=True)
        disabled = self.app.session()
        context = self.turn(session=disabled)
        self.assertNotIn("CAPABILITY_INSTRUCTION_MARKER", context)
        self.assertNotIn("CAPABILITY_SKILL_MARKER", context)
        self.choice("project:AGENTS.md", enabled=True)
        self.choice("preference-demo", kind="skills", enabled=True)
        self.reload()
        context = self.turn()
        self.assertIn("CAPABILITY_INSTRUCTION_MARKER", context)
        self.assertIn("CAPABILITY_SKILL_MARKER", context)
        self.assertIn(
            "/preference-demo", {row["slash_name"] for row in self.commands()}
        )
        self.choice("preference-demo", kind="skills", enabled=None)
        self.reload()
        self.assertNotIn(
            "/preference-demo", {row["slash_name"] for row in self.commands()}
        )
        self.assertNotIn("CAPABILITY_SKILL_MARKER", self.turn(session=disabled))

    # exclusive: changes daemon-wide extension defaults
    @exclusive
    def test_saves_report_composition_changes_and_reload_lists_are_asked_for(self):
        # More loaded sessions than one observation window, so the list
        # gathers several windows.
        sessions = [self.session] + [self.app.session() for _ in range(3)]
        for session in sessions:
            self.turn(session=session)

        def pending():
            return {
                row["id"]
                for row in self.read("/sessions?scope=all&needs_reload=true")["items"]
            }

        # A group that never feeds composition reports no change.
        ui = self.patch("ui", {"thinking": False})
        self.assertFalse(ui["application"]["composition_changed"])
        self.assertNotIn("needs_reload_count", ui["application"])
        self.assertEqual(pending(), set())

        # A default every session inherits changes the desired composition,
        # and the sessions behind it are listed when asked for.
        extensions = self.patch("extensions", {"defaults": {"view": True}})
        self.assertTrue(extensions["application"]["composition_changed"])
        self.assertEqual(pending(), set(sessions))

        # A reload brings one session up to date; the rest stay listed.
        self.reload(session=sessions[0])
        self.assertEqual(pending(), set(sessions[1:]))

    def declared(self, name, key):
        section = next(
            section
            for section in self.group("extension_settings")["sections"]
            if section["name"] == name
        )
        return section, next(
            field for field in section["fields"] if field["key"] == key
        )

    # exclusive: saves extensions.json
    @exclusive
    def test_declared_settings_save_beside_other_keys_and_reach_a_loaded_session(
        self,
    ):
        path = self.app.home / "extensions.json"
        path.write_text(
            json.dumps({"rolling": {"note": "kept"}, "web-search": {"order": ["exa"]}})
        )
        section, _ = self.declared("rolling", "contextWindowTokens")
        self.assertIsNone(section["problem"])
        self.turn()

        saved = self.patch(
            "extension_settings",
            {"values": {"rolling": {"contextWindowTokens": 120000}}},
        )
        self.assertFalse(saved["application"]["composition_changed"])
        self.assertEqual(
            json.loads(path.read_text()),
            {
                "rolling": {"note": "kept", "contextWindowTokens": 120000},
                "web-search": {"order": ["exa"]},
            },
        )
        _, window = self.declared("rolling", "contextWindowTokens")
        self.assertEqual(window["value"], 120000)

        # The loaded session reads it at its next request, without a reload.
        self.turn()
        compaction = self.read(f"/sessions/{self.session}/context")["compaction"]
        self.assertEqual(compaction["input_limit_tokens"], 120000)

        # Null drops the saved value and keeps what nothing declares.
        self.patch(
            "extension_settings", {"values": {"rolling": {"contextWindowTokens": None}}}
        )
        self.assertEqual(json.loads(path.read_text())["rolling"], {"note": "kept"})
        self.assertIsNone(self.declared("rolling", "contextWindowTokens")[1]["value"])

        # The daemon's own section saves beside the extensions' sections, and
        # a limit takes -1 for no limit as well as a number in range.
        self.patch(
            "extension_settings",
            {"values": {"subagents": {"maxOpenChildren": -1, "maxDepth": 5}}},
        )
        self.assertEqual(
            json.loads(path.read_text())["subagents"],
            {"maxOpenChildren": -1, "maxDepth": 5},
        )
        self.assertEqual(self.declared("subagents", "maxOpenChildren")[1]["value"], -1)

        # A map saves whole and reads back as an object; unset has no default.
        proxies = {"home": "socks5://127.0.0.1:1080", "work": "http://10.0.0.1:3128"}
        self.patch("extension_settings", {"values": {"network": {"proxies": proxies}}})
        self.assertEqual(json.loads(path.read_text())["network"], {"proxies": proxies})
        _, field = self.declared("network", "proxies")
        self.assertEqual((field["kind"], field["default"]), ("map", None))
        self.assertEqual(field["value"], proxies)

        # Choices save one option per row: a fixed one or a name in the map.
        routes = {"default": "home", "discord": "direct"}
        self.patch("extension_settings", {"values": {"network": {"services": routes}}})
        _, field = self.declared("network", "services")
        self.assertEqual(field["kind"], "choices")
        self.assertEqual(
            (field["options"], field["options_from"]), (["direct"], "proxies")
        )
        self.assertIn({"name": "default", "unset": "direct"}, field["rows"])
        self.assertEqual(field["value"], routes)

    # exclusive: refuses saves to extensions.json
    @exclusive
    def test_declared_settings_refuse_what_the_extension_cannot_use_and_save_nothing(
        self,
    ):
        path = self.app.home / "extensions.json"
        path.write_text(json.dumps({"rolling": {"tailPercent": 30}}))
        before = path.read_bytes()
        cases = [
            (
                {"rolling": {"triggerPercent": 100}},
                "invalid_settings",
                "triggerPercent",
            ),
            (
                {"rolling": {"triggerPercent": 20}},
                "invalid_settings",
                "tailPercent",
            ),
            (
                {"rolling": {"triggerPercent": "70"}},
                "invalid_settings",
                "triggerPercent",
            ),
            ({"rolling": {"summaryModel": "x"}}, "invalid_request", "summaryModel"),
            ({"no-such-extension": {"key": 1}}, "invalid_request", "no-such-extension"),
            (
                {"subagents": {"maxOpenChildren": "unlimited"}},
                "invalid_settings",
                "maxOpenChildren",
            ),
            ({"subagents": {"maxDepth": -2}}, "invalid_settings", "maxDepth"),
            *(
                (
                    {"network": {"proxies": proxies}},
                    "invalid_settings",
                    "proxies must be an object of at most 64 entries mapping names",
                )
                for proxies in [
                    {"a=b": "socks5://127.0.0.1:1080"},
                    {"a b": "socks5://127.0.0.1:1080"},
                    {"": "socks5://127.0.0.1:1080"},
                    {"a": " "},
                    {"a": "socks5://127.0.0.1:1080\n"},
                    {"a": 1},
                    [],
                    {f"p{n}": "socks5://127.0.0.1:1080" for n in range(65)},
                ]
            ),
            (
                {"network": {"services": {"default": "nowhere"}}},
                "invalid_settings",
                "services must be a choice per row",
            ),
            (
                {"rolling": {"triggerPercent": 70}, "exa": {"endpoint": " "}},
                "invalid_settings",
                "endpoint",
            ),
        ]
        for values, code, detail in cases:
            with self.subTest(values=values):
                with self.assertRaises(urllib.error.HTTPError) as refused:
                    self.patch("extension_settings", {"values": values})
                self.assertEqual(refused.exception.code, 400)
                problem = json.load(refused.exception)
                self.assertEqual(problem["code"], code)
                self.assertIn(detail, problem["detail"])
                self.assertEqual(path.read_bytes(), before)

        # A section edited by hand into one the extension cannot use says so.
        path.write_text(json.dumps({"rolling": {"triggerPercent": "high"}}))
        section, trigger = self.declared("rolling", "triggerPercent")
        self.assertIsNone(trigger["value"])
        self.assertIn("triggerPercent", section["problem"])

    # exclusive: malformed preferences cannot be hidden by a session override
    @exclusive
    def test_failed_reload_keeps_loaded_commands_and_does_not_overwrite_malformed_preferences(
        self,
    ):
        skill = self.write_skill("validated-choice", "PREPARED_CHOICE")
        self.choice("validated-choice", kind="skills", enabled=True)
        self.reload()
        prepared = self.commands()
        path = self.app.home / "capabilities.json"
        preferences = json.loads(path.read_text()) if path.exists() else {}
        preferences["global"] = {"skills": {"validated-choice": "invalid"}}
        path.write_text(json.dumps(preferences))
        malformed = path.read_bytes()
        skill.write_text(
            skill.read_text().replace("PREPARED_CHOICE", "REPAIRED_CHOICE")
        )
        outcome = self.reload()
        self.assertEqual(outcome["session"]["state"], "failed")
        self.assertEqual(path.read_bytes(), malformed)
        self.assertEqual(self.commands(), prepared)
        preferences["global"]["skills"]["validated-choice"] = False
        path.write_text(json.dumps(preferences))
        self.assertEqual(self.reload()["session"]["state"], "applied")
        self.assertEqual(
            next(
                row["description"]
                for row in self.commands()
                if row["slash_name"] == "/validated-choice"
            ),
            "REPAIRED_CHOICE",
        )

    # exclusive: disabled invalid instructions must not enter model context
    @exclusive
    def test_disabled_instruction_is_not_read_until_enabled(self):
        (self.app.workspace / "AGENTS.md").write_bytes(b"\xff")
        (self.app.workspace / "CLAUDE.md").write_text("READABLE_INSTRUCTION")
        self.choice("project:AGENTS.md", global_default=True)
        before = self.group("capabilities")
        invalid = next(
            row
            for row in self.discovery(kind="instructions")["candidates"]
            if row["preference_key"] == "project:AGENTS.md"
        )
        self.assertFalse(invalid["valid"])
        self.assertTrue(invalid["diagnostic"])
        self.assertFalse(invalid["eligible"])
        self.assertIn("READABLE_INSTRUCTION", self.turn())
        with self.assertRaises(urllib.error.HTTPError):
            self.choice("project:AGENTS.md", enabled=True)
        self.assertEqual(self.group("capabilities"), before)

    # exclusive: checks the persisted capability document byte boundary
    @exclusive
    def test_capability_size_limit_accepts_boundary_and_rejects_growth(self):
        (self.app.workspace / "AGENTS.md").write_text("bounded preference")
        self.write_skill("new-choice", "size boundary")
        path = self.app.home / "capabilities.json"
        limit = 1048576
        for size in (limit - 1, limit):
            document = {
                "padding": "",
                "global": {"instructions": {"project:AGENTS.md": False}},
            }
            overhead = len(json.dumps(document, separators=(",", ":")).encode())
            document["padding"] = "a" * (size - overhead)
            content = json.dumps(document, separators=(",", ":")).encode()
            self.assertEqual(len(content), size)
            path.write_bytes(content)
            self.group("capabilities")
            try:
                self.choice("project:AGENTS.md", global_default=True)
            except urllib.error.HTTPError as error:
                error.add_note(
                    f"capability boundary submitted {size} bytes; persisted {path.stat().st_size} bytes"
                )
                raise
            self.assertEqual(path.stat().st_size, size)
            with self.assertRaises(urllib.error.HTTPError):
                self.choice("new-choice", kind="skills", global_default=True)
            self.assertEqual(json.loads(path.read_bytes()), document)
        content += b" "
        path.write_bytes(content)
        with self.assertRaises(urllib.error.HTTPError):
            self.group("capabilities")
        catalog = self.read(f"/sessions/{self.session}/catalog")
        self.assertIsNone(catalog["discovery"])
        self.assertIsNotNone(catalog["discovery_failure"])
        self.assertEqual(path.read_bytes(), content)

    # exclusive: validates global MCP candidates before saving secrets
    @exclusive
    def test_mcp_failed_candidate_keeps_configuration_credentials_and_loaded_tools(
        self,
    ):
        self.change({"selection": {"extensions": {"mcp": True}}})
        server = {
            "enabled": True,
            "transport": "stdio",
            "command": sys.executable,
            "arguments": [str(SERVER)],
            "secrets": {"environment": {"FAKE_SECRET": "settings-mcp-secret"}},
        }
        self.patch("mcp", {"definitions": {"settings-mcp": server}})
        self.reload()
        before = self.group("mcp")
        self.assertNotIn("settings-mcp-secret", json.dumps(before))
        self.assertEqual(
            before["definitions"]["settings-mcp"]["secret_presence"]["environment"],
            ["FAKE_SECRET"],
        )
        creds = (self.app.home / "creds.json").read_bytes()
        with self.assertRaises(urllib.error.HTTPError):
            self.patch(
                "mcp",
                {
                    "definitions": {
                        "settings-mcp": {
                            "command": "/missing/mcp",
                            "secrets": {
                                "environment": {"FAKE_SECRET": "changed-secret"}
                            },
                        }
                    }
                },
            )
        self.assertEqual(self.group("mcp"), before)
        self.assertEqual((self.app.home / "creds.json").read_bytes(), creds)
        self.turn("still usable")
        # The server still prepared: the MCP context lists it.
        request = self.provider.requests[-1]["request"]
        self.assertIn('\\"server\\":\\"settings-mcp\\"', json.dumps(request))
        self.patch("mcp", {"definitions": {"settings-mcp": None}})
        self.assertNotIn("settings-mcp", self.group("mcp")["definitions"])
        self.assertNotIn(
            "settings-mcp",
            json.loads((self.app.home / "creds.json").read_text())["mcp"],
        )

    # exclusive: MCP validation and another settings save must not deadlock
    @exclusive
    def test_slow_mcp_validation_and_independent_ui_save_complete_when_overlapping(
        self,
    ):
        marker = self.app.workspace / "mcp-started"
        gate = self.app.workspace / "mcp-release"
        os.mkfifo(gate)
        script = (
            "import pathlib; "
            + f"pathlib.Path({str(marker)!r}).touch(); "
            + f"open({str(gate)!r}, 'rb').read(1) if pathlib.Path({str(gate)!r}).exists() else None; "
            + f"exec(pathlib.Path({str(SERVER)!r}).read_text())"
        )
        candidate = {
            "definitions": {
                "slow-start": {
                    "enabled": True,
                    "transport": "stdio",
                    "command": sys.executable,
                    "arguments": ["-c", script],
                    "startup_timeout_ms": 30000,
                }
            }
        }
        with ThreadPoolExecutor(max_workers=2) as pool:
            mcp = pool.submit(self.patch, "mcp", candidate)
            deadline = time.monotonic() + 10
            while not marker.exists() and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertTrue(marker.exists(), "MCP validation did not start")
            try:
                original = pool.submit(self.group, "mcp").result(timeout=10)
                pool.submit(self.group, "ui").result(timeout=10)
                pool.submit(self.patch, "ui", {"tools": True}).result(timeout=10)
                newer = {
                    "definitions": {
                        "newer": {
                            "enabled": False,
                            "transport": "stdio",
                            "command": sys.executable,
                        }
                    }
                }
                pool.submit(self.patch, "mcp", newer).result(timeout=10)
                paths = [self.app.home / name for name in ("config.json", "creds.json")]
                committed = [
                    path.read_bytes() if path.exists() else None for path in paths
                ]
            finally:
                deadline = time.monotonic() + 10
                while True:
                    try:
                        descriptor = os.open(gate, os.O_WRONLY | os.O_NONBLOCK)
                        break
                    except OSError as error:
                        if error.errno != errno.ENXIO or time.monotonic() >= deadline:
                            raise
                        time.sleep(0.01)
                try:
                    os.write(descriptor, b"x")
                finally:
                    os.close(descriptor)
                    gate.unlink()
            with self.assertRaises(urllib.error.HTTPError) as conflict:
                mcp.result(timeout=40)
            self.assertEqual(conflict.exception.code, 412)
            self.assertEqual(
                [path.read_bytes() if path.exists() else None for path in paths],
                committed,
            )
        current = self.group("mcp")
        self.assertNotIn("slow-start", current["definitions"])
        self.assertIn("newer", current["definitions"])
        self.assertNotEqual(current, original)
        self.assertTrue(self.group("ui")["tools"])
        self.patch("mcp", candidate)
        self.assertIn("slow-start", self.group("mcp")["definitions"])

    # exclusive: corrupt vs missing config.json errors
    @exclusive
    def test_corrupt_and_missing_config_file_errors(self):
        config_path = self.app.home / "config.json"
        prior = config_path.read_bytes()
        route = f"/sessions/{operation_id()}"
        body = {
            "kind": "new",
            "workspace": str(self.app.workspace),
            "provider_profile": self.app.profile,
        }
        try:
            # 1. Non-JSON corrupt content
            config_path.write_bytes(b"not valid json")
            with self.assertRaises(urllib.error.HTTPError) as caught:
                self.app.api(route, body, method="PUT", headers={"If-None-Match": "*"})
            self.assertEqual(caught.exception.code, 409)
            self.assertIn(
                "provider configuration is invalid; run /login",
                caught.exception.read().decode(),
            )

            # 2. Valid JSON but not a JSON object
            config_path.write_bytes(b"[1, 2]")
            with self.assertRaises(urllib.error.HTTPError) as caught:
                self.app.api(
                    f"/sessions/{operation_id()}",
                    body,
                    method="PUT",
                    headers={"If-None-Match": "*"},
                )
            self.assertEqual(caught.exception.code, 409)
            self.assertIn(
                "provider configuration is invalid; run /login",
                caught.exception.read().decode(),
            )

            # 3. Missing config.json
            config_path.unlink()
            with self.assertRaises(urllib.error.HTTPError) as caught:
                self.app.api(
                    f"/sessions/{operation_id()}",
                    body,
                    method="PUT",
                    headers={"If-None-Match": "*"},
                )
            self.assertEqual(caught.exception.code, 409)
            self.assertIn(
                "provider is not configured; run /login",
                caught.exception.read().decode(),
            )
        finally:
            config_path.write_bytes(prior)

    def test_busy_session_rejects_settings_before_persistence(self):
        entered, release = threading.Event(), threading.Event()

        def script(_request):
            entered.set()
            release.wait(10)
            return text("finished")

        self.provider.script = script
        self.addCleanup(release.set)
        self.app.prompt(self.session, "wait").close()
        self.assertTrue(entered.wait(10))
        route = f"/sessions/{self.session}/configuration"
        before = self.read(route)
        try:
            with self.assertRaises(urllib.error.HTTPError) as caught:
                self.change({"selection": {"extensions": {"mcp": True}}})
            self.assertEqual(caught.exception.code, 409)
            self.assertEqual(self.read(route), before)
        finally:
            release.set()
            self.app.idle(self.session)


if __name__ == "__main__":
    unittest.main()
