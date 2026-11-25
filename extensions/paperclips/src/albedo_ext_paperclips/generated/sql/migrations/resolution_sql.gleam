import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import sqlight

/// Generated from src/albedo_ext_paperclips/migrations/resolution/sql/add_resolution_columns.sql
pub fn add_resolution_columns(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_paperclips/migrations/resolution/sql/add_resolution_columns.sql",
      #("paperclips", [
        #(
          "resolution",
          "ALTER TABLE paperclips ADD COLUMN resolution TEXT NOT NULL DEFAULT '';",
        ),
        #("resolved_by", "ALTER TABLE paperclips ADD COLUMN resolved_by TEXT;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
