import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_hooks/session/sql/list.sql
pub type SessionHookRow {
  SessionHookRow(name: String, event: String, matcher: String, source: String)
}

fn session_hook_row_decoder() -> decode.Decoder(SessionHookRow) {
  use name <- decode.field(0, decode.string)
  use event <- decode.field(1, decode.string)
  use matcher <- decode.field(2, decode.string)
  use source <- decode.field(3, decode.string)
  decode.success(SessionHookRow(name:, event:, matcher:, source:))
}

/// Generated from src/albedo_ext_hooks/session/sql/clear.sql
pub fn clear(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM session_hooks WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_hooks/session/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_hooks/session/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS session_hooks (\n session TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,\n name TEXT NOT NULL,\n event TEXT NOT NULL,\n matcher TEXT NOT NULL DEFAULT '',\n source TEXT NOT NULL,\n PRIMARY KEY(session, name)\n) WITHOUT ROWID;",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_hooks/session/sql/list.sql
pub fn list(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(SessionHookRow), String) {
  albedo_sqlite.rows(
    "SELECT name,event,matcher,source FROM session_hooks WHERE session=@session ORDER BY name LIMIT 64",
    on: db,
    with: [sqlight.text(session)],
    expecting: session_hook_row_decoder(),
  )
}

/// Generated from src/albedo_ext_hooks/session/sql/remove.sql
pub fn remove(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "DELETE FROM session_hooks WHERE session=@session AND name=@name RETURNING name",
    on: db,
    with: [sqlight.text(session), sqlight.text(name)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_hooks/session/sql/set.sql
pub fn set(
  db db: sqlight.Connection,
  session session: String,
  name name: String,
  event event: String,
  matcher matcher: String,
  source source: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO session_hooks(session,name,event,matcher,source) VALUES(@session,@name,@event,@matcher,@source) ON CONFLICT(session,name) DO UPDATE SET event=excluded.event,matcher=excluded.matcher,source=excluded.source",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(name),
      sqlight.text(event),
      sqlight.text(matcher),
      sqlight.text(source),
    ],
  )
}
