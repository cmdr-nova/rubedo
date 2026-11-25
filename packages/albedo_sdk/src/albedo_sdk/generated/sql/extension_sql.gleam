import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Generated from src/albedo_sdk/extension/sql/acquire_grant.sql
pub fn acquire_grant(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT OR IGNORE INTO session_extension_grants(session,name,token) SELECT session,name,lower(hex(randomblob(16))) FROM session_extensions WHERE session=@session AND name=@name AND enabled=1",
    on: db,
    with: [sqlight.text(session), sqlight.text(name)],
  )
}

/// Generated from src/albedo_sdk/extension/sql/create_session_extensions.sql
pub fn create_session_extensions(
  db db: sqlight.Connection,
) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_sdk/extension/sql/create_session_extensions.sql",
      "CREATE TABLE IF NOT EXISTS session_extensions (\n  session TEXT NOT NULL,\n  name TEXT NOT NULL,\n  enabled INTEGER NOT NULL CHECK(enabled IN (0,1)),\n  PRIMARY KEY(session,name)\n);\n\n-- A consumer binds to one uninterrupted explicit opt-in. The token is\n-- allocated on first use and disappears in the transaction that revokes it.\nCREATE TABLE IF NOT EXISTS session_extension_grants (\n  session TEXT NOT NULL,\n  name TEXT NOT NULL,\n  token TEXT NOT NULL,\n  PRIMARY KEY (session, name),\n  FOREIGN KEY (session, name) REFERENCES session_extensions(session, name)\n    ON DELETE CASCADE ON UPDATE CASCADE\n);\nCREATE TRIGGER IF NOT EXISTS session_extension_revoke\nAFTER UPDATE OF enabled ON session_extensions WHEN NEW.enabled=0\nBEGIN\n  DELETE FROM session_extension_grants WHERE session=NEW.session AND name=NEW.name;\nEND;",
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

/// Generated from src/albedo_sdk/extension/sql/grant.sql
pub fn grant(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT token FROM session_extension_grants WHERE session=@session AND name=@name",
    on: db,
    with: [sqlight.text(session), sqlight.text(name)],
    expecting: decode.field(0, decode.string, decode.success),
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
