//// Reconcile this daemon's durable grants when global extension defaults change.

import albedo_sdk/generated/sql/extension_sql
import albedo_sdk/store
import albedo_sqlite
import gleam/list
import gleam/result
import sqlight

pub fn reconcile(
  db: sqlight.Connection,
  enabled: fn(String) -> Bool,
) -> Result(Nil, String) {
  use names <- result.try(extension_sql.effective_grant_names(db))
  list.try_each(names, fn(name) { observe(db, name, enabled(name)) })
}

/// Session preparation normally only reads selection. Check for changed grant
/// defaults on a reader before contacting the writer to retire any tokens.
pub fn needs_reconciliation(
  db: sqlight.Connection,
  enabled: fn(String) -> Bool,
) -> Result(Bool, String) {
  use names <- result.try(extension_sql.effective_grant_names(db))
  use changes <- result.map(
    list.try_map(names, fn(name) { default_changed(db, name, enabled(name)) }),
  )
  list.contains(changes, True)
}

fn default_changed(
  db: sqlight.Connection,
  name: String,
  enabled: Bool,
) -> Result(Bool, String) {
  extension_sql.default_changed(
    db: db,
    name: name,
    enabled: enabled_int(enabled),
  )
  |> albedo_sqlite.first("Missing extension default state")
  |> result.map(fn(changed) { changed != 0 })
}

pub fn observe(
  db: sqlight.Connection,
  name: String,
  enabled: Bool,
) -> Result(Nil, String) {
  use changed <- result.try(default_changed(db, name, enabled))
  case changed {
    False -> Ok(Nil)
    True -> store.transaction(db, fn() { set_default(db, name, enabled) })
  }
}

pub fn set_default(
  db: sqlight.Connection,
  name: String,
  enabled: Bool,
) -> Result(Nil, String) {
  extension_sql.reconcile_default(
    db: db,
    name: name,
    enabled: enabled_int(enabled),
  )
}

fn enabled_int(enabled: Bool) -> Int {
  case enabled {
    True -> 1
    False -> 0
  }
}
