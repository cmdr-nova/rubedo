# Daemon end-to-end tests

The end-to-end suite tests observable daemon and client behavior with private
homes, recorded or fake providers, and shared lifecycle fixtures.

- [`run.py`](run.py) accepts suites, files, or `file:TestCase.test_method`
  targets. From the repository root,
  `nix develop -c python3 e2e/run.py files_search_test.py` runs one file.
- [`harness.py`](harness.py) supplies `Albedo`, exclusive execution modes, and
  `peer_daemon` for tests that need another daemon.
- The runner consumes `ALBEDO_TEST_DAEMON` and the built CLI.
  [`test.sh`](../test.sh) builds the shared snapshot before concurrent suites
  start.
- [`e2e_select.py`](e2e_select.py) selects affected scenarios using
  [`areas.toml`](areas.toml). [`fake_provider.py`](fake_provider.py) supplies
  controlled provider responses.

See [the testing reference](../robot-docs/testing.md).
