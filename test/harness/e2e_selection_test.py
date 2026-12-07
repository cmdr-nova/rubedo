"""Explicitly selected E2E files must keep all their scenarios.

A daemon scenario cannot detect that the local gate omitted it.
"""

import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "e2e"))
import e2e_select

PROMPT_VALUE_OWNERS = (
    (
        "packages/albedo_sdk/src/albedo_sdk/prompts.gleam",
        ("personas_test.py", "persona_switch_test.py"),
    ),
    (
        "packages/albedo_sdk/src/albedo_sdk/prompt_files.gleam",
        ("personas_test.py",),
    ),
    (
        "packages/albedo_sdk/src/albedo_sdk/session_prompts.gleam",
        ("personas_test.py", "persona_switch_test.py"),
    ),
    (
        "apps/albedo/src/albedo/storage/session_prompts.gleam",
        ("personas_test.py", "persona_switch_test.py"),
    ),
    ("python/albedo_plugins/prompts.py", ("personas_test.py",)),
    ("python/albedo_plugins/personas.py", ("personas_test.py",)),
)


class E2ESelectionTests(unittest.TestCase):
    def test_prompt_value_owners_select_their_suites_first_and_keep_them(self) -> None:
        for path, required in PROMPT_VALUE_OWNERS:
            with (
                self.subTest(path=path),
                patch.object(
                    e2e_select,
                    "durations",
                    return_value=dict.fromkeys(required, 200),
                ),
            ):
                selected, reasons = e2e_select.select([path])
                for name in required:
                    self.assertIn(name, selected)
                    self.assertEqual(reasons[name], f"{path} matches {path}")

    def test_every_smoke_method_exists(self) -> None:
        # A renamed or moved scenario left in SMOKE fails only the default
        # local gate, which --full and CI never run.
        for target in e2e_select.SMOKE:
            with self.subTest(target=target):
                path, _, name = target.partition(":")
                source = (e2e_select.E2E / path).read_text()
                cls, _, method = name.partition(".")
                self.assertRegex(source, rf"(?m)^class {cls}\b")
                self.assertRegex(source, rf"(?m)^    def {method}\(")

    def test_changed_file_supersedes_its_smoke_method_at_any_budget(self) -> None:
        module = "daemon_test.py"
        smoke = next(name for name in e2e_select.SMOKE if name.startswith(module + ":"))
        for duration in (1, 120):
            with (
                self.subTest(duration=duration),
                patch.object(e2e_select, "durations", return_value={module: duration}),
            ):
                selected, _ = e2e_select.select(["e2e/daemon_test.py"])
                self.assertIn(module, selected)
                self.assertNotIn(smoke, selected)

    def test_smoke_method_charges_only_its_own_duration(self) -> None:
        module = "daemon_test.py"
        smoke = next(name for name in e2e_select.SMOKE if name.startswith(module + ":"))
        optional = "schedule_test.py"
        with patch.object(
            e2e_select, "durations", return_value={module: 200, smoke: 2, optional: 5}
        ):
            selected, _ = e2e_select.select(["misc/schedule.gleam"])
        self.assertIn(smoke, selected)
        self.assertIn(optional, selected)

    def test_deleted_test_file_is_not_requested_from_runner(self) -> None:
        selected, _ = e2e_select.select(["e2e/retired_scenario_test.py"])
        self.assertNotIn("retired_scenario_test.py", selected)

    def test_openapi_and_http_routes_select_contract_fuzz(self) -> None:
        for path in (
            "docs/openapi.yaml",
            "apps/albedo/src/albedo/http/http_resources.gleam",
            "apps/albedo/src/albedo/http/http_terminals.gleam",
        ):
            with self.subTest(path=path):
                selected, _ = e2e_select.select([path])
                self.assertIn("openapi_fuzz_test.py", selected)
