# Test execution

[test.sh](../test.sh) is the pre-commit gate. With no arguments it selects Python end-to-end scenarios affected by the change and runs Go end-to-end tests for CLI changes. `./test.sh --full` runs all end-to-end scenarios and the web check. Manual tests under `test/manual` are opt-in.

## Gate and resource limits

[test/quick.sh](../test/quick.sh) runs formatting, type, lint, generated-code, and Go vet checks before the suites. The gate builds a daemon snapshot and launches suites concurrently. Its end-to-end selection and web checks depend on the changed paths or `--full`. See [test.sh](../test.sh) for that selection and [Gleam lint](gleam-lint.md) for lint profiles.

[test/resources.py](../test/resources.py) calculates concurrency limits from CPU and available memory. It reserves one quarter of memory and rejects a plan with less than 1 GiB available. `ALBEDO_TEST_*_JOBS` variables can override the calculated limits. These limits control concurrency, not process memory allocations.

## Fixture teardown

[test/e2e/harness.py](../test/e2e/harness.py) owns test daemons and fixtures. `peer_daemon(name, prepare=None)` starts a separate daemon for a test. `finish_test` cleans up peers and registered resources. Use the shared harness for daemon scenarios. See [storage migrations](migrations.md) for upgrade coverage.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Gleam lint](gleam-lint.md)
- [Storage migrations](migrations.md)
