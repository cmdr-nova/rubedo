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

import albedo_sdk/generated/sql/links_sql
import albedo_sdk/storage
import albedo_sdk/worktree.{type Origins}
import gleam/list
import gleam/result
import sqlight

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

/// Initialise `workspace_links` on `db` when `ledger` is a host handle or
/// declares the table.
pub fn create_in(
  ledger: storage.Storage,
  db: sqlight.Connection,
) -> Result(Nil, String) {
  case storage.declares_table(ledger, "workspace_links") {
    True -> links_sql.create_workspace_links(db:)
    False -> Error("storage handle does not declare workspace_links")
  }
}

/// Workspaces directly linked with `root`.
pub fn linked(
  db: sqlight.Connection,
  root: String,
) -> Result(List(String), String) {
  links_sql.linked_workspaces(db:, root:)
}

fn explicit_members(
  db: sqlight.Connection,
  origins: Origins,
  workspace: String,
) -> List(String) {
  let root = origins.origin(db, workspace)
  let linked =
    linked(db, root)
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
