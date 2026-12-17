# Performance measurements

The performance suite measures recorded daemon workloads and compares their
resource use against committed budgets and a baseline.

From the repository root, run a replay measurement with
`python3 perf/run.py --mode replay --runs 5 --out /tmp/perf/results.json`. Pass
`--scenario` to select workloads and compare every metric whose inputs are
present.

These files make up the suite:

- [`run.py`](run.py) runs workload measurements and compares available metrics.
- [`compare.py`](compare.py) compares a result JSON file against an optional
  `--baseline`.
- [`budgets.toml`](budgets.toml) defines the metric limits.
- [`workloads.py`](workloads.py) owns the measured workloads.
- [`measurement.py`](measurement.py) samples process metrics.
- [`transport.py`](transport.py) records and replays provider traffic.

See [the perf reference](../robot-docs/perf.md) for measurement definitions and
the [report component](report/README.md) for the published performance report.
