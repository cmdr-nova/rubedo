import albedo_sqlite
import albedo_sqlite/marmot_script
import sqlight

/// Generated from src/albedo_ext_paperclips/migrations/session/sql/create_session_index.sql
pub fn create_session_index(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_paperclips/migrations/session/sql/create_session_index.sql",
      "CREATE INDEX IF NOT EXISTS paperclips_session ON paperclips(session);",
    ),
    on: db,
  )
}
