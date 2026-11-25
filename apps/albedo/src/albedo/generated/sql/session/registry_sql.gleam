import albedo_sqlite
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo/session/registry/sql/session_schema_exists.sql
pub fn session_schema_exists(
  db db: sqlight.Connection,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT COUNT(*) AS installed FROM sqlite_master WHERE name='sessions'",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}
