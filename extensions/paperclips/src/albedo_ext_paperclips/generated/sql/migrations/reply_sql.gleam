import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import sqlight

/// Generated from src/albedo_ext_paperclips/migrations/reply/sql/add_reply.sql
pub fn add_reply(db db: sqlight.Connection) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_paperclips/migrations/reply/sql/add_reply.sql",
      #("paperclips", [
        #(
          "reply",
          "ALTER TABLE paperclips ADD COLUMN reply TEXT NOT NULL DEFAULT '';",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
