//// The reads of the `sessions` table that core injects for the SDK
//// (`core_tables.Sessions`), and the session metadata core reads itself.
//// `albedo/daemon/conversation` owns the table's schema and migrations;
//// `sdk/sessions` and `sdk/history` check a caller's capabilities before
//// they call these.

import albedo/harness/sdk/core_tables
import albedo/harness/sdk/session_info.{
  type ContextUse, type Info, type Names, type Standing, type Summary,
  ContextUse, Info, Names, Standing, Summary,
}
import albedo/harness/sdk/store
import albedo_model as types
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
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
    info:,
    listing:,
    acp_marker:,
    context_use:,
  )
}

/// What `info_decoder` reads. A name someone gave the session outranks the
/// title its latest message suggests.
pub const info_columns =
  "id,COALESCE(NULLIF(name,''),NULLIF(title,''),'new session'),cwd,COALESCE(provider,''),model,protocol,stage,last_assistant_at,effort,fast,cyber_access"

/// Decodes `info_columns`.
pub fn info_decoder() -> decode.Decoder(Info) {
  use id <- decode.field(0, decode.string)
  use title <- decode.field(1, decode.string)
  use cwd <- decode.field(2, decode.string)
  use provider <- decode.field(3, decode.string)
  use model <- decode.field(4, decode.string)
  use protocol <- decode.field(5, decode.string)
  use stage <- decode.field(6, decode.string)
  use last_assistant_at <- decode.field(7, decode.optional(decode.int))
  use effort <- decode.field(8, decode.optional(decode.string))
  use fast <- decode.field(9, sqlight.decode_bool())
  use cyber_access <- decode.field(10, decode.optional(decode.string))
  decode.success(Info(
    id,
    title,
    cwd,
    provider,
    model,
    case protocol {
      "responses" -> types.Responses
      _ -> types.ChatCompletions
    },
    // An unrecognised stored stage is treated as a turn that did not finish.
    session_info.parse_stage(stage) |> result.unwrap(session_info.Interrupted),
    last_assistant_at,
    effort,
    fast,
    cyber_access,
  ))
}

/// The session's metadata on the caller's connection, or `None` when it has
/// no row or a transfer is still importing it.
pub fn info(
  db: sqlight.Connection,
  id: String,
) -> Result(Option(Info), String) {
  use rows <- result.map(store.rows(
    db,
    "SELECT "
      <> info_columns
      <> " FROM sessions WHERE id=? AND stage!="
      <> session_info.stage_sql(session_info.Importing),
    [sqlight.text(id)],
    info_decoder(),
  ))
  list.first(rows) |> option.from_result
}

/// `info` with a missing session as the error `session not found`. A
/// session a transfer is still importing is not found until it activates.
pub fn read_info(db: sqlight.Connection, id: String) -> Result(Info, String) {
  use found <- result.try(info(db, id))
  option.to_result(found, "session not found")
}

fn listing(
  db: sqlight.Connection,
  workspace: String,
  open_only: Bool,
  top_level_only: Bool,
) -> Result(List(#(Info, String)), String) {
  // A family row owns child closure; roots fall back to peer closure.
  store.rows(
    db,
    "SELECT "
      <> info_columns
      <> ",COALESCE((SELECT name FROM session_family WHERE session=sessions.id),'') FROM sessions WHERE stage!="
      <> session_info.stage_sql(session_info.Importing)
      <> " AND (?='' OR cwd=?)"
      <> case open_only {
      True ->
        " AND COALESCE((SELECT closed_at IS NULL FROM session_family WHERE session=sessions.id),peer_closed_at IS NULL)"
      False -> ""
    }
      <> case top_level_only {
      True ->
        " AND NOT EXISTS (SELECT 1 FROM session_family WHERE session=sessions.id)"
      False -> ""
    }
      <> " ORDER BY activity_seq DESC,rowid DESC",
    [sqlight.text(workspace), sqlight.text(workspace)],
    {
      use info <- decode.then(info_decoder())
      // info_columns has 11 fields; the appended family name follows cyber_access.
      use name <- decode.field(11, decode.string)
      decode.success(#(info, name))
    },
  )
}

fn acp_marker(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(String), String) {
  store.rows(
    db,
    "SELECT acp, acp_overlay_identities FROM sessions WHERE id=?",
    [sqlight.text(session)],
    {
      use acp <- decode.field(0, decode.int)
      use identities <- decode.field(1, decode.string)
      decode.success(#(acp, identities))
    },
  )
  |> result.map(fn(rows) {
    case rows {
      [#(1, identities)] -> Some(identities)
      _ -> None
    }
  })
}

fn context_use(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(ContextUse), String) {
  store.rows(
    db,
    "SELECT pinned,usage_prompt_tokens FROM sessions WHERE id=?",
    [sqlight.text(session)],
    {
      use pinned <- decode.field(0, decode.optional(decode.int))
      use tokens <- decode.field(1, decode.optional(decode.int))
      decode.success(ContextUse(pinned == Some(1), tokens))
    },
  )
  |> result.map(fn(rows) { list.first(rows) |> option.from_result })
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
