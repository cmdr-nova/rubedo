# albedo_file

`albedo_file` reads files by path, replaces their contents, and serializes file
operations within the VM. Its modules expose these functions:

- [`albedo_file`](src/albedo_file.gleam) exports `read`, `read_optional`,
  `read_prefix`, and `read_range` for whole or bounded byte reads.
- `replace` writes through a temporary file, `write_private` writes with mode
  `0600`, and `with_lock` serializes callers by path. `write_private_durable`
  also syncs the directory and distinguishes a failed directory sync from a
  failure that left the old file in place.
- [`albedo_file/info`](src/albedo_file/info.gleam) exposes path metadata and
  directory listings.
- [`albedo_file/revision`](src/albedo_file/revision.gleam) reads size and
  modification time for cache checks.
- [`albedo_file/journal`](src/albedo_file/journal.gleam) exposes `Journal`,
  `commit`, and `recover` for recoverable groups of file replacements while the
  caller owns the lock.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
