import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo/session/session_persona/sql/bind_snapshot.sql
pub fn bind_snapshot(
  db db: sqlight.Connection,
  snapshot snapshot: Option(String),
  metadata metadata: Option(String),
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET persona_snapshot = :snapshot, persona_metadata = :metadata WHERE id = :session",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, snapshot),
      sqlight.nullable(sqlight.text, metadata),
      sqlight.text(session),
    ],
  )
}

/// Generated from src/albedo/session/session_persona/sql/copy_snapshot.sql
pub fn copy_snapshot(
  db db: sqlight.Connection,
  source source: String,
  target target: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE sessions SET (persona_snapshot, persona_metadata) = ( SELECT persona_snapshot, persona_metadata FROM sessions WHERE id = :source ) WHERE id = :target",
    on: db,
    with: [sqlight.text(source), sqlight.text(target)],
  )
}

/// Generated from src/albedo/session/session_persona/sql/read_metadata.sql
pub fn read_metadata(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Option(String)), String) {
  albedo_sqlite.rows(
    "SELECT persona_metadata FROM sessions WHERE id = :session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.optional(decode.string), decode.success),
  )
}

/// Generated from src/albedo/session/session_persona/sql/read_snapshot.sql
pub fn read_snapshot(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(Option(String)), String) {
  albedo_sqlite.rows(
    "SELECT persona_snapshot FROM sessions WHERE id = :session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.optional(decode.string), decode.success),
  )
}
