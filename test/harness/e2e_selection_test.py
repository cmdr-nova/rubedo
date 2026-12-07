"""Explicitly selected E2E files must keep all their scenario_files.

A daemon scenario cannot detect that the local gate omitted it.
"""

import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "e2e"))
import e2e_select
import scenario_files


class E2ESelectionTests(unittest.TestCase):
    def test_every_mapped_scenario_exists(self) -> None:
        # A deleted or moved scenario left in areas.toml selects nothing, so
        # the change it guarded runs no scenario at all.
        rules = e2e_select.tomllib.loads((e2e_select.E2E / "areas.toml").read_text())
        for pattern, names in rules["areas"].items():
            for name in names:
                with self.subTest(pattern=pattern, name=name):
                    self.assertIsNotNone(scenario_files.find(name))

    def test_a_change_inside_an_extension_keeps_its_own_scenarios(self) -> None:
        owned = [
            path
            for path in scenario_files.files()
            if path.relative_to(scenario_files.ROOT).parts[0] == "extensions"
        ]
        self.assertTrue(owned)
        for path in owned:
            extension = path.relative_to(scenario_files.ROOT).parts[1]
            change = f"extensions/{extension}/src/albedo_ext_{extension}.gleam"
            with (
                self.subTest(change=change),
                patch.object(e2e_select, "durations", return_value={path.name: 200}),
            ):
                selected, _ = e2e_select.select([change])
                self.assertIn(path.name, selected)

    def test_a_changed_extension_scenario_selects_itself(self) -> None:
        path = next(
            path
            for path in scenario_files.files()
            if path.relative_to(scenario_files.ROOT).parts[0] == "extensions"
        )
        selected, _ = e2e_select.select([str(path.relative_to(scenario_files.ROOT))])
        self.assertIn(path.name, selected)

    def test_every_smoke_method_exists(self) -> None:
        # A renamed or moved scenario left in SMOKE fails only the default
        # local gate, which --full and CI never run.
        for target in e2e_select.SMOKE:
            with self.subTest(target=target):
                path, _, name = target.partition(":")
                found = scenario_files.find(path)
                assert found is not None, path
                source = found.read_text()
                cls, _, method = name.partition(".")
                self.assertRegex(source, rf"(?m)^class {cls}\b")
                self.assertRegex(source, rf"(?m)^    def {method}\(")

    def test_changed_file_supersedes_its_smoke_method_at_any_budget(self) -> None:
        module = "http_consumer_test.py"
        smoke = next(name for name in e2e_select.SMOKE if name.startswith(module + ":"))
        for duration in (1, 120):
            with (
                self.subTest(duration=duration),
                patch.object(e2e_select, "durations", return_value={module: duration}),
            ):
                selected, _ = e2e_select.select(["e2e/http_consumer_test.py"])
                self.assertIn(module, selected)
                self.assertNotIn(smoke, selected)

    def test_smoke_method_charges_only_its_own_duration(self) -> None:
        module = "http_consumer_test.py"
        smoke = next(name for name in e2e_select.SMOKE if name.startswith(module + ":"))
        optional = "settings_test.py"
        with patch.object(
            e2e_select, "durations", return_value={module: 200, smoke: 2, optional: 5}
        ):
            selected, _ = e2e_select.select(["misc/settings.gleam"])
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
