import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import sqlight

/// Generated from src/albedo_ext_schedule/migrations/revision/sql/add_schedule_columns.sql
pub fn add_schedule_columns(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_schedule/migrations/revision/sql/add_schedule_columns.sql",
      #("schedules", [
        #(
          "revision",
          "ALTER TABLE schedules ADD COLUMN revision INTEGER NOT NULL DEFAULT 1;",
        ),
        #("created_at", "ALTER TABLE schedules ADD COLUMN created_at TEXT;"),
        #("updated_at", "ALTER TABLE schedules ADD COLUMN updated_at TEXT;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
