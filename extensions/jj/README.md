# Jujutsu worktrees (`albedo_ext_jj`)

`"jj"` ([`extension.gleam`](src/albedo_ext_jj/extension.gleam), on by default)
contributes the Jujutsu worktree provider (`kind: "jj"`).

- **Requires**: `[]`
- **Uses**: `[]`
- **Tables**: `[]`
- **Plugins**: `WorktreePlugin`

`provider` implements `detect`, `create`, `list`, and `remove`, executing `jj`
commands through the host-supplied `local_command.Runner`. It keeps no state:
`list` reads every workspace's raw name and recorded root from jj each time. A
workspace created before jj recorded roots lists no path, except the main
checkout, whose own working copy names it.

`remove` confirms what is on disk before it forgets a name. The directory's
`.jj/repo` must resolve to this repository's store, and its working copy
(`.jj/working_copy/checkout`) must name the workspace being removed, and jj must
record that directory as the workspace's root. Without a recorded root (jj 0.38
and older, or a workspace made before jj recorded roots), a forgotten
workspace's checkout cannot be told from a newer workspace that took its name,
so `remove` refuses as `Elsewhere`; forgetting the name with jj first lets a
forced `remove` delete the checkout. The pointer in `.jj/repo` is resolved as
jj's `Workspace::load` resolves it: its bytes are joined to the `.jj` directory
and the file system follows each link before a `..` applies. The resolved store
and this repository's store are compared as directories, by device and inode,
never as path strings. Anything else is `Elsewhere` and refuses even with
`force`: a renamed workspace, a copy, another repository's checkout, or a
directory whose identity cannot be read. A workspace jj has already forgotten
needs `force`, because jj can no longer check it. When the directory is gone, jj
forgets the name only where it is recorded at a directory confirmed gone
(`enoent`); a root that cannot be inspected is `Elsewhere`.

The checks read the directory over time, so `remove` confirms the directory is
still the one it started on, and lists the workspaces again just before
`workspace forget`: the name must still be recorded at the root it checked. jj
has no forget conditional on a root, so a rename between that listing and the
forget itself goes unseen.

Without `force`, `remove` refuses a checkout whose files differ from `@` in
contents, type, execute bit, or link target, or that holds anything `@` does not
track: untracked or ignored files, special files, a file name that is not UTF-8,
or a `.git` entry. `jj diff` must print nothing at all; any byte, a name or a
warning, refuses. The one `.git` allowed is the regular file jj writes into a
colocated repository's workspace, holding only `gitdir: <dir>`, where `<dir>` is
this workspace's git worktree of this repository: its `commondir` is the git
directory the store exports to, and its `gitdir` names that very file. Its type
is checked before it is read, so a FIFO there is never opened.
`workspace forget` deletes that git worktree, index included, so its index must
hold nothing staged (`git diff --cached --quiet --ignore-submodules=none`, so a
staged gitlink counts whatever git's config says). A store that is not git
cannot name a link's target, so a checkout with a link there needs `force`.
Output cut at the runner's cap is never read as clean or complete: a
`jj file show` of a file past 1 MiB refuses.

Creation passes an explicit revision. When the API omits one, it uses `@-`,
preserving the parent-based checkout across jj versions, including 0.48's
changed default.

A failed `bookmark set` during `create` undoes the workspace as a forced
`remove` would, and deletes the directory only if it is still the one the
`workspace add` made (`worktree.discard_created`).

Supported jj versions: listing and creation work with jj 0.37 and later.
Recorded roots need a jj newer than 0.38, so with jj 0.37 and 0.38 `remove`
refuses a workspace jj still records, and a failed `bookmark set` leaves the
workspace it made; only jj's error for a missing `root` keyword falls back to
the listing without roots, and any other failure fails. Removal without `force`
needs jj 0.46.0 or later, whose `file list` template names each file's object
id. Versions order as semantic versions: build metadata after `+` is ignored,
and a prerelease after `-` is older than its release. jj prints a development
build with its commit after a `-`, so a build of 0.46.0's own commit is refused
and a build after a later version is in jj's tree is not. An older or unreadable
version refuses and names the version it found.

[Worktrees](../worktrees/README.md) exposes the model API and context, while
core owns checkout layout, persistence, and session occupancy
([worktrees](../../robot-docs/worktrees.md)).
