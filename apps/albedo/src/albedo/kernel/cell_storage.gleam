//// The SQL the rest of the daemon runs on the cell journal's `cells` and
//// `cell_traces` tables: storage accounting, session deletion and image
//// release. The kernel's transfer declaration (`kernel/transfer`) and the storage report
//// also name these tables, so keep their SQL in step with this module.

import albedo_sdk/store
import gleam/dynamic/decode
import gleam/list
import gleam/result
import sqlight

/// `SELECT session, bytes` over every cell, one row per session.
/// `traces` is whether the `cell_traces` table exists.
pub fn bytes_by_session_query(traces traces: Bool) -> String {
  "SELECT c.session," <> bytes(traces) <> " GROUP BY c.session"
}

/// An SQL expression for the bytes one session's cells hold, where `session`
/// is the SQL for that session's id.
pub fn bytes_of_session(
  traces traces: Bool,
  session session: String,
) -> String {
  "(SELECT " <> bytes(traces) <> " WHERE c.session=" <> session <> ")"
}

fn bytes(traces: Bool) -> String {
  let #(join, trace) = case traces {
    True -> #(
      "LEFT JOIN cell_traces t ON t.id=c.id",
      "COALESCE(LENGTH(t.payload),0)",
    )
    False -> #("", "0")
  }
  "COALESCE(SUM(octet_length(c.source)+COALESCE(LENGTH(c.payload),0)+"
  <> trace
  <> "),0) FROM cells c "
  <> join
}

/// Removes a session's cells and their traces.
pub fn delete_session(
  db: sqlight.Connection,
  session: String,
) -> Result(Nil, String) {
  use _ <- result.try(
    store.run(
      db,
      "DELETE FROM cell_traces WHERE id IN (SELECT id FROM cells WHERE session=?)",
      [sqlight.text(session)],
    ),
  )
  store.run(db, "DELETE FROM cells WHERE session=?", [sqlight.text(session)])
}

/// Every cell payload that names a stored image, through `cells_images`; none
/// when the cells table has not been created.
pub fn image_payloads(
  db: sqlight.Connection,
) -> Result(List(BitArray), String) {
  use <- when_cells(db)
  store.rows(
    db,
    "SELECT payload FROM cells WHERE payload IS NOT NULL AND instr(payload,CAST('stored_data' AS BLOB))>0",
    [],
    decode.field(0, decode.bit_array, decode.success),
  )
}

fn when_cells(
  db: sqlight.Connection,
  read: fn() -> Result(List(a), String),
) -> Result(List(a), String) {
  use tables <- result.try(store.rows(
    db,
    "SELECT name FROM sqlite_master WHERE type='table' AND name='cells'",
    [],
    decode.field(0, decode.string, decode.success),
  ))
  case list.is_empty(tables) {
    True -> Ok([])
    False -> read()
  }
}

pub fn image_payloads_of(
  db: sqlight.Connection,
  session: String,
) -> Result(List(#(String, BitArray)), String) {
  use <- when_cells(db)
  store.rows(
    db,
    "SELECT id, payload FROM cells WHERE session=? AND payload IS NOT NULL AND instr(payload,CAST('stored_data' AS BLOB))>0",
    [sqlight.text(session)],
    {
      use cell_id <- decode.field(0, decode.string)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(#(cell_id, payload))
    },
  )
}

/// The finished cells of one tool call: the cell with this id and its nested
/// ones (`<id>-...`), as (cell id, payload).
pub fn payloads_of_call(
  db: sqlight.Connection,
  id: String,
) -> Result(List(#(String, BitArray)), String) {
  store.rows(
    db,
    // A range, not LIKE, so the primary key finds the nested cells.
    "SELECT id, payload FROM cells WHERE (id=? OR (id>=? AND id<?)) AND payload IS NOT NULL",
    [sqlight.text(id), sqlight.text(id <> "-"), sqlight.text(id <> ".")],
    {
      use cell_id <- decode.field(0, decode.string)
      use payload <- decode.field(1, decode.bit_array)
      decode.success(#(cell_id, payload))
    },
  )
}

pub fn write_payload(
  db: sqlight.Connection,
  id: String,
  payload: BitArray,
) -> Result(Nil, String) {
  store.run(db, "UPDATE cells SET payload=? WHERE id=?", [
    sqlight.blob(payload),
    sqlight.text(id),
  ])
}
