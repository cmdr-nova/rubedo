# albedo_file

`albedo_file` reads files by path, replaces their contents, and serializes file
operations within the VM. Its modules expose these functions:

- [`albedo_file`](src/albedo_file.gleam) exports `read`, `read_detailed`,
  `read_optional`, `read_prefix`, `read_range`, `read_link`, `canonicalize`,
  `resolve_within`, and `read_within` for whole, bounded, and root-contained
  reads, along with `write`, `append`, `ensure_directory`, `make_parent`,
  `make_directory`, `change_mode`, `move`, `copy`, `delete_tree`, and path
  helpers (`join`, `join_all`, `dirname`, `basename`, `extension`, `split`,
  `absolute`, `is_absolute`, `is_regular`, `is_directory`, `is_file`).
- `with_reader` opens a sequential binary reader for a callback and closes it on
  return or exception. Callers set the read-ahead and chunk sizes.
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

## Contained reads

`read_within` resolves in-root links, then uses a Python 3 helper to open the
canonical path relative to directory descriptors on Linux and macOS. The helper
uses no-follow and nonblocking flags and checks the identities of the opened
root and file before reading. It closes its descriptors on success and refusal.
Where Python exposes a search-only open mode, directory traversal needs only
search permission. A FIFO is refused without waiting for a writer. The caller
and the helper both have deadlines.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
