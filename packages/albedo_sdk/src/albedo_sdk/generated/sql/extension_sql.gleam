import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo_sdk/extension/sql/create_session_extensions.sql
pub fn create_session_extensions(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/extension/sql/create_session_extensions.sql",
      "CREATE TABLE IF NOT EXISTS session_extensions (\n  session TEXT NOT NULL,\n  name TEXT NOT NULL,\n  enabled INTEGER NOT NULL CHECK(enabled IN (0,1)),\n  PRIMARY KEY(session,name)\n);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_sdk/extension/sql/delete_former_session_choices.sql
pub fn delete_former_session_choices(
  db db: sqlight.Connection,
  former former: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_extensions WHERE name = @former",
    on: db,
    with: [sqlight.text(former)],
  )
}

/// Generated from src/albedo_sdk/extension/sql/rename_session_choices.sql
pub fn rename_session_choices(
  db db: sqlight.Connection,
  new_name new_name: String,
  former former: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "UPDATE OR IGNORE session_extensions SET name = @new_name WHERE name = @former RETURNING session",
    on: db,
    with: [sqlight.text(new_name), sqlight.text(former)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}
