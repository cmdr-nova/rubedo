//// The reads of the `sessions` table that core injects for the SDK
//// (`core_tables.Sessions`). `albedo/daemon/conversation` owns the table's
//// schema and migrations; `sdk/sessions` checks a caller's capabilities
//// before it calls these.

import albedo/harness/sdk/core_tables
import albedo/harness/sdk/session_info.{
  type Names, type Standing, type Summary, Names, Standing, Summary,
}
import albedo/harness/sdk/store
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/set.{type Set}
import sqlight

/// The operations `core_store.tables` gathers.
pub fn operations() -> core_tables.Sessions {
  core_tables.Sessions(
    names:,
    summaries:,
    find:,
    all:,
    occupied:,
    standing:,
    importing:,
  )
}

const summary_select =
  "SELECT s.id,COALESCE(s.name,''),f.name,s.title,s.cwd,COALESCE(s.desired_workspace,s.cwd) FROM sessions s LEFT JOIN session_family f ON f.session=s.id"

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

fn names(
  db: sqlight.Connection,
  ids: List(String),
) -> Result(List(Names), String) {
  store.rows(
    db,
    "SELECT s.id,COALESCE(s.name,''),f.name,s.title FROM sessions s LEFT JOIN session_family f ON f.session=s.id WHERE s.id IN (SELECT value FROM json_each(?))",
    [id_list(ids)],
    names_decoder(),
  )
}

fn summaries(
  db: sqlight.Connection,
  ids: List(String),
) -> Result(List(Summary), String) {
  store.rows(
    db,
    summary_select <> " WHERE s.id IN (SELECT value FROM json_each(?))",
    [id_list(ids)],
    summary_decoder(),
  )
}

fn find(
  db: sqlight.Connection,
  key: String,
) -> Result(Option(Summary), String) {
  store.rows(
    db,
    summary_select
      <> " WHERE s.id=?1 OR f.name=?1 OR s.name=?1 OR s.title=?1 ORDER BY s.id=?1 DESC,s.activity_seq DESC,s.rowid DESC LIMIT 1",
    [sqlight.text(key)],
    summary_decoder(),
  )
  |> result.map(fn(found) { list.first(found) |> option.from_result })
}

fn all(db: sqlight.Connection) -> Result(List(Summary), String) {
  store.rows(db, summary_select, [], summary_decoder())
}

fn occupied(db: sqlight.Connection, workspace: String) -> Result(Bool, String) {
  store.rows(
    db,
    "SELECT 1 FROM sessions WHERE cwd=?1 OR desired_workspace=?1 LIMIT 1",
    [sqlight.text(workspace)],
    decode.field(0, decode.int, decode.success),
  )
  |> result.map(fn(found) { found != [] })
}

fn standing(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(Standing), String) {
  store.rows(
    db,
    "SELECT stage="
      <> session_info.stage_sql(session_info.Importing)
      <> ",moved IS NOT NULL FROM sessions WHERE id=?",
    [sqlight.text(session)],
    {
      use importing <- decode.field(0, sqlight.decode_bool())
      use moved <- decode.field(1, sqlight.decode_bool())
      decode.success(Standing(importing, moved))
    },
  )
  |> result.map(fn(found) { list.first(found) |> option.from_result })
}

fn importing(
  db: sqlight.Connection,
  ids: List(String),
) -> Result(Set(String), String) {
  store.rows(
    db,
    "SELECT id FROM sessions WHERE stage="
      <> session_info.stage_sql(session_info.Importing)
      <> " AND id IN (SELECT value FROM json_each(?))",
    [id_list(ids)],
    decode.field(0, decode.string, decode.success),
  )
  |> result.map(set.from_list)
}
