# albedo_sqlite

`albedo_sqlite` provides SQLite connection cleanup, read-only connection pools,
and WAL checkpoint workers around `sqlight`. Its modules handle each part:

- [`albedo_sqlite`](src/albedo_sqlite.gleam) exports `autocommit`, `close`, and
  `release`. A borrower releases its statements in the process that ran the
  queries before returning the connection.
- [`albedo_sqlite/readers`](src/albedo_sqlite/readers.gleam) exposes `Pool`,
  `start`, `run`, and `close` for queued read callbacks.
- [`albedo_sqlite/checkpoint`](src/albedo_sqlite/checkpoint.gleam) exposes
  `Checkpoint`, `start`, and `close` for passive WAL backfill on a separate
  connection.

See [the workspace packages reference](../../robot-docs/workspace-packages.md).
