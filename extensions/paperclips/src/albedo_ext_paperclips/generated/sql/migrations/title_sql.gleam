import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import sqlight

/// Generated from src/albedo_ext_paperclips/migrations/title/sql/add_title.sql
pub fn add_title(db db: sqlight.Connection) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_paperclips/migrations/title/sql/add_title.sql",
      #("paperclips", [
        #(
          "title",
          "ALTER TABLE paperclips ADD COLUMN title TEXT NOT NULL DEFAULT '';",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
