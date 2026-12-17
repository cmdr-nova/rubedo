# Daemon end-to-end tests

The end-to-end suite boots the real daemon with private homes and fake
providers. It covers only wiring that exists in the assembled system. Read
[when to write an end-to-end scenario](../robot-docs/writing-tests.md#write-an-end-to-end-scenario-only-as-a-last-resort)
before adding one. Most behavior belongs in a cheaper tier.

Core and cross-extension composition scenarios live under `scenarios/` in the
directory for their subsystem. A scenario owned by one extension lives beside
it, in `extensions/<name>/e2e/`, and imports the shared harness from this
directory. Scenario basenames are unique across both places.

Scenarios are pytest functions. From the repository root, run one file, one
scenario, or every scenario with
`nix develop -c e2e/run.sh e2e/scenarios/runtime/python_test.py`,
`nix develop -c e2e/run.sh e2e/scenarios/runtime/python_test.py::test_results_reach_the_model_as_a_json_line_then_the_output`,
or `nix develop -c e2e/run.sh`. Plain `python3 -m pytest` works too. The suite
uses these files:

- [`run.sh`](run.sh) runs pytest-xdist with one scenario per worker, takes turns
  with other runs on the machine, and records durations for selection.
- [`harness.py`](harness.py) supplies `Albedo`, a fixture that owns a private
  daemon for one `with` block, and `app.peer` for tests that need another
  daemon. It compiles the daemon snapshot once per run unless
  `ALBEDO_TEST_DAEMON` names one, as [`test.sh`](../test.sh) does.
- [`scenario_files.py`](scenario_files.py) finds scenario files in both places.
- [`e2e_select.py`](e2e_select.py) selects affected scenarios as pytest node
  ids. A change inside an extension selects its own scenarios and any shared
  composition scenarios named for it in [`areas.toml`](areas.toml). That file
  also maps paths to specific scenarios.
- [`fake_provider.py`](fake_provider.py) supplies controlled provider responses.
- [`scenario_support/`](scenario_support/) holds shared scenario fixtures and
  clients.

See [the testing reference](../robot-docs/testing.md).
