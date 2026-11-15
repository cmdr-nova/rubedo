//// Immutable persona snapshots belong to the session, not the live catalog.

import albedo/generated/sql/storage/session_personas_sql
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
    session_personas_sql.read_snapshot(db:, session:)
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
    session_personas_sql.read_metadata(db:, session:)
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
  use _ <- result.try(save_snapshot(db, session, selected))
  session_personas_sql.seed(db:, session:)
}

fn save_snapshot(
  db: sqlight.Connection,
  session: String,
  selected: Option(personas.Definition),
) -> Result(Nil, String) {
  session_personas_sql.bind_snapshot(
    db:,
    session:,
    snapshot: option.map(selected, fn(value) {
      personas.encode(value) |> json.to_string
    }),
    metadata: option.map(selected, fn(value) {
      personas.encode_metadata(personas.metadata(value)) |> json.to_string
    }),
  )
}

/// Record after appending the switch note, in the configuration transaction.
pub fn switch_in(
  db: sqlight.Connection,
  session: String,
  selected: Option(personas.Definition),
) -> Result(Nil, String) {
  use _ <- result.try(session_personas_sql.seed(db:, session:))
  use _ <- result.try(save_snapshot(db, session, selected))
  session_personas_sql.record_switch(db:, session:)
}

/// Restore the kept prefix's identity before discarding its future boundaries.
/// The caller has already archived the original session in this transaction.
pub fn rewind_in(
  db: sqlight.Connection,
  session: String,
  through: Int,
) -> Result(Bool, String) {
  use _ <- result.try(session_personas_sql.seed(db:, session:))
  use selected <- result.try(
    session_personas_sql.rewind_target(db:, session:, through:)
    |> albedo_sqlite.first(missing: "persona boundary not found"),
  )
  use _ <- result.try(session_personas_sql.restore_snapshot(
    db:,
    session:,
    snapshot: selected.snapshot,
    metadata: selected.metadata,
    increment: selected.changed,
  ))
  use _ <- result.try(session_personas_sql.delete_after(db:, session:, through:))
  Ok(selected.changed != 0)
}

/// Copy boundaries after the transcript prefix has its new sequence numbers.
/// Compacted-away boundaries collapse into the prefix's initial snapshot.
pub fn copy_at_in(
  db: sqlight.Connection,
  source: String,
  target: String,
  checkpoint: Int,
) -> Result(Nil, String) {
  use _ <- result.try(session_personas_sql.seed(db:, session: source))
  use _ <- result.try(session_personas_sql.copy_current(
    db:,
    source:,
    target:,
    checkpoint:,
  ))
  use _ <- result.try(session_personas_sql.copy_initial(
    db:,
    source:,
    target:,
    checkpoint:,
  ))
  session_personas_sql.copy_boundaries(db:, source:, target:, checkpoint:)
}
