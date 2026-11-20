//// Whether a build without a storage migration can still read a home that
//// ran it, and the home's record of the ones it cannot.
////
//// Every core, kernel, and extension migration declares a `Compatibility`.
//// A breaking one is recorded in `breaking_migrations` before it writes, so
//// an interrupted run is recorded too. A daemon reads that record before it
//// opens storage and refuses a home that lists a breaking migration it does
//// not know (robot-docs/migrations.md, "Downgrades").

import albedo_file
import albedo_sdk/store
import albedo_sqlite
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process
import gleam/int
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
  case albedo_file.is_regular(database) {
    False -> Ok([])
    True -> read_waiting(database, 3, fn() { process.sleep(closing_wait_ms) })
  }
}

/// How long a read waits for another connection's close to finish before it
/// looks at the files again.
const closing_wait_ms = 20

/// Reads the record with the options the files call for, up to `attempts`
/// times, calling `wait` between attempts. The home lock keeps other daemons
/// out, not every process, and another program's last connection may be
/// closing while this reads. SQLite closes by checkpointing, deleting the
/// `-shm` index and then the log, so for a moment a log full of commits has
/// no index, and a log may vanish between choosing `readonly_shm=1` and
/// opening with it. Either is tried again once the files have settled. A log
/// that still has no index after every attempt was left by a crash and is
/// refused, since reading it would mean writing.
@internal
pub fn read_waiting(
  database: String,
  attempts: Int,
  wait: fn() -> Nil,
) -> Result(List(String), String) {
  let again = fn() {
    wait()
    read_waiting(database, attempts - 1, wait)
  }
  case read_only(database) {
    Error(_) if attempts > 1 -> again()
    Error(error) -> Error(error)
    Ok(options) -> {
      let read =
        alone(read_timeout_ms, fn() {
          use db <- result.try(open(database, options))
          let recorded = read_record(db)
          let _ = albedo_sqlite.close(db)
          recorded
        })
      case read, attempts > 1 && read_only(database) != Ok(options) {
        Error(_), True -> again()
        _, _ ->
          result.map_error(read, fn(error) {
            "reading " <> database <> options <> ": " <> error
          })
      }
    }
  }
}

/// Copies `database` whole to `backup`, then records `pending`: breaking
/// migrations this startup will run on the home for the first time. The
/// copy is one consistent snapshot from before any of them writes. Recording
/// them with it means a later startup does not copy the home again for the
/// same migrations, even one whose owner fails to install.
///
/// The copy holds secrets such as webhook signing keys, so its directory is
/// made 0700 and the copy 0600. It is written as `<backup>.partial` and
/// renamed into place only once complete; a failed or timed-out copy leaves
/// no file under `backup`, and its partial is removed.
pub fn back_up(
  database: String,
  pending: List(String),
  backup: String,
) -> Result(Nil, String) {
  let partial = backup <> partial_suffix
  albedo_file.ensure_parent(backup)
  use _ <- result.try(private(dirname(backup), 0o700))
  let copied =
    alone(backup_timeout_ms, fn() {
      use db <- result.try(open(database, "?mode=rw"))
      let done = {
        use _ <- result.try(store.exec(db, "PRAGMA busy_timeout=3000"))
        use _ <- result.try(
          store.run(db, "VACUUM INTO ?", [sqlight.text(partial)])
          |> result.map_error(fn(error) { "backup failed: " <> error }),
        )
        use _ <- result.try(private(partial, 0o600))
        use _ <- result.try(rename(partial, backup))
        store.transaction(db, fn() { list.try_each(pending, record(db, _)) })
      }
      let _ = albedo_sqlite.close(db)
      done
    })
  case copied {
    Ok(Nil) -> Ok(Nil)
    Error(reason) -> {
      albedo_file.delete(partial)
      Error(reason)
    }
  }
}

/// The suffix of a copy `back_up` has not finished.
pub const partial_suffix = ".partial"

/// How long the record's read may take before the check fails closed.
const read_timeout_ms = 30_000

/// How long a whole-home copy may take: a large home with screenshots in it
/// copies at disk speed.
const backup_timeout_ms = 1_800_000

fn private(path: String, mode: Int) -> Result(Nil, String) {
  case change_mode(path, mode) == ok() {
    True -> Ok(Nil)
    False -> Error("could not make " <> path <> " private")
  }
}

fn rename(from: String, to: String) -> Result(Nil, String) {
  case move(from, to) == ok() {
    True -> Ok(Nil)
    False -> Error("backup could not be put in place")
  }
}

fn ok() -> Dynamic {
  atom.to_dynamic(atom.create("ok"))
}

@external(erlang, "filename", "dirname")
fn dirname(path: String) -> String

@external(erlang, "file", "change_mode")
fn change_mode(path: String, mode: Int) -> Dynamic

@external(erlang, "file", "rename")
fn move(from: String, to: String) -> Dynamic

fn open(
  database: String,
  options: String,
) -> Result(sqlight.Connection, String) {
  sqlight.open("file:" <> uri.percent_encode(database) <> options)
  |> result.map_error(fn(error) { error.message })
}

/// Runs `use_home` in a process of its own and returns once that process is
/// gone. One that takes longer than `timeout_ms` is killed, and the check
/// fails. A connection left open makes SQLite refuse or reorder the daemon's
/// own writes to the same file. `use_home` closes its connection with
/// `albedo_sqlite.close`. A killed process's connection closes when the
/// process's exit frees it.
fn alone(
  timeout_ms: Int,
  use_home: fn() -> Result(a, String),
) -> Result(a, String) {
  let reply = process.new_subject()
  let worker = process.spawn_unlinked(fn() { process.send(reply, use_home()) })
  let gone = process.monitor(worker)
  let exited = fn() {
    process.new_selector()
    |> process.select_specific_monitor(gone, fn(_) { Nil })
    |> process.selector_receive_forever
  }
  case
    process.new_selector()
    |> process.select_map(reply, Some)
    |> process.select_specific_monitor(gone, fn(_) { None })
    |> process.selector_receive(timeout_ms)
  {
    Ok(Some(answer)) -> {
      exited()
      answer
    }
    Ok(None) -> Error("the process using the home's database exited")
    Error(Nil) -> {
      process.kill(worker)
      exited()
      Error(
        "the home's database did not answer within "
        <> int.to_string(timeout_ms / 1000)
        <> " s",
      )
    }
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
  let log = database <> "-wal"
  use logged <- result.try(case albedo_file.read_prefix(log, 1) {
    Ok(<<_, _:bits>>) -> Ok(True)
    Ok(_) -> Ok(False)
    // A log that is there but unreadable may hold the only copy of a record.
    Error(_) ->
      case exists(log) {
        False -> Ok(False)
        True -> Error(log <> " exists but cannot be read")
      }
  })
  case logged, albedo_file.is_regular(database <> "-shm") {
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
/// Whether anything is at `path`. Only `enoent` means nothing is: a path that
/// cannot even be looked up counts as there, so the check fails closed.
fn exists(path: String) -> Bool {
  case link_info(path) {
    Error(reason) -> reason != atom.to_dynamic(atom.create("enoent"))
    Ok(_) -> True
  }
}

@external(erlang, "file", "read_link_info")
fn link_info(path: String) -> Result(Dynamic, Dynamic)

pub fn refusal(names: List(String)) -> String {
  "This home was upgraded by a newer albedo ("
  <> string.join(names, ", ")
  <> "); update albedo or restore a backup."
}
