# albedo_ext_jj

`albedo_ext_jj` implements the worktree provider for Jujutsu workspaces.

- [`extension`](src/albedo_ext_jj.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_jj/extension.gleam) contributes a
  `WorktreePlugin` with provider kind `jj`.
- `provider` supplies detect, create, list, and remove callbacks that execute
  Jujutsu commands through the host-supplied runner.
- The [worktrees extension](../worktrees/README.md) exposes model calls. The
  host owns checkout placement and session occupancy.

See [the worktrees reference](../../robot-docs/worktrees.md).
