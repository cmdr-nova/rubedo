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
import gleam/list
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
/// `known`, sorted. It only reads: a missing file is a new home, and
/// `mode=rw` opens an existing file without creating one.
pub fn unknown(
  database: String,
  known: List(String),
) -> Result(List(String), String) {
  case file.is_regular(database) {
    False -> Ok([])
    True -> {
      use db <- result.try(
        sqlight.open("file:" <> uri.percent_encode(database) <> "?mode=rw")
        |> result.map_error(fn(error) { error.message }),
      )
      let recorded = recorded(db)
      let _ = sqlight.close(db)
      use recorded <- result.map(recorded)
      list.filter(recorded, fn(name) { !list.contains(known, name) })
    }
  }
}

fn recorded(db: sqlight.Connection) -> Result(List(String), String) {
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
