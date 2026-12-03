# Worktrees

The [worktrees extension](../extensions/worktrees/README.md) exposes isolated
version-control checkouts through the host's worktree service:

- [`sdk/worktree`](../packages/albedo_sdk/src/albedo_sdk/worktree.gleam) defines
  `Provider` (`WorktreePlugin`), `Worktree`, the `Worktrees` capability record,
  `Origins`, and path and command helpers (preserving whitespace in names).
- Core [`worktree`](../apps/albedo/src/albedo/workspace/worktree.gleam) owns the
  `worktrees` table, placement and naming, provider detection, occupancy checks,
  `remove` with followers, `observation/bus` running-session lookup, and
  `worktree_sql.forget_session` cleanup.

| Function                                                                                 | Owner                                                      |
| ---------------------------------------------------------------------------------------- | ---------------------------------------------------------- |
| `Repo`, `VcsEntry`, `CreateSpec`, `Provider`, `Worktree`, `to_json`                      | SDK                                                        |
| `Worktrees`, `Request`, `Origins`, `no_origins`                                          | SDK capability and origin types                            |
| `join_path`, `relative_subdir`, `parent_dir`, `find_checkout`, `present`, `strip_suffix` | SDK path helpers                                           |
| `exec`, `is_dir`, `is_file`, `read_file`, `ensure_dir`, `delete_tree`                    | SDK (`exec` uses host `Runner`)                            |
| `initialise`, `worktree_sql.forget_session`                                              | Core schema setup and `runtime.cleaners` cleanup           |
| `valid_name`, `repo_slug`, `sanitize_slug`, `base_dir`, `worktree_path`, `worktree_id`   | Core checkout placement and naming under `$ALBEDO_HOME/wt` |
| `detect`                                                                                 | Core provider selection (first matching enabled provider)  |
| `create`, `create_for_agent`, `attach_session`                                           | Core creation and attachment through the capability        |
| `get`, `for_session`, `for_workspace`, `list`, `remove`, `running_occupant`              | Core reads and removal gated under `Sessions`              |
| `capability`, `origins`                                                                  | Core capability builder and origin lookup                  |

## Layout

`base_dir` places managed checkouts under `$ALBEDO_HOME/wt/<repo>/<checkout>`.
The `Worktree` record distinguishes checkout root `path`, `origin`, and
`workspace` (preserving subdirectories). Creation rejects remote SSH locations.

## Worktree providers

Version-control extensions ([`git`](../extensions/git/README.md) and
[`jj`](../extensions/jj/README.md)) register `WorktreePlugin` providers executed
through host-supplied
[`local_command.Runner`](../packages/albedo_sdk/src/albedo_sdk/local_command.gleam)
([`local_run.gleam`](../apps/albedo/src/albedo/workspace/local_run.gleam)) so
providers never spawn OS processes directly. `create` cleans up the checkout if
recording in SQLite fails. `Request.kind` matches provider kinds
case-insensitively.

## The worktrees capability

Extensions use `worktrees` on `host.Context` and `extension.Preparation` instead
of importing core. Requiring both `Worktrees` and `Sessions` gates every
operation. Denied capabilities refuse mutations and return `None` for
`for_session` and `running_occupant`. Only `worktrees` and `agents` declare the
capability.

`remove` refuses main checkouts, paths outside `$ALBEDO_HOME/wt`, and occupied
running sessions unless `force` is set. Removal deletes the checkout and runs
all declared `WorktreeRemoved` [followers](plugins.md#daemon-contributions) in
the deletion transaction. Creation runs `WorktreeCreated` in the insertion
transaction, where `links` reconciles membership and `work` moves work-ledger
items to origin on removal. Closing an agent does not remove its worktree.

## Agents

Agent creation accepts an existing worktree or request to create one, placing
the child's workspace inside the checkout. See
[worktrees extension](../extensions/worktrees/README.md) and
[agents](agent-sessions.md).

## Filter sessions by worktree

The
[`worktree` predicate](../apps/albedo/src/albedo/session/session_collection/sql/worktree_predicate.sql)
matches sessions at a recorded checkout's `workspace`, `path`, subdirectories,
or under `$ALBEDO_HOME/wt/<repo>/<checkout>` even after removal.
`GET /sessions?worktree=true` lists matching sessions and `false` lists others.

## Managed context

Worktree sessions receive managed context from the `worktrees` extension naming
checkout and origin for shared memory and work items
([workspaces](workspaces.md)).

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Agents](agent-sessions.md)
- [Files extension](../extensions/files/README.md)
- [Plugins](plugins.md)
