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
revision storage and reads `links.linked`. During storage setup, `ledger.gleam`
initializes `workspace_links` via `links.create_in` from
[`albedo_sdk/links`](../../packages/albedo_sdk/src/albedo_sdk/links.gleam)
before creating the revision and migration conflict tables.
[`extension.gleam`](src/albedo_ext_links/extension.gleam) reads
`links.explicit_group` during `ManagedPlugin` preparation.

See [workspaces](../../robot-docs/workspaces.md#linked-workspaces).
