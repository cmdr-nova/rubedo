# Daemon end-to-end tests

The end-to-end suite boots the real daemon with private homes and fake
providers. It covers only wiring that exists in the assembled system. Read
[when to write an end-to-end scenario](../robot-docs/writing-tests.md#write-an-end-to-end-scenario-only-as-a-last-resort)
before adding one. Most behavior belongs in a cheaper tier.

Core scenarios live here. A scenario owned by one extension lives beside it, in
`extensions/<name>/e2e/`, and imports the shared harness from this directory.
Scenario basenames are unique across both places.

From the repository root, run a single file with
`nix develop -c python3 e2e/run.py python_test.py`. The suite uses these files:

- [`run.py`](run.py) accepts files, `file:TestCase.test_method`, or area
  targets, wherever the file lives, and consumes `ALBEDO_TEST_DAEMON` and the
  built CLI.
- [`scenario_files.py`](scenario_files.py) finds scenario files in both places.
- [`test.sh`](../test.sh) builds the shared daemon snapshot before concurrent
  suites start.
- [`harness.py`](harness.py) supplies `Albedo`, exclusive execution modes, and
  `peer_daemon` for tests that need another daemon.
- [`e2e_select.py`](e2e_select.py) selects affected scenarios. A change inside
  an extension selects that extension's scenarios, and
  [`areas.toml`](areas.toml) maps every other path.
- [`fake_provider.py`](fake_provider.py) supplies controlled provider responses.

See [the testing reference](../robot-docs/testing.md).
