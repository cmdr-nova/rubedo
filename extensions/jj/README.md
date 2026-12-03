# Jujutsu worktrees (`albedo_ext_jj`)

`"jj"` ([`extension.gleam`](src/albedo_ext_jj/extension.gleam), on by default)
contributes the Jujutsu worktree provider (`kind: "jj"`).

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `WorktreePlugin`

`provider` implements `detect`, `create`, `list`, and `remove`, executing `jj`
commands through the host-supplied `local_command.Runner`.
[Worktrees](../worktrees/README.md) exposes the model API and context, while
core owns checkout layout, persistence, and session occupancy
([worktrees](../../robot-docs/worktrees.md)).
