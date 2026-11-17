# albedo_ext_worktrees

`albedo_ext_worktrees` exposes creation, discovery, and removal of
version-control checkouts through the host's worktree service.

- [`extension`](src/albedo_ext_worktrees.gleam) returns the extension
  declaration.
- The [Python binding](../../python/albedo_plugins/worktrees.py) exposes
  `worktrees.create`, `get`, `query`, `list`, and `remove`.
- [`extension.gleam`](src/albedo_ext_worktrees/extension.gleam) contributes the
  `worktrees` route, managed checkout context, and a transfer adapter.
- The host owns the worktree table, placement, and occupancy. Git and Jujutsu
  extensions supply provider callbacks.

See [the worktrees reference](../../robot-docs/worktrees.md).
