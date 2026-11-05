# memory snapshots

`extension.gleam` exposes `export_snapshot(workspace)` and
`import_snapshot(target, origin, transfer_id, snapshot)` for daemon transfer.
Its transfer adapter carries the files as `memory/<relative path>` and, at
activation, imports them into the destination workspace under the source
workspace's label, keyed by the origin daemon and transfer id, so a resumed
activation installs nothing twice.
A `Snapshot` holds the source workspace label and relative UTF-8 file contents.
Only this workspace's `memory.md` and `journal/YYYY-MM-DD.md` are exported;
linked workspaces are not included. Empty memory is omitted. Empty journal
files are retained. Missing or remote working directories do not matter:
memory is keyed by the workspace string on the daemon's disk.

Each source file and merged target file is limited to 1 MiB, and snapshot
contents to 16 MiB. Unreadable or oversized files fail rather than being
skipped. Import validates every path, duplicate path, UTF-8 body and snapshot
limit before writing anything. The target `.transfers/<digest>` manifest binds
origin and transfer id to the source label and sorted file contents. Reusing
that identity with any changed snapshot fails before merging files, including
adding or removing files. File order does not change snapshot identity.

`albedo_memory.erl` owns workspace locks and receipts. Export holds the source
lock and recovers pending imports; import holds only the target lock. Ordinary
save, append and journal operations recover a pending file import before
writing. No operation holds both workspace locks.

An empty target receives the source bytes unchanged. A nonempty target keeps
its bytes and receives the source under
`## imported from <workspace> on <utc-date>`. Missing journal days are copied;
overlapping days are appended. Empty source memory is skipped.

Each target file has a `<file>.imports` receipt, with committed origin,
transfer and source-workspace identities and content digests. A retry skips
committed files, including after `memory.save` replaces the content. A new
transfer id permits importing later source edits. Receipts and transfer
manifests remain until their workspace memory is removed; removing them loses
duplicate protection.

A file import writes a pending receipt containing the before and after bytes,
replaces the payload, then commits the receipt. Atomic writes sync a temporary
file before renaming it in the same directory. Recovery applies pending bytes
if the target still equals the before bytes, or commits the receipt if it
equals the after bytes. A corrupt receipt, unreadable receipt or external edit
fails without discarding the receipt. A retry resumes each file independently;
there is no transaction across files. The protocol covers daemon interruption
between operations, not power-loss guarantees for directory metadata.
