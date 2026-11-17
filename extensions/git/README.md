# albedo_ext_git

`albedo_ext_git` implements the worktree provider for Git worktrees.

- [`extension`](src/albedo_ext_git.gleam) returns the extension declaration.
- [`extension.gleam`](src/albedo_ext_git/extension.gleam) contributes a
  `WorktreePlugin` with provider kind `git`.
- `provider` supplies detect, create, list, and remove callbacks that execute
  Git commands through the host-supplied runner.
- The [worktrees extension](../worktrees/README.md) exposes model calls. The
  host owns checkout placement and session occupancy.

See [the worktrees reference](../../robot-docs/worktrees.md).
