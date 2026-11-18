# albedo_ext_work

`albedo_ext_work` stores a revision-checked work ledger shared by users and
agents in a workspace group.

- [`extension`](src/albedo_ext_work.gleam) returns the extension declaration.
- The [Python binding](../../python/albedo_plugins/work.py) exposes `work.list`,
  `get`, `create`, `update`, and `delete`.
- [`extension.gleam`](src/albedo_ext_work/extension.gleam) contributes `/work`,
  its client operation, a sidebar glance, and the kernel route.
  [`service`](src/albedo_ext_work/service.gleam) exposes
  `/extensions/work/items`.
- The declaration includes migration, cleanup, transfer, and worktree-removal
  follow callbacks. Updates use the revision the caller last read.
- Deleting a session removes its assigned items. An unassigned item or an item
  assigned to another session survives the deletion of its parent as a root
  item, with a new revision.

See [the workspaces reference](../../robot-docs/workspaces.md).
