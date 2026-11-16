//// What a SQLite connection reports about itself that sqlight does not
//// expose. A `sqlight.Connection` is esqlite's connection, so the binding
//// reads it directly.

import sqlight

/// Whether `connection` is outside every transaction and savepoint, SQLite's
/// autocommit mode.
@external(erlang, "esqlite3", "get_autocommit")
pub fn autocommit(connection: sqlight.Connection) -> Bool
