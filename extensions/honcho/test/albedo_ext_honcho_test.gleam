import albedo_ext_honcho/generated/sql/ledger_sql as sql
import albedo_ext_honcho/ledger
import albedo_sdk/follow
import gleam/dynamic/decode
import gleam/option.{None}
import gleeunit
import sqlight

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn rewind_trims_the_queue_and_preserves_remote_receipts_test() -> Nil {
  use db <- sqlight.with_connection(":memory:")
  let assert Ok(_) =
    sqlight.exec(
      "CREATE TABLE sessions(id TEXT PRIMARY KEY); INSERT INTO sessions VALUES('s')",
      db,
    )
  let assert Ok(_) = sql.initialise(db)
  let assert Ok(_) =
    sql.bind(
      db,
      "s",
      "grant",
      "endpoint",
      "workspace",
      "human",
      "assistant",
      "remote",
      0,
      0,
    )
  let assert Ok(_) = sql.enqueue(db, "s", 2, 0, "human", "kept", "one", None)
  let assert Ok(_) = sql.enqueue(db, "s", 4, 0, "human", "cut", "two", None)
  let assert Ok(_) = sql.record_receipt(db, "s", 3, 0, "sent", "accepted")

  let assert Ok(_) = ledger.follow(db, follow.Truncated("s", 2))
  let assert Ok([2]) =
    sqlight.query(
      "SELECT seq FROM honcho_outbox",
      db,
      [],
      decode.at([0], decode.int),
    )
  let assert Ok(["accepted"]) =
    sqlight.query(
      "SELECT receipt FROM honcho_receipts",
      db,
      [],
      decode.at([0], decode.string),
    )
  Nil
}
