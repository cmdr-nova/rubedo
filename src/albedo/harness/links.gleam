//// Workspaces linked into one project: the same work in several places, such
//// as one repository checked out on two hosts. Each workspace keeps its own
//// memory and work items, written where it is; reads cover the whole group,
//// so nothing is ever merged and unlinking loses nothing. A member whose
//// folder is gone stays until someone removes it. robot-docs/workspaces.md
//// has the rules.

import albedo/harness/sdk/storage
import albedo/harness/sdk/store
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

pub fn members(db: sqlight.Connection, workspace: String) -> List(String) {
  let base = explicit_members(db, workspace)
  let worktrees = worktree_members(db, base)
  list.unique(list.flatten([base, [workspace], worktrees]))
}

pub fn explicit_group(
  ledger: storage.Storage,
  workspace: String,
) -> List(String) {
  storage.query(ledger, explicit_members(_, workspace))
}

fn explicit_members(db: sqlight.Connection, workspace: String) -> List(String) {
  let root = origin_of(db, workspace)
  let linked =
    store.rows(
      db,
      "SELECT workspace FROM workspace_links WHERE workspace<>?1 AND grp=(SELECT grp FROM workspace_links WHERE workspace=?1) ORDER BY linked_at, workspace",
      [sqlight.text(root)],
      decode.field(0, decode.string, decode.success),
    )
    |> result.unwrap([])
  [root, ..linked]
}

pub fn origin(ledger: storage.Storage, workspace: String) -> String {
  storage.query(ledger, origin_of(_, workspace))
}

fn origin_of(db: sqlight.Connection, workspace: String) -> String {
  store.rows(
    db,
    "SELECT origin FROM worktrees WHERE workspace=?1 OR path=?1 OR instr(?1, path || '/') = 1 LIMIT 1",
    [sqlight.text(workspace)],
    decode.field(0, decode.string, decode.success),
  )
  |> result.unwrap([])
  |> list.first
  |> result.unwrap(workspace)
}

fn worktree_members(
  db: sqlight.Connection,
  origins: List(String),
) -> List(String) {
  list.flat_map(origins, fn(origin) {
    store.rows(
      db,
      "SELECT workspace FROM worktrees WHERE origin=?1 ORDER BY created_at, id",
      [sqlight.text(origin)],
      decode.field(0, decode.string, decode.success),
    )
    |> result.unwrap([])
  })
}

pub fn group(ledger: storage.Storage, workspace: String) -> List(String) {
  storage.query(ledger, members(_, workspace))
}
