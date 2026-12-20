# Paperclips (`albedo_ext_paperclips`)

`"paperclips"` ([`extension.gleam`](src/albedo_ext_paperclips/extension.gleam),
on by default) records model friction reports for human review in `/paperclips`.
Urgent issues belong in the normal assistant reply.

- **Requires**: `[]`
- **Uses**: `capability.Inbox`, `capability.Invalidate`
- **Tables**: `paperclips`
- **Plugins**: `TransferPlugin`, `CommandPlugin` (`/paperclips`), `ClientPlugin`
  (`listPaperclips`), `ServicePlugin`, `MigrationPlugin`, `ToolPlugin`,
  `StatsPlugin`
  ([filed and resolved counts](../../robot-docs/stats.md#extension-facts))

## Python binding

[`paperclips.py`](../../python/bindings/session/albedo_plugins/paperclips.py)
exposes three async functions:

- `await paperclips.vent(topic, message, suggestion="", title="")` records a
  report where `topic` is `harness`, `workflow`, `bug`, `user`, or `other`.
- `await paperclips.list(limit=20)` lists open vents across sessions to avoid
  duplicates.
- `await paperclips.resolve(id, note)` closes an open or acknowledged vent fixed
  by the current change.

[`rpc.gleam`](src/albedo_ext_paperclips/rpc.gleam) connects Python RPC calls to
the ledger and invalidates `/extensions/paperclips/items` views after committed
writes.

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
validates text lengths before writing. Neither `session` nor `resolved_by` has a
foreign-key cascade on `sessions` and the extension declares no `CleanPlugin`,
so vents outlive session deletion and HTTP-created vents can leave `session`
unset (`None`).

The extension declares six additive `MigrationPlugin` entries
(`paperclips_title`, `paperclips_scope`, `paperclips_reply`,
`paperclips_resolution`, `paperclips_revision`, `paperclips_session`) and a
transfer adapter ([`transfer.gleam`](src/albedo_ext_paperclips/transfer.gleam)).
Because `transfer.session_scope` selects only rows whose `session` belongs to
the moved set, vents with `session = None` stay on the source daemon while rows
owned by moved sessions transfer with their `session` and remapped `cwd`.

See [storage migrations](../../robot-docs/migrations.md) and
[agents](../../robot-docs/agent-sessions.md).
