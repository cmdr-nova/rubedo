import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import sqlight

/// Generated from src/albedo_ext_work/migrations/cwd/sql/add_cwd.sql
pub fn add_cwd(db db: sqlight.Connection) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_work/migrations/cwd/sql/add_cwd.sql",
      #("work", [
        #(
          "cwd",
          "ALTER TABLE work ADD COLUMN cwd TEXT NOT NULL DEFAULT '__albedo_legacy__';",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

/// Generated from src/albedo_ext_work/migrations/cwd/sql/create_work_cwd_index.sql
pub fn create_work_cwd_index(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_work/migrations/cwd/sql/create_work_cwd_index.sql",
      "CREATE INDEX IF NOT EXISTS work_cwd_id ON work(cwd,id);\nCREATE INDEX IF NOT EXISTS work_active_cwd_id ON work(cwd,id) WHERE status='active';",
    ),
    on: db,
  )
}
