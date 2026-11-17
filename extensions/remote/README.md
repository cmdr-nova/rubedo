# albedo_ext_remote

`albedo_ext_remote` runs Python tools and supervised jobs on SSH hosts through a
persistent connection.

- [`extension`](src/albedo_ext_remote.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_remote/extension.gleam) contributes the
  `remote` Python module and default-target settings.
- The [Python binding](../../python/albedo_plugins/remote.py) exposes
  `remote.connect`, `configure`, and `connections`. A connection provides `run`,
  file operations, remote tools, and `close`.
- `remote.close_all` closes connections. A host without a usable Python runtime
  supports degraded SSH command execution.

See [the kernel reference](../../robot-docs/kernel.md).
