//// An extension can read pinned metadata with session authority.

import albedo_sdk/personas
import albedo_sdk/storage
import gleam/option.{type Option}
import gleam/result

/// Read pinned metadata under the extension handle's session authority.
pub fn read_metadata_for(
  db: storage.Storage,
  session: String,
) -> Result(Option(personas.Metadata), String) {
  use _ <- result.try(storage.permit_session(
    db,
    "albedo_sdk/session_persona",
    "read_metadata_for",
    session,
  ))
  let rows = storage.core(db).sessions
  storage.snapshot(db, rows.persona_metadata(_, session))
}
