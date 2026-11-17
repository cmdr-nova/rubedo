# albedo_ext_memory

`albedo_ext_memory` keeps project memory and dated journal files on the daemon
host, with search across linked workspaces.

- [`extension`](src/albedo_ext_memory.gleam) returns the extension declaration.
- The [Python binding](../../python/albedo_plugins/memory.py) exposes
  `memory.read`, `save`, `append`, `journal`, `grep`, and `search`.
- [`extension.gleam`](src/albedo_ext_memory/extension.gleam) contributes a
  bounded opening snapshot, kernel routes, linked-summary updates, and file
  transfer.
- Writes stay with the current workspace's memory owner.
  [`files`](src/albedo_ext_memory/files.gleam) owns memory and journal files.

See [the workspaces reference](../../robot-docs/workspaces.md).

The [memory implementation guide](src/albedo_ext_memory/README.md) describes
file layout and search behavior.
