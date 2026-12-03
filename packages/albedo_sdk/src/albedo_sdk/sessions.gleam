//// Facts the daemon's `sessions` table keeps about sessions an extension
//// names: what a session is called, where it works, and whether a transfer
//// is still importing it or moved it to another daemon. None of them reads
//// a session's history, which `sdk/history` owns. Core reads the table
//// (`core_tables.Sessions`); this module checks the caller's capabilities
//// first.
////
//// `names`, `standing`, `standing_in`, and `importing` are plain: they
//// answer only about the sessions the caller passes in, as the family
//// facts in `sdk/family` do. `describe` answers a session's workspace,
//// which every `Sessions` listing already shows, so it reads the handle's
//// bound session freely and another session's only under `Sessions`
//// (`capability.session_functions`). `find`, `all`, and `occupied` discover
//// sessions the caller did not name, so they need `Sessions`
//// (`capability.functions`).

import albedo_sdk/core_tables
import albedo_sdk/session_info
import albedo_sdk/storage
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import sqlight

/// This module's path, as `capability.functions` names it.
const module = "albedo_sdk/sessions"

/// What a session is called: the name someone gave it (`""` for none), its
/// family name when it is a child, and its title. Each caller chooses its
/// own precedence among them.
pub type Names =
  session_info.Names

/// A session's names with its stored `cwd` and its `workspace`, the
/// workspace it asked to move to when it has one and its `cwd` otherwise.
pub type Summary =
  session_info.Summary

/// Whether a transfer is still importing a session, and whether it moved
/// to another daemon.
pub type Standing =
  session_info.Standing

/// Snapshot of a session's identity, prompt metadata, and family standing.
pub type AgentSnapshot =
  session_info.AgentSnapshot

/// The name a session goes by among agents: its family name, else the name
/// it was given, else its title, as `family.name_of` answers.
pub fn label(names: Names) -> String {
  case names.family, names.given {
    Some(family), _ -> family
    None, "" -> names.title
    None, given -> given
  }
}

fn rows(db: storage.Storage) -> core_tables.Sessions {
  storage.core(db).sessions
}

/// The names of each of `ids` that has a row, in no particular order. An
/// unknown ID is left out.
pub fn names(
  db: storage.Storage,
  ids: List(String),
) -> Result(List(Names), String) {
  case ids {
    [] -> Ok([])
    _ -> storage.reading(db, rows(db).names(_, ids))
  }
}

/// The names and workspace of each of `ids` that has a row, in no
/// particular order. The handle reads its bound session without a
/// capability and any other only when its extension declares `Sessions`.
pub fn describe(
  db: storage.Storage,
  ids: List(String),
) -> Result(List(Summary), String) {
  use _ <- result.try(
    list.try_each(ids, storage.permit_session(db, module, "describe", _)),
  )
  case ids {
    [] -> Ok([])
    _ -> storage.reading(db, rows(db).summaries(_, ids))
  }
}

/// The session `key` names: the session with that ID, else the most
/// recently active session whose family name, given name, or title is
/// `key`. It turns a name into a session's ID, so it needs `Sessions`.
pub fn find(
  db: storage.Storage,
  key: String,
) -> Result(Option(Summary), String) {
  use _ <- result.try(storage.permit(db, module, "find"))
  storage.reading(db, rows(db).find(_, key))
}

/// Every session, importing ones included, in storage order. It lists
/// sessions, so it needs `Sessions`.
pub fn all(db: storage.Storage) -> Result(List(Summary), String) {
  use _ <- result.try(storage.permit(db, module, "all"))
  storage.reading(db, rows(db).all)
}

/// Whether any session works in `workspace`, as its `cwd` or the workspace
/// it asked to move to. It reveals that some other session exists, so it
/// needs `Sessions`.
pub fn occupied(
  db: storage.Storage,
  workspace: String,
) -> Result(Bool, String) {
  use _ <- result.try(storage.permit(db, module, "occupied"))
  storage.reading(db, rows(db).occupied(_, workspace))
}

/// The standing of `session`, or `None` when it has no row.
pub fn standing(
  db: storage.Storage,
  session: String,
) -> Result(Option(Standing), String) {
  storage.reading(db, rows(db).standing(_, session))
}

/// `standing` on the caller's connection, inside its transaction.
pub fn standing_in(
  db: storage.Storage,
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(Standing), String) {
  rows(db).standing(connection, session)
}

/// Those of `ids` that a transfer is still importing.
pub fn importing(
  db: storage.Storage,
  ids: List(String),
) -> Result(Set(String), String) {
  case ids {
    [] -> Ok(set.new())
    _ -> storage.reading(db, rows(db).importing(_, ids))
  }
}

/// Batched identity, prompt metadata, and family standing for `ids`, keyed by
/// session ID. Needs `Sessions` for any session other than the one `db` is
/// bound to.
pub fn agent_snapshots(
  db: storage.Storage,
  ids: List(String),
) -> Result(Dict(String, AgentSnapshot), String) {
  let ids = list.unique(ids)
  use _ <- result.try(
    list.try_each(ids, storage.permit_session(db, module, "agent_snapshots", _)),
  )
  case ids {
    [] -> Ok(dict.new())
    _ ->
      storage.reading(db, rows(db).agent_snapshots(_, ids))
      |> result.map(fn(found) {
        list.map(found, fn(item) { #(item.id, item) }) |> dict.from_list
      })
  }
}

/// Non-importing session counts grouped by `cwd` for `workspaces` that have
/// at least one session. Needs `Sessions`.
pub fn counts_by_cwd(
  db: storage.Storage,
  workspaces: List(String),
) -> Result(Dict(String, Int), String) {
  use _ <- result.try(storage.permit(db, module, "counts_by_cwd"))
  case list.unique(workspaces) {
    [] -> Ok(dict.new())
    unique ->
      storage.reading(db, rows(db).counts_by_cwd(_, unique))
      |> result.map(dict.from_list)
  }
}

/// Non-importing `#(session_id, origin)` pairs whose effective origin is in
/// `origins`, most recently active first, as the session list orders them.
/// Needs `Sessions`.
pub fn in_origins(
  db: storage.Storage,
  origins: List(String),
) -> Result(List(#(String, String)), String) {
  use _ <- result.try(storage.permit(db, module, "in_origins"))
  case list.unique(origins) {
    [] -> Ok([])
    unique -> storage.reading(db, rows(db).in_origins(_, unique))
  }
}
