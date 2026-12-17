# Work ledger (`albedo_ext_work`)

`"work"` ([`extension.gleam`](src/albedo_ext_work/extension.gleam), on by
default) stores a revision-checked work ledger shared across linked workspaces.

- **Requires**: `[]`
- **Uses**: `capability.Inbox`, `capability.Invalidate`
- **Tables**: `work`
- **Plugins**: `TransferPlugin`, `CommandPlugin` (`/work`), `ClientPlugin`,
  `ServicePlugin`, `GlancePlugin`, `MigrationPlugin`, `CleanPlugin`,
  `FollowPlugin`, `ToolPlugin` (`work`)

[`work.py`](../../python/bindings/session/albedo_plugins/work.py) exposes
`work.list`, `get`, `create`, `update`, and `delete`, while
[`service.gleam`](src/albedo_ext_work/service.gleam) serves
`/extensions/work/items` and `/extensions/work/items/{id}`. Mutating calls check
the caller's last-read revision. `FollowPlugin` moves ledger entries to the
origin checkout on worktree removal. Deleting a session removes its assigned
items, promoting children that are unassigned or assigned elsewhere to root
items with bumped revisions. See
[legacy work migration](src/albedo_ext_work/legacy_migration.md) and
[workspaces](../../robot-docs/workspaces.md).
