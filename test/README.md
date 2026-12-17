# Repository validation tools

The repository test tools run commit checks, build private daemon snapshots, and
supply shared test infrastructure and manual experiments.

## Gates and daemon scripts

These scripts manage validation runs and test daemons:

- [`test.sh`](../test.sh) is the repository-root commit gate. Its default
  selects affected end-to-end scenarios, `--full` selects the full set, and
  named suites run alone.
- [`quick.sh`](quick.sh) runs the static checks, by group (`hygiene` or
  `compliance`) or by name. The check tools live in [`checks/`](checks/).
- [`packages.sh`](packages.sh) checks or tests workspace packages and
  synchronizes manifests with `sync`.
- [`snapshot-daemon.sh`](snapshot-daemon.sh) creates a private launcher.
- [`reap-daemons.sh`](reap-daemons.sh) cleans up test daemons.

## Test runners and helpers

These scripts and modules drive suites, cross-language checks, and property
tests:

- pytest runs the Python suites under [`harness`](harness) with
  `python3 -m pytest test/harness`, configured in the root
  [`pyproject.toml`](../pyproject.toml). Real-daemon scenarios live in
  [`e2e`](../e2e/README.md).
- [`contract/run.py`](contract/run.py) checks the wire formats two languages
  share, running batches through one peer per side.
- [`beams.py`](beams.py) finds built beams for any test that runs its own `erl`.
- [`hypothesis_profiles.py`](hypothesis_profiles.py) loads the Hypothesis
  profiles for the seed and budget convention.
- [`discovery.sh`](discovery.sh) runs every property suite with fresh seeds
  outside the gate.
- [`manual/README.md`](manual/README.md) lists opt-in provider, PTY, and
  diagnostic experiments.

See [the testing reference](../robot-docs/testing.md).
