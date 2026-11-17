# Repository validation tools

The repository test tools run the commit checks, builds private daemon
snapshots, and supplies shared test infrastructure and manual experiments.

- [`test.sh`](../test.sh) is the repository-root commit gate. Its default
  selects affected end-to-end scenarios, and `--full` selects the full set.
- [`quick.sh`](quick.sh) runs static checks. [`packages.sh`](packages.sh) checks
  or tests workspace packages and synchronizes manifests with `sync`.
- [`snapshot-daemon.sh`](snapshot-daemon.sh) creates a private launcher.
  [`reap-daemons.sh`](reap-daemons.sh) cleans up test daemons.
- [`python_test_runner.py`](python_test_runner.py) runs the Python fixture
  suites under [`harness`](harness). Real-daemon scenarios live in
  [`e2e`](../e2e/README.md).
- [`manual/README.md`](manual/README.md) lists opt-in provider, PTY, and
  diagnostic experiments.

See [the testing reference](../robot-docs/testing.md).
