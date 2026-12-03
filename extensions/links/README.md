# Links (`albedo_ext_links`)

`"links"` ([`albedo_ext_links.gleam`](src/albedo_ext_links.gleam), exporting
zero-argument `extension()`, on by default) groups workspaces so members share
project memory and work items on the creating daemon. Each workspace retains
ownership of its own data.

- **Requires**: `[]`
- **Uses**: `capability.Hosts`, `capability.Inbox`, `capability.Invalidate`,
  `capability.Sessions`
- **Tables**: `workspace_links`, `link_revision_clock`, `link_revisions`,
  `link_migration_conflicts`
- **Plugins**: `MigrationPlugin` (`links.inherit_worktree_groups`),
  `FollowPlugin` (`WorktreeCreated`, `WorktreeRemoved`), `TransferPlugin`
  ([`transfer.gleam`](src/albedo_ext_links/transfer.gleam)), `CommandPlugin`
  (`/link`), `ClientPlugin`, `ServicePlugin`, `ManagedPlugin`

[`service.gleam`](src/albedo_ext_links/service.gleam) serves `GET`, `POST`, and
`DELETE` on `/extensions/links/groups` through
[`ledger.gleam`](src/albedo_ext_links/ledger.gleam), which owns membership and
revision storage and queries directly linked members via
`ledger_sql.linked_workspaces`
([`linked_workspaces.sql`](src/albedo_ext_links/ledger/sql/linked_workspaces.sql)).
During storage setup, `ledger.gleam` initializes `workspace_links` via
`links.create_in` (gated by `storage.declares_table(ledger, "workspace_links")`)
from [`albedo_sdk/links`](../../packages/albedo_sdk/src/albedo_sdk/links.gleam)
before creating the revision and migration conflict tables via
`ledger_sql.initialise_schema`
([`initialise_schema.sql`](src/albedo_ext_links/ledger/sql/initialise_schema.sql)).
[`albedo_sdk/links`](../../packages/albedo_sdk/src/albedo_sdk/links.gleam)
provides read-only group queries (without `links.linked`), including
`links.explicit_group` read by
[`extension.gleam`](src/albedo_ext_links/extension.gleam) during `ManagedPlugin`
preparation.

See [workspaces](../../robot-docs/workspaces.md#linked-workspaces).
