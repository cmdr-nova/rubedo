//// Immutable persona snapshots belong to the session, not the live catalog.

import albedo/generated/sql/session/session_persona_sql
import albedo_sdk/personas
import albedo_sdk/store
import albedo_sqlite
import gleam/json
import gleam/option.{type Option, None, Some}
import gleam/result
import sqlight

pub fn read(
  ledger: store.Store,
  session: String,
) -> Result(Option(personas.Definition), String) {
  store.snapshot(ledger, read_in(_, session))
}

pub fn read_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(personas.Definition), String) {
  use snapshot <- result.try(
    // Runtime-only kernels can prepare before a conversation row exists.
    session_persona_sql.read_snapshot(db:, session:)
    |> albedo_sqlite.optional_first
    |> result.map(option.flatten),
  )
  case snapshot {
    None -> Ok(None)
    Some(snapshot) ->
      json.parse(snapshot, personas.definition_decoder())
      |> result.map(Some)
      |> result.replace_error("invalid pinned persona snapshot")
  }
}

pub fn read_metadata_in(
  db: sqlight.Connection,
  session: String,
) -> Result(Option(personas.Metadata), String) {
  use value <- result.try(
    session_persona_sql.read_metadata(db:, session:)
    |> albedo_sqlite.first(missing: "session not found"),
  )
  case value {
    None -> Ok(None)
    Some(value) ->
      json.parse(value, personas.metadata_decoder())
      |> result.map(Some)
      |> result.replace_error("invalid pinned persona metadata")
  }
}

/// Call inside the transaction that inserts the session.
pub fn bind_in(
  db: sqlight.Connection,
  session: String,
  selected: Option(personas.Definition),
) -> Result(Nil, String) {
  case selected {
    None -> Ok(Nil)
    Some(value) ->
      session_persona_sql.bind_snapshot(
        db:,
        session:,
        snapshot: Some(personas.encode(value) |> json.to_string),
        metadata: Some(
          personas.encode_metadata(personas.metadata(value)) |> json.to_string,
        ),
      )
  }
}

pub fn copy_in(
  db: sqlight.Connection,
  source: String,
  target: String,
) -> Result(Nil, String) {
  session_persona_sql.copy_snapshot(db:, source:, target:)
}
