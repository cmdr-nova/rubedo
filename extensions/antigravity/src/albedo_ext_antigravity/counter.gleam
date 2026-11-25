import albedo_bytes/ids
import albedo_ext_antigravity/generated/sql/counter_sql
import albedo_sdk/storage
import albedo_sqlite
import gleam/option.{Some}
import gleam/result

pub type Reservation =
  counter_sql.ReservationRow

/// The table Antigravity keeps: each session's request counter.
pub const tables = ["antigravity_request_state"]

/// commits before sending so failures leave gaps instead of reusing ids.
/// call outside any enclosing store transaction.
pub fn reserve(
  scope: storage.Storage,
  session: String,
) -> Result(Reservation, String) {
  let trajectory = ids.seeded_uuid(ids.random_hex(16))
  storage.query(scope, counter_sql.reserve(
    db: _,
    session: Some(session),
    trajectory: trajectory,
  ))
  |> albedo_sqlite.first(missing: "the request counter is invalid or exhausted")
  |> result.map_error(fn(error) {
    "cannot reserve an Antigravity request index: " <> error
  })
}
