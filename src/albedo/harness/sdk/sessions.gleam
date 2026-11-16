//// Facts the daemon's `sessions` table keeps about sessions an extension
//// names: what a session is called, where it works, and whether a transfer
//// is still importing it or moved it to another daemon. None of them reads
//// a session's history, which `sdk/history` owns.
////
//// `names`, `standing`, `standing_in`, and `importing` are plain: they
//// answer only about the sessions the caller passes in, as the family
//// facts in `sdk/family` do. `describe` answers a session's workspace,
//// which every `Sessions` listing already shows, so it reads the handle's
//// bound session freely and another session's only under `Sessions`
//// (`capability.session_functions`). `find`, `all`, and `occupied` discover
//// sessions the caller did not name, so they need `Sessions`
//// (`capability.functions`).

import albedo/harness/sdk/session_info
import albedo/harness/sdk/storage
import albedo/harness/sdk/store
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import sqlight

/// This module's path, as `capability.functions` names it.
const module = "albedo/harness/sdk/sessions"

/// What a session is called: the name someone gave it (`""` for none), its
/// family name when it is a child, and its title. Each caller chooses its
/// own precedence among them.
pub type Names {
  Names(id: String, given: String, family: Option(String), title: String)
}

/// A session's names with its stored `cwd` and its `workspace`, the
/// workspace it asked to move to when it has one and its `cwd` otherwise.
pub type Summary {
  Summary(names: Names, cwd: String, workspace: String)
}

/// Whether a transfer is still importing a session, and whether it moved
/// to another daemon.
pub type Standing {
  Standing(importing: Bool, moved: Bool)
}

const summary_select =
  "SELECT s.id,COALESCE(s.name,''),f.name,s.title,s.cwd,COALESCE(s.desired_workspace,s.cwd) FROM sessions s LEFT JOIN session_family f ON f.session=s.id"

/// The name a session goes by among agents: its family name, else the name
/// it was given, else its title, as `family.name_of` answers.
pub fn label(names: Names) -> String {
  case names.family, names.given {
    Some(family), _ -> family
    None, "" -> names.title
    None, given -> given
  }
}

fn names_decoder() -> decode.Decoder(Names) {
  use id <- decode.field(0, decode.string)
  use given <- decode.field(1, decode.string)
  use family <- decode.field(2, decode.optional(decode.string))
  use title <- decode.field(3, decode.string)
  decode.success(Names(id, given, family, title))
}

fn summary_decoder() -> decode.Decoder(Summary) {
  use names <- decode.then(names_decoder())
  use cwd <- decode.field(4, decode.string)
  use workspace <- decode.field(5, decode.string)
  decode.success(Summary(names, cwd, workspace))
}

fn id_list(ids: List(String)) -> sqlight.Value {
  sqlight.text(json.to_string(json.array(ids, json.string)))
}

/// The names of each of `ids` that has a row, in no particular order. An
/// unknown ID is left out.
pub fn names(
  db: storage.Storage,
  ids: List(String),
) -> Result(List(Names), String) {
  case ids {
    [] -> Ok([])
    _ ->
      storage.read(
        db,
        "SELECT s.id,COALESCE(s.name,''),f.name,s.title FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE s.id IN (SELECT value FROM json_each(?))",
        [id_list(ids)],
        names_decoder(),
      )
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
    _ ->
      storage.read(
        db,
        summary_select <> " WHERE s.id IN (SELECT value FROM json_each(?))",
        [id_list(ids)],
        summary_decoder(),
      )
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
  storage.read(
    db,
    summary_select
      <> " WHERE s.id=?1 OR f.name=?1 OR s.name=?1 OR s.title=?1 ORDER BY s.id=?1 DESC,s.activity_seq DESC,s.rowid DESC LIMIT 1",
    [sqlight.text(key)],
    summary_decoder(),
  )
  |> result.map(fn(found) { list.first(found) |> option.from_result })
}

/// Every session, importing ones included, in storage order. It lists
/// sessions, so it needs `Sessions`.
pub fn all(db: storage.Storage) -> Result(List(Summary), String) {
  use _ <- result.try(storage.permit(db, module, "all"))
  storage.read(db, summary_select, [], summary_decoder())
}

/// Whether any session works in `workspace`, as its `cwd` or the workspace
/// it asked to move to. It reveals that some other session exists, so it
/// needs `Sessions`.
pub fn occupied(
  db: storage.Storage,
  workspace: String,
) -> Result(Bool, String) {
  use _ <- result.try(storage.permit(db, module, "occupied"))
  storage.read(
    db,
    "SELECT 1 FROM sessions WHERE cwd=?1 OR desired_workspace=?1 LIMIT 1",
    [sqlight.text(workspace)],
    decode.field(0, decode.int, decode.success),
  )
  |> result.map(fn(found) { found != [] })
}

fn standing_sql() -> String {
  "SELECT stage="
  <> session_info.stage_sql(session_info.Importing)
  <> ",moved IS NOT NULL FROM sessions WHERE id=?"
}

fn standing_decoder() -> decode.Decoder(Standing) {
  use importing <- decode.field(0, sqlight.decode_bool())
  use moved <- decode.field(1, sqlight.decode_bool())
  decode.success(Standing(importing, moved))
}

/// The standing of `session`, or `None` when it has no row.
pub fn standing(
  db: storage.Storage,
  session: String,
) -> Result(Option(Standing), String) {
  storage.read(db, standing_sql(), [sqlight.text(session)], standing_decoder())
  |> result.map(fn(found) { list.first(found) |> option.from_result })
}

/// `standing` on the caller's connection, inside its transaction.
pub fn standing_in(
  _db: storage.Storage,
  connection: sqlight.Connection,
  session: String,
) -> Result(Option(Standing), String) {
  store.rows(connection, standing_sql(), [sqlight.text(session)], {
    standing_decoder()
  })
  |> result.map(fn(found) { list.first(found) |> option.from_result })
}

/// Those of `ids` that a transfer is still importing.
pub fn importing(
  db: storage.Storage,
  ids: List(String),
) -> Result(Set(String), String) {
  case ids {
    [] -> Ok(set.new())
    _ ->
      storage.read(
        db,
        "SELECT id FROM sessions WHERE stage="
          <> session_info.stage_sql(session_info.Importing)
          <> " AND id IN (SELECT value FROM json_each(?))",
        [id_list(ids)],
        decode.field(0, decode.string, decode.success),
      )
      |> result.map(set.from_list)
  }
}
