//// What a SQLite connection reports about itself that sqlight does not
//// expose, and a close that is complete when it returns. A
//// `sqlight.Connection` is esqlite's connection, so the binding reads it
//// directly.

import sqlight

/// Whether `connection` is outside every transaction and savepoint, SQLite's
/// autocommit mode.
@external(erlang, "esqlite3", "get_autocommit")
pub fn autocommit(connection: sqlight.Connection) -> Bool

/// Closes `connection` before it returns. Call it from the process that ran
/// the connection's queries, and use it instead of `sqlight.close`.
///
/// esqlite finalizes a statement only when the garbage collector frees its
/// term, and `sqlight.query` leaves every statement to it. `sqlight.close`
/// calls `sqlite3_close_v2`, which keeps a connection with a statement not
/// yet finalized open until that statement is. The connection's file
/// handles and locks stay open meanwhile. If it is the database's last
/// connection, its checkpoint and its removal of the `-shm` and then the
/// `-wal` file run whenever a later collection or the process's exit frees
/// the statement. A reader of the files at that moment can find a log that
/// holds commits but has no index.
///
/// A full collection of the calling process first frees each statement it
/// no longer references, so the close happens here. A statement the caller
/// still holds keeps the connection open, as before. sqlight never hands
/// one out.
pub fn close(connection: sqlight.Connection) -> Result(Nil, sqlight.Error) {
  let _ = garbage_collect()
  sqlight.close(connection)
}

@external(erlang, "erlang", "garbage_collect")
fn garbage_collect() -> Bool
