import albedo/harness/sdk/ids
import albedo/harness/sdk/storage
import gleam/dynamic/decode
import gleam/result
import sqlight

const schema =
  "CREATE TABLE IF NOT EXISTS antigravity_request_state(session TEXT PRIMARY KEY,trajectory TEXT NOT NULL,next_request INTEGER NOT NULL CHECK(typeof(next_request)='integer' AND next_request>0));"

pub type Reservation {
  Reservation(trajectory: String, index: Int)
}

/// The table Antigravity keeps: each session's request counter.
pub const tables = ["antigravity_request_state"]

pub fn initialise(scope: storage.Storage) -> Result(Nil, String) {
  storage.query(scope, storage.exec(_, schema))
}

pub fn clean(db: sqlight.Connection, session: String) -> Result(Nil, String) {
  storage.forget_session(db, ["antigravity_request_state"], session)
}

/// commits before sending so failures leave gaps instead of reusing ids.
/// call outside any enclosing store transaction.
pub fn reserve(
  scope: storage.Storage,
  session: String,
) -> Result(Reservation, String) {
  let trajectory = ids.seeded_uuid(ids.random_hex(16))
  storage.query(scope, fn(db) {
    storage.one(
      db,
      "INSERT INTO antigravity_request_state(session,trajectory,next_request) VALUES(?,?,1) ON CONFLICT(session) DO UPDATE SET next_request=next_request+1 WHERE typeof(next_request)='integer' AND next_request>0 AND next_request<9223372036854775807 RETURNING trajectory,next_request-1",
      [sqlight.text(session), sqlight.text(trajectory)],
      {
        use trajectory <- decode.field(0, decode.string)
        use index <- decode.field(1, decode.int)
        decode.success(Reservation(trajectory, index))
      },
      "the request counter is invalid or exhausted",
    )
  })
  |> result.map_error(fn(error) {
    "cannot reserve an Antigravity request index: " <> error
  })
}
