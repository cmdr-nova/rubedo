# Memory (`albedo_ext_memory`)

`"memory"` ([`extension.gleam`](src/albedo_ext_memory/extension.gleam), on by
default) stores durable project memory and dated journal files on the daemon
host, reading across linked workspaces while keeping writes scoped to the
current workspace's origin.

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `TransferPlugin`, `ToolPlugin` (`memory`), `LinkedSummaryPlugin`,
  `ManagedPlugin`

[`memory.py`](../../python/albedo_plugins/memory.py) exposes `memory.read`,
`save`, `append`, `journal`, `grep`, and `search` (FTS5 over paragraphs).
[`files.gleam`](src/albedo_ext_memory/files.gleam) owns file storage and
snapshots.

## Snapshots, identity, and locks

[`extension.gleam`](src/albedo_ext_memory/extension.gleam) exposes
`export_snapshot(workspace)` and
`import_snapshot(target, origin, transfer_id, snapshot)` for daemon moves.
Export captures `memory.md` (omitted when empty) and `journal/YYYY-MM-DD.md`
(retaining empty journal files) from `$ALBEDO_HOME/memories`. Exports do not
follow workspace links.

`files.gleam` maps workspace strings by replacing non-ASCII-alphanumeric
characters with `-`. That slug is lossy, so distinct workspace strings can share
a directory and lock key.

[`albedo_file.with_lock`](../../packages/albedo_file/src/albedo_file.gleam)
serializes operations on one workspace inside the daemon's VM (not an OS lock
across processes). Exports hold the source lock and recover pending imports on
exported files, while imports hold only the target lock so no call locks two
workspaces. Ordinary `save`, `append`, and `journal` recover pending imports
before writing, whereas reads do not.

## Validation, merge, and recovery

Source files and merged targets are capped at 1 MiB, and snapshots at 16 MiB.
Journal filenames must match the date format without calendar validation.
Exports fail on unreadable or oversized files rather than skipping. Imports
validate paths, duplicates, UTF-8 encoding, and snapshot size upfront, and bind
`.transfers/<digest>` manifests. Reusing a transfer identity with changed files
fails. Target adapters skip empty staged lists without creating a manifest.

An empty target receives source bytes verbatim. Nonempty targets keep existing
content and append imported `memory.md` under
`## imported from <workspace> on <utc-date>`, copying missing journal days and
appending shared days.

File imports write a pending `<file>.imports` receipt with before and after
digests, fsync and rename a temporary file, and commit the receipt. Committed
receipts guarantee idempotent retries (reusing the transfer ID never overwrites
later `memory.save` edits). Unreadable receipts or mismatched target bytes
during pending recovery fail with a conflict. Receipts and manifests are never
pruned automatically, so do not delete metadata to force a retry.

Native helpers in [`albedo_ext_memory_ffi.erl`](src/albedo_ext_memory_ffi.erl)
handle reads, appends, directory creation, and journal globs beyond
[`albedo_file`](../../packages/albedo_file/src/albedo_file.gleam), encoding
receipts and digests through
[`term_codec.gleam`](../../packages/albedo_bytes/src/albedo_bytes/term_codec.gleam).

See
[`memory_snapshot_test.gleam`](../../apps/albedo/test/albedo/composition/memory_snapshot_test.gleam),
[`files_test.gleam`](test/albedo_ext_memory/files_test.gleam),
[`transfer_owners_test.gleam`](../../apps/albedo/test/albedo/transfer/transfer_owners_test.gleam),
and [workspaces](../../robot-docs/workspaces.md).
