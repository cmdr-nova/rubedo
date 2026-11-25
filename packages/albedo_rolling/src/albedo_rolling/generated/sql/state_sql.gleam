import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_rolling/state/sql/delete_session.sql
pub fn delete_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM rolling_compaction_state WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_rolling/state/sql/has_rolling_table.sql
pub fn has_rolling_table(
  db db: sqlight.Connection,
) -> Result(List(Int), String) {
  albedo_sqlite.rows(
    "SELECT CAST(EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='rolling_compaction_state') AS INTEGER) AS present",
    on: db,
    with: [],
    expecting: decode.field(0, decode.int, decode.success),
  )
}

/// Generated from src/albedo_rolling/state/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_rolling/state/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS rolling_compaction_state(session TEXT PRIMARY KEY,summary TEXT NOT NULL,cutoff_count INTEGER NOT NULL CHECK(cutoff_count >= 0),source_hash TEXT NOT NULL);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_rolling/state/sql/load_state.sql
pub type LoadStateRow {
  LoadStateRow(summary: String, cutoff_count: Int, source_hash: String)
}

/// Generated from src/albedo_rolling/state/sql/load_state.sql
pub fn load_state(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(LoadStateRow), String) {
  albedo_sqlite.rows(
    "SELECT summary,cutoff_count,source_hash FROM rolling_compaction_state WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use summary <- decode.field(0, decode.string)
      use cutoff_count <- decode.field(1, decode.int)
      use source_hash <- decode.field(2, decode.string)
      decode.success(LoadStateRow(summary:, cutoff_count:, source_hash:))
    },
  )
}

/// Generated from src/albedo_rolling/state/sql/save_state.sql
pub fn save_state(
  db db: sqlight.Connection,
  session session: Option(String),
  summary summary: String,
  users users: Int,
  source_hash source_hash: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO rolling_compaction_state(session,summary,cutoff_count,source_hash) VALUES(@session,@summary,@users,@source_hash) ON CONFLICT(session) DO UPDATE SET summary=excluded.summary,cutoff_count=excluded.cutoff_count,source_hash=excluded.source_hash",
    on: db,
    with: [
      sqlight.nullable(sqlight.text, session),
      sqlight.text(summary),
      sqlight.int(users),
      sqlight.text(source_hash),
    ],
  )
}
