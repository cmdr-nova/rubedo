# Daemon end-to-end tests

The end-to-end suite tests observable daemon and client behavior with private
homes, recorded or fake providers, and shared lifecycle fixtures.

From the repository root, run a single file with
`nix develop -c python3 e2e/run.py files_search_test.py`. The suite uses these
files:

- [`run.py`](run.py) accepts suites, files, or `file:TestCase.test_method`
  targets and consumes `ALBEDO_TEST_DAEMON` and the built CLI.
- [`test.sh`](../test.sh) builds the shared daemon snapshot before concurrent
  suites start.
- [`harness.py`](harness.py) supplies `Albedo`, exclusive execution modes, and
  `peer_daemon` for tests that need another daemon.
- [`e2e_select.py`](e2e_select.py) selects affected scenarios using
  [`areas.toml`](areas.toml).
- [`fake_provider.py`](fake_provider.py) supplies controlled provider responses.

See [the testing reference](../robot-docs/testing.md).
