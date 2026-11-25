import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_notes/extension/sql/delete_session.sql
pub fn delete_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM compaction_notes WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_notes/extension/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_notes/extension/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS compaction_notes(session TEXT PRIMARY KEY,users INTEGER NOT NULL CHECK(users >= 0),fingerprint TEXT NOT NULL,text TEXT NOT NULL);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_notes/extension/sql/load.sql
pub type LoadRow {
  LoadRow(users: Int, fingerprint: String, text: String)
}

/// Generated from src/albedo_ext_notes/extension/sql/load.sql
pub fn load(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(LoadRow), String) {
  albedo_sqlite.rows(
    "SELECT users,fingerprint,text FROM compaction_notes WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use users <- decode.field(0, decode.int)
      use fingerprint <- decode.field(1, decode.string)
      use text <- decode.field(2, decode.string)
      decode.success(LoadRow(users:, fingerprint:, text:))
    },
  )
}

/// Generated from src/albedo_ext_notes/extension/sql/save.sql
pub fn save(
  db db: sqlight.Connection,
  session session: Option(String),
  users users: Int,
  fingerprint fingerprint: String,
  text text: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO compaction_notes(session,users,fingerprint,text) VALUES(@session,@users,@fingerprint,@text) ON CONFLICT(session) DO UPDATE SET users=excluded.users,fingerprint=excluded.fingerprint,text=excluded.text",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, session),
      sqlight.int(users),
      sqlight.text(fingerprint),
      sqlight.text(text),
    ],
  )
}
