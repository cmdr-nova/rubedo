import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import sqlight

/// Generated from src/albedo_questions/migrations/settled_via/sql/add_settled_via.sql
pub fn add_settled_via(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_questions/migrations/settled_via/sql/add_settled_via.sql",
      #("question_sets", [
        #(
          "settled_via",
          "ALTER TABLE question_sets ADD COLUMN settled_via TEXT NOT NULL DEFAULT '';",
        ),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}
