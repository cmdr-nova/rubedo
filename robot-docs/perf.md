# Performance checks

[`test/perf/run.py`](../test/perf/run.py) runs daemon scenarios against recorded provider responses and produces measurements and comparison results. The runner measures memory, HTTP traffic, and disk writes. These checks describe the test workload, not production performance.

## Commands

A full replay requires Linux `/proc` and derives gates. The default is five repetitions per scenario, with repetitions concurrent unless `--jobs` limits them.

```sh
nix develop -c python3 test/perf/run.py --mode replay --runs 5 --out /tmp/perf/results.json
nix develop -c python3 test/perf/compare.py /tmp/perf/results.json --baseline /tmp/perf/baseline.json
```

`--scenario NAME` selects a diagnostic subset and does not derive gates. Record mode requires `--runs 1` and `--url`. It records responses instead of measuring. [`run.py`](../test/perf/run.py) defines the arguments and exit status. [`scenarios.py`](../test/perf/scenarios.py) defines the workloads.

## Measurements

[`measurement.py`](../test/perf/measurement.py) discovers the daemon process tree, samples memory and write counters, and gathers BEAM checkpoints. Kernel and process measurements depend on Linux process information. [`transport.py`](../test/perf/transport.py) proxies daemon and provider traffic and tracks request and response bytes. The recordings replay response bytes, not upstream packet timing.

Replay compares request digests with the recording and reports stale turns. A completed scenario also checks for unused recorded responses. A missing or surplus response fails replay. See `request_digests` and `Recordings` in [`transport.py`](../test/perf/transport.py).

## Comparison

A full replay derives metrics in [`run.py`](../test/perf/run.py). [`compare.py`](../test/perf/compare.py) applies ceilings and, when a baseline is supplied, regression tolerances from [`budgets.toml`](../test/perf/budgets.toml). Byte metrics use 1% of the baseline. Disk metrics use the larger of three times baseline noise and the configured floor. Other metrics also include 5% of the baseline in that maximum. A result over its ceiling fails even without a baseline.

## Output safety

[`safety.py`](../test/perf/safety.py) scans output for supplied environment secrets and recognizable credential patterns before writing JSON. This is a guard, not proof that a recording contains no sensitive data. Recording contacts the supplied upstream and can fail. Inspect the generated artifact before sharing it.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Test execution](testing.md)
- [Provider requests](provider-requests.md)
