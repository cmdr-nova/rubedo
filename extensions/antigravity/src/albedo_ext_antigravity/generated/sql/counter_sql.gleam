import albedo_sqlite
import albedo_sqlite/marmot_script
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Shared return type for queries in this directory:
///   src/albedo_ext_antigravity/counter/sql/reserve.sql
pub type ReservationRow {
  ReservationRow(trajectory: String, index: Int)
}

fn reservation_row_decoder() -> decode.Decoder(ReservationRow) {
  use trajectory <- decode.field(0, decode.string)
  use index <- decode.field(1, decode.int)
  decode.success(ReservationRow(trajectory:, index:))
}

/// Generated from src/albedo_ext_antigravity/counter/sql/delete_session.sql
pub fn delete_session(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM antigravity_request_state WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_antigravity/counter/sql/initialise_schema.sql
pub fn initialise_schema(db db: sqlight.Connection) -> Result(Nil, String) {
  albedo_sqlite.exec(
    marmot_script.source(
      "src/albedo_ext_antigravity/counter/sql/initialise_schema.sql",
      "CREATE TABLE IF NOT EXISTS antigravity_request_state(session TEXT PRIMARY KEY,trajectory TEXT NOT NULL,next_request INTEGER NOT NULL CHECK(typeof(next_request)='integer' AND next_request>0));",
    ),
    on: db,
  )
}

/// Generated from src/albedo_ext_antigravity/counter/sql/reserve.sql
pub fn reserve(
  db db: sqlight.Connection,
  session session: Option(String),
  trajectory trajectory: String,
) -> Result(List(ReservationRow), String) {
  albedo_sqlite.rows(
    "INSERT INTO antigravity_request_state(session,trajectory,next_request) VALUES(@session,@trajectory,1) ON CONFLICT(session) DO UPDATE SET next_request=next_request+1 WHERE typeof(next_request)='integer' AND next_request>0 AND next_request<9223372036854775807 RETURNING trajectory,CAST(next_request-1 AS INTEGER) AS \"index!\"",
    on: db,
    with: [sqlight.nullable(sqlight.text, session), sqlight.text(trajectory)],
    expecting: reservation_row_decoder(),
  )
}
