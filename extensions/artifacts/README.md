# albedo_ext_artifacts

`albedo_ext_artifacts` stores versioned web pages and exposes a gallery shared
across sessions.

- [`extension`](src/albedo_ext_artifacts.gleam) returns the extension
  declaration.
- The [Python binding](../../python/albedo_plugins/artifacts.py) exposes
  `artifacts.create`, `update`, `list`, `get`, and file and state reads.
- [`service`](src/albedo_ext_artifacts/service.gleam) serves artifact resources
  and frames. [`rpc`](src/albedo_ext_artifacts/rpc.gleam) handles kernel calls,
  and [`ledger`](src/albedo_ext_artifacts/ledger.gleam) owns versions and files.
- [`extension.gleam`](src/albedo_ext_artifacts/extension.gleam) prepares a
  workspace-bound route and registers the transfer adapter.

See [the artifacts reference](../../robot-docs/artifacts.md).
