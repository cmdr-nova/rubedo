import albedo_sqlite
import albedo_sqlite/marmot_script
import sqlight

/// Generated from src/albedo_ext_paperclips/migrations/scope/sql/drop_old_cwd_index.sql
pub fn drop_old_cwd_index(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_paperclips/migrations/scope/sql/drop_old_cwd_index.sql",
      "DROP INDEX IF EXISTS paperclips_cwd",
    ),
    on: db,
  )
}
