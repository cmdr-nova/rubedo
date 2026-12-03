import albedo_sqlite
import albedo_sqlite/marmot_script
import albedo_sqlite/schema
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_notes/extension/sql/add_prefix_columns.sql
pub fn add_prefix_columns(
  db db: sqlight.Connection,
) -> Result(List(String), String) {
  let #(table, additions) =
    marmot_script.additions(
      "src/albedo_ext_notes/extension/sql/add_prefix_columns.sql",
      #("compaction_notes", [
        #("digest", "ALTER TABLE compaction_notes ADD COLUMN digest TEXT;"),
      ]),
    )
  schema.add_columns(on: db, table:, additions:)
}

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

/// Generated from src/albedo_ext_notes/extension/sql/has_notes_table.sql
pub fn has_notes_table(db db: sqlight.Connection) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='compaction_notes') AS INTEGER) AS present",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_ext_notes/extension/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_notes/extension/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS compaction_notes(session TEXT PRIMARY KEY,users INTEGER NOT NULL CHECK(users >= 0),fingerprint TEXT NOT NULL,digest TEXT,text TEXT NOT NULL);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_notes/extension/sql/load.sql
pub type LoadRow {
  LoadRow(users: Int, fingerprint: String, digest: Option(String), text: String)
}

/// Generated from src/albedo_ext_notes/extension/sql/load.sql
pub fn load(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(LoadRow), String) {
  albedo_sqlite.rows(
    "SELECT users,fingerprint,digest,text FROM compaction_notes WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use users <- decode.field(0, decode.int)
      use fingerprint <- decode.field(1, decode.string)
      use digest <- decode.field(2, decode.optional(decode.string))
      use text <- decode.field(3, decode.string)
      decode.success(LoadRow(users:, fingerprint:, digest:, text:))
    },
  )
}

/// Generated from src/albedo_ext_notes/extension/sql/save.sql
pub fn save(
  db db: sqlight.Connection,
  session session: Option(String),
  users users: Int,
  fingerprint fingerprint: String,
  digest digest: Option(String),
  text text: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO compaction_notes(session,users,fingerprint,digest,text) VALUES(@session,@users,@fingerprint,@digest,@text) ON CONFLICT(session) DO UPDATE SET users=excluded.users,fingerprint=excluded.fingerprint,digest=excluded.digest,text=excluded.text",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, session),
      sqlight.int(users),
      sqlight.text(fingerprint),
      sqlight.nullable(sqlight.text, digest),
      sqlight.text(text),
    ],
  )
}
