import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_proxy/turns/sql/turns_named.sql
pub type TurnRow {
  TurnRow(token: String, state: BitArray)
}

fn turn_row_decoder() -> decode.Decoder(TurnRow) {
  use token <- decode.field(0, decode.string)
  use state <- decode.field(1, decode.bit_array)
  decode.success(TurnRow(token:, state:))
}

/// Generated from src/albedo_ext_proxy/turns/sql/delete_unused.sql
pub fn delete_unused(
  db db: sqlight.Connection,
  cutoff cutoff: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM proxy_turns WHERE last_used < @cutoff",
    on: db,
    with: [sqlight.int(cutoff)],
  )
}

/// Generated from src/albedo_ext_proxy/turns/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_proxy/turns/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS proxy_turns (\n  token TEXT PRIMARY KEY NOT NULL,\n  state BLOB NOT NULL,\n  last_used INTEGER NOT NULL\n);\nCREATE INDEX IF NOT EXISTS proxy_turns_last_used\n  ON proxy_turns(last_used);",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_proxy/turns/sql/insert_turn.sql
pub fn insert_turn(
  db db: sqlight.Connection,
  token token: String,
  state state: BitArray,
  now now: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO proxy_turns(token, state, last_used) VALUES(@token, @state, @now)",
    on: db,
    with: [sqlight.text(token), sqlight.blob(state), sqlight.int(now)],
  )
}

/// Generated from src/albedo_ext_proxy/turns/sql/touch_turns.sql
pub fn touch_turns(
  db db: sqlight.Connection,
  now now: Int,
  tokens tokens: String,
  stale stale: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE proxy_turns SET last_used = @now WHERE token IN (SELECT value FROM json_each(CAST(@tokens AS TEXT))) AND last_used < @stale",
    on: db,
    with: [sqlight.int(now), sqlight.text(tokens), sqlight.int(stale)],
  )
}

/// Generated from src/albedo_ext_proxy/turns/sql/turns_named.sql
pub fn turns_named(
  db db: sqlight.Connection,
  tokens tokens: String,
) -> Result(List(TurnRow), String) {
  albedo_sqlite.rows(
    "SELECT token, state FROM proxy_turns WHERE token IN (SELECT value FROM json_each(CAST(@tokens AS TEXT)))",
    on: db,
    with: [sqlight.text(tokens)],
    expecting: turn_row_decoder(),
  )
}
