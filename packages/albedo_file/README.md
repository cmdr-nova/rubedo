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

## Limits of `read_within`

OTP opens files only by name. It has no `openat`, `O_NOFOLLOW` or `O_NONBLOCK`,
so `read_within` cannot pin a directory while it reads. It checks the path,
opens it, requires the opened descriptor to be the regular file the check found,
and walks the path again after the open. A parent directory that is swapped and
swapped back in step with each walk's individual lookups and the open is still
not detected. Closing that race needs descriptor-relative opens, which would
need a NIF. Do not treat `read_within` as a boundary against a writer that
controls directories inside the root at the same time.

The walk ends by reading what the path names, without following a final link,
immediately before the open. A link found there is refused as `OutsideRoot`, and
anything else that is not a regular file as `NotRegular`. An opened descriptor
that is not a regular file is refused as `NotRegular` too. OTP 29's `file:open`
offers no way to open a FIFO without waiting for a writer. Its modes add no
`O_NONBLOCK`. `[read, write]` opens a FIFO without waiting on Linux, but it
needs write permission on every file read and adds `O_CREAT`, which would create
a file, or a dangling link's target outside the root, when the name changes
before the open. `directory` adds `O_DIRECTORY`, which refuses regular files. A
NIF would be needed.

A FIFO swapped in between that last look and the open therefore still blocks the
open until something writes to it. The walk, the open, its checks, and the read
run in a separate process, and the read is refused as `Unreadable(etimedout)`
after 10 seconds. Killing that process does not end the blocked open. It holds
one of the VM's dirty I/O scheduler threads until the FIFO gets a writer, and a
writer that wins that window repeatedly can use them all up, stalling unrelated
file I/O. A caller that holds a lock across `read_within` holds it for up to
those 10 seconds.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
