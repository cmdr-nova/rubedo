# Paperclips (`albedo_ext_paperclips`)

`"paperclips"` ([`extension.gleam`](src/albedo_ext_paperclips/extension.gleam),
on by default) records model friction reports for human review in `/paperclips`.
Urgent issues belong in the normal assistant reply.

- **Requires**: `[]`
- **Uses**: `capability.Inbox`, `capability.Invalidate`
- **Tables**: `paperclips`
- **Plugins**: `TransferPlugin`, `CommandPlugin` (`/paperclips`), `ClientPlugin`
  (`listPaperclips`), `ServicePlugin`, `MigrationPlugin`, `ToolPlugin`

## Python binding

[`paperclips.py`](../../python/albedo_plugins/paperclips.py) exposes three async
functions:

- `await vent(topic, message, suggestion="", title="")` records a report where
  `topic` is `harness`, `workflow`, `bug`, `user`, or `other`.
- `await vents(limit=20)` lists open vents across sessions to avoid duplicates.
- `await resolve_vent(id, note)` closes an open or acknowledged vent fixed by
  the current change.

[`rpc.gleam`](src/albedo_ext_paperclips/rpc.gleam) connects Python RPC calls to
the ledger.

## Review service

[`service.gleam`](src/albedo_ext_paperclips/service.gleam) serves list, item,
create, patch, and delete endpoints under `/extensions/paperclips/items` with
acknowledge, reply, resolve, dismiss, and delete actions. Updates and deletes
require a matching `ETag` (`If-Match`). Replies persist before session inbox
notification runs, and responses report whether notification succeeded or failed
without rolling back a saved reply.

## Storage and migrations

[`ledger.gleam`](src/albedo_ext_paperclips/ledger.gleam) stores vents globally
across sessions with workspace, status, reply, and resolution metadata and
validates text lengths before writing. The extension declares five additive
`MigrationPlugin` entries (`paperclips_title`, `paperclips_scope`,
`paperclips_reply`, `paperclips_resolution`, `paperclips_revision`) and a
transfer adapter.

See [storage migrations](../../robot-docs/migrations.md) and
[agents](../../robot-docs/agent-sessions.md).
