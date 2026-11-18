//// Workspaces linked into one project: the same work in several places, such
//// as one repository checked out on two hosts. Each workspace keeps its own
//// memory and work items, written where it is; reads cover the whole group,
//// so nothing is ever merged and unlinking loses nothing. A member whose
//// folder is gone stays until someone removes it. robot-docs/workspaces.md
//// has the rules.
////
//// A group also covers the worktrees made from its members. Which worktree a
//// workspace is, and what was made from an origin, are the host's records:
//// every read here takes the `worktree.Origins` its caller's context
//// carries, and runs them on the same connection.

import albedo_sdk/storage
import albedo_sdk/store
import albedo_sdk/worktree.{type Origins}
import gleam/dynamic/decode
import gleam/list
import gleam/result
import sqlight

pub fn apply(db: sqlight.Connection) -> Result(Nil, String) {
  store.exec(
    db,
    "CREATE TABLE IF NOT EXISTS workspace_links (
      workspace TEXT PRIMARY KEY, grp INTEGER NOT NULL,
      linked_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ','now')));
    CREATE INDEX IF NOT EXISTS workspace_links_grp ON workspace_links(grp);",
  )
}

/// Every workspace in `workspace`'s group: the origin of its worktree, or
/// itself, the workspaces linked with that, `workspace`, and the worktrees
/// made from each.
pub fn members(
  db: sqlight.Connection,
  origins: Origins,
  workspace: String,
) -> List(String) {
  let base = explicit_members(db, origins, workspace)
  let worktrees = list.flat_map(base, origins.made_from(db, _))
  list.unique(list.flatten([base, [workspace], worktrees]))
}

/// The origin of `workspace`'s worktree, or itself, and the workspaces
/// linked with that, without worktrees.
pub fn explicit_group(
  ledger: storage.Storage,
  origins: Origins,
  workspace: String,
) -> List(String) {
  storage.query(ledger, explicit_members(_, origins, workspace))
}

fn explicit_members(
  db: sqlight.Connection,
  origins: Origins,
  workspace: String,
) -> List(String) {
  let root = origins.origin(db, workspace)
  let linked =
    store.rows(
      db,
      "SELECT workspace FROM workspace_links WHERE workspace<>?1 AND grp=(SELECT grp FROM workspace_links WHERE workspace=?1) ORDER BY linked_at, workspace",
      [sqlight.text(root)],
      decode.field(0, decode.string, decode.success),
    )
    |> result.unwrap([])
    |> list.filter(fn(member) { origins.origin(db, member) == member })
  [root, ..linked]
}

/// The workspace the worktree containing `workspace` was made from, or
/// `workspace` itself.
pub fn origin(
  ledger: storage.Storage,
  origins: Origins,
  workspace: String,
) -> String {
  storage.query(ledger, origins.origin(_, workspace))
}

/// `members` through `ledger`.
pub fn group(
  ledger: storage.Storage,
  origins: Origins,
  workspace: String,
) -> List(String) {
  storage.query(ledger, members(_, origins, workspace))
}
