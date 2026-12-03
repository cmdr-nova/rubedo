# Links (`albedo_ext_links`)

`"links"` ([`extension.gleam`](src/albedo_ext_links/extension.gleam), on by
default) groups workspaces so members share project memory and work items on the
creating daemon. Each workspace retains ownership of its own data.

- **Requires**: `[]`
- **Uses**: `capability.Hosts`, `capability.Inbox`, `capability.Invalidate`,
  `capability.Sessions`
- **Tables**: `workspace_links`, `link_revision_clock`, `link_revisions`,
  `link_migration_conflicts`
- **Plugins**: `MigrationPlugin` (`links.inherit_worktree_groups`),
  `FollowPlugin` (`WorktreeCreated`, `WorktreeRemoved`), `CommandPlugin`
  (`/link`), `ClientPlugin`, `ServicePlugin`, `ManagedPlugin`

[`service.gleam`](src/albedo_ext_links/service.gleam) serves `GET`, `POST`, and
`DELETE` on `/extensions/links/groups` through the SDK link operations, while
[`ledger.gleam`](src/albedo_ext_links/ledger.gleam) owns schema and membership
storage.

See [workspaces](../../robot-docs/workspaces.md#linked-workspaces).
