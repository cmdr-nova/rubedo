import albedo_sqlite
import sqlight

/// Generated from src/albedo_sqlite/backup/sql/vacuum_into.sql
pub fn vacuum_into(
  db db: sqlight.Connection,
  path path: String,
) -> Result(Nil, String) {
  albedo_sqlite.run("VACUUM INTO @path", on: db, with: [sqlight.text(path)])
}
