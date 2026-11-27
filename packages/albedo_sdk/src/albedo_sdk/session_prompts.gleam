//// Read immutable prompt snapshots under the handle's session authority.

import albedo_sdk/prompts
import albedo_sdk/session_info.{type PromptSnapshot}
import albedo_sdk/storage
import gleam/option.{type Option}
import gleam/result

/// Read bounded descriptive metadata for a session's pinned prompt values.
pub fn read_metadata_for(
  db: storage.Storage,
  session: String,
) -> Result(Option(prompts.Metadata), String) {
  use _ <- result.try(storage.permit_session(
    db,
    "albedo_sdk/session_prompts",
    "read_metadata_for",
    session,
  ))
  let rows = storage.core(db).sessions
  storage.snapshot(db, rows.prompts_metadata(_, session))
}

/// Read the full immutable prompt values and display identity for a session.
pub fn read_for(
  db: storage.Storage,
  session: String,
) -> Result(Option(PromptSnapshot), String) {
  use _ <- result.try(storage.permit_session(
    db,
    "albedo_sdk/session_prompts",
    "read_for",
    session,
  ))
  let rows = storage.core(db).sessions
  storage.snapshot(db, rows.prompt_snapshot(_, session))
}

/// Read the immutable assistant display identity for a session.
pub fn read_assistant_name_for(
  db: storage.Storage,
  session: String,
) -> Result(Option(String), String) {
  use _ <- result.try(storage.permit_session(
    db,
    "albedo_sdk/session_prompts",
    "read_assistant_name_for",
    session,
  ))
  let rows = storage.core(db).sessions
  storage.snapshot(db, rows.assistant_name(_, session))
}
