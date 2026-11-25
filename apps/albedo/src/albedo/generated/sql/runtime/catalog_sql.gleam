import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/runtime/catalog/sql/session_config_revision.sql
pub type SessionConfigRevisionRow {
  SessionConfigRevisionRow(cwd: String, config_revision: Int)
}

/// Generated from src/albedo/runtime/catalog/sql/session_config_revision.sql
pub fn session_config_revision(
  db db: sqlight.Connection,
  id id: String,
) -> Result(List(SessionConfigRevisionRow), String) {
  albedo_sqlite.rows(
    "SELECT cwd,config_revision FROM sessions WHERE id=?",
    on: db,
    with: [sqlight.text(id)],
    expecting: {
      use cwd <- decode.field(0, decode.string)
      use config_revision <- decode.field(1, decode.int)
      decode.success(SessionConfigRevisionRow(cwd:, config_revision:))
    },
  )
}
