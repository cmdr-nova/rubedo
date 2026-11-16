//// Whether a build without a storage migration can still read a home that
//// ran it, and the home's record of the ones it cannot.
////
//// Every core, kernel, and extension migration declares a `Compatibility`.
//// A breaking one is recorded in `breaking_migrations` before it writes, so
//// an interrupted run is recorded too. A daemon reads that record before it
//// opens storage and refuses a home that lists a breaking migration it does
//// not know (robot-docs/migrations.md, "Downgrades").

import albedo/harness/sdk/file
import albedo/harness/sdk/store
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/uri
import sqlight

/// What a build that lacks a migration makes of a home that ran it.
pub type Compatibility {
  /// It reads the home correctly: a new table or index, a nullable or
  /// defaulted column, or a backfill of one of those. Nothing is recorded,
  /// and a rollback is never refused.
  Additive
  /// It would misread or lose data: rows moved to another table, a column
  /// renamed, dropped, or given a new meaning, or values rewritten into a new
  /// format. The home records the migration, and a build that does not know
  /// its name refuses to start there.
  Breaking
}

/// Runs `run`, first recording `name` when it is breaking. The record
/// commits before `run` writes, so a home a breaking migration only partly
/// rewrote is still refused by a build that lacks it.
pub fn apply(
  ledger: store.Store,
  name: String,
  compatibility: Compatibility,
  run: fn() -> Result(a, String),
) -> Result(a, String) {
  use _ <- result.try(case compatibility {
    Additive -> Ok(Nil)
    Breaking -> store.query(ledger, record(_, name))
  })
  run()
}

/// Records that this home ran breaking migration `name`, creating the record
/// on first use. Idempotent, so a migration that runs at every startup
/// records itself at every startup.
pub fn record(db: sqlight.Connection, name: String) -> Result(Nil, String) {
  use _ <- result.try(store.exec(
    db,
    "CREATE TABLE IF NOT EXISTS breaking_migrations(name TEXT PRIMARY KEY,recorded_at INTEGER NOT NULL)",
  ))
  store.run(
    db,
    "INSERT OR IGNORE INTO breaking_migrations(name,recorded_at) VALUES(?,unixepoch())",
    [sqlight.text(name)],
  )
}

/// The breaking migrations `database` records whose names are not in
/// `known`, sorted. A missing file is a new home.
pub fn unknown(
  database: String,
  known: List(String),
) -> Result(List(String), String) {
  use recorded <- result.map(recorded(database))
  list.filter(recorded, fn(name) { !list.contains(known, name) })
}

/// The breaking migrations `database` records, sorted, read without writing
/// any of its files. A missing file is a new home.
pub fn recorded(database: String) -> Result(List(String), String) {
  case file.is_regular(database) {
    False -> Ok([])
    True -> {
      use options <- result.try(read_only(database))
      alone(fn() {
        use db <- result.try(open(database, options))
        let recorded = read_record(db)
        let _ = sqlight.close(db)
        recorded
      })
    }
  }
}

/// Copies `database` whole to `backup`, then records `pending`: breaking
/// migrations this startup will run on the home for the first time. The
/// copy is one consistent snapshot from before any of them writes. Recording
/// them with it means a later startup does not copy the home again for the
/// same migrations, even one whose owner fails to install.
pub fn back_up(
  database: String,
  pending: List(String),
  backup: String,
) -> Result(Nil, String) {
  file.ensure_parent(backup)
  alone(fn() {
    use db <- result.try(open(database, "?mode=rw"))
    let done = {
      use _ <- result.try(store.exec(db, "PRAGMA busy_timeout=3000"))
      use _ <- result.try(
        store.run(db, "VACUUM INTO ?", [sqlight.text(backup)])
        |> result.map_error(fn(error) { "backup failed: " <> error }),
      )
      store.transaction(db, fn() { list.try_each(pending, record(db, _)) })
    }
    let _ = sqlight.close(db)
    done
  })
}

fn open(
  database: String,
  options: String,
) -> Result(sqlight.Connection, String) {
  sqlight.open("file:" <> uri.percent_encode(database) <> options)
  |> result.map_error(fn(error) { error.message })
}

/// Runs `use_home` in a process of its own and returns once that process is
/// gone. Closing a connection with statements not yet garbage collected
/// leaves it open until they are, and a connection left open makes SQLite
/// refuse or reorder the daemon's own writes to the same file. A process's
/// statements go with it.
fn alone(use_home: fn() -> Result(a, String)) -> Result(a, String) {
  let reply = process.new_subject()
  let reader = process.spawn_unlinked(fn() { process.send(reply, use_home()) })
  let gone = process.monitor(reader)
  let exited = fn() {
    process.new_selector()
    |> process.select_specific_monitor(gone, fn(_) { Nil })
    |> process.selector_receive_forever
  }
  case
    process.new_selector()
    |> process.select_map(reply, Some)
    |> process.select_specific_monitor(gone, fn(_) { None })
    |> process.selector_receive_forever
  {
    Some(answer) -> {
      exited()
      answer
    }
    None -> Error("the process reading the migration record exited")
  }
}

/// URI options that read `database` with every committed change and write
/// none of its files. Closing a read-write connection checkpoints the
/// write-ahead log and deletes it, and even `mode=ro` creates missing
/// sidecars or rebuilds the shared-memory index.
///
/// - No log, or an empty one: everything committed is in the main file, and
///   `immutable=1` reads it without creating a log or index beside it. Only
///   here, since it ignores a log. The home lock keeps another daemon from
///   writing one meanwhile.
/// - A log and its index, as a stopped or crashed daemon leaves them:
///   `readonly_shm=1` reads both, the log's commits included, unchanged.
/// - A log with commits but no index: SQLite cannot read the log without
///   writing an index, so the check fails rather than miss a record there.
fn read_only(database: String) -> Result(String, String) {
  let logged = case file.read_prefix(database <> "-wal", 1) {
    Ok(<<_, _:bits>>) -> True
    _ -> False
  }
  case logged, file.is_regular(database <> "-shm") {
    False, _ -> Ok("?mode=ro&immutable=1")
    True, True -> Ok("?mode=ro&readonly_shm=1")
    True, False ->
      Error(
        database
        <> "-wal holds commits but its -shm index is missing; it cannot be read without writing",
      )
  }
}

fn read_record(db: sqlight.Connection) -> Result(List(String), String) {
  use _ <- result.try(store.exec(db, "PRAGMA busy_timeout=3000"))
  use tables <- result.try(store.rows(
    db,
    "SELECT 1 FROM sqlite_master WHERE type='table' AND name='breaking_migrations'",
    [],
    decode.success(Nil),
  ))
  case tables {
    [] -> Ok([])
    _ ->
      store.rows(
        db,
        "SELECT name FROM breaking_migrations ORDER BY name",
        [],
        decode.field(0, decode.string, decode.success),
      )
  }
}

/// What a daemon says when it refuses a home for `names`.
pub fn refusal(names: List(String)) -> String {
  "This home was upgraded by a newer albedo ("
  <> string.join(names, ", ")
  <> "); update albedo or restore a backup."
}
