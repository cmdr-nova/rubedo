import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import sqlight

/// Generated from src/albedo_ext_paperclips/migrations/revision/sql/add_revision.sql
pub fn add_revision(db db: sqlight.Connection) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_paperclips/migrations/revision/sql/add_revision.sql",
      #("paperclips", [
        #(
          "revision",
          "ALTER TABLE paperclips ADD COLUMN revision INTEGER NOT NULL DEFAULT 1;",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
