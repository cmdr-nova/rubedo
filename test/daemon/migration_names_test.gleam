//// A home records a breaking migration by name alone, and a daemon refuses a
//// name it does not know.

import albedo/daemon/migrations
import albedo/daemon/registry
import albedo/harness/extensions
import albedo/harness/sdk/migration
import albedo_sqlite
import gleam/list
import gleeunit/should
import sqlight

/// Two migrations sharing a name, or a retired name declared again, would let
/// a build that ran only one of them open a home the other rewrote.
pub fn every_migration_name_is_declared_once_test() -> Nil {
  let names =
    registry.known_migrations(
      extensions.declared().extensions,
      migrations.retired,
    )
  list.unique(names) |> should.equal(names)
}

/// A build that dropped a migration, or the whole extension that declared
/// it, still opens a home that recorded it, through the retired list.
pub fn a_retired_name_is_known_test() -> Nil {
  let path = temporary_database()
  let assert Ok(db) = sqlight.open(path)
  let assert Ok(_) = migration.record(db, "removed_extension_rewrite")
  let assert Ok(_) = albedo_sqlite.close(db)
  migration.unknown(path, registry.known_migrations([], []))
  |> should.equal(Ok(["removed_extension_rewrite"]))
  migration.unknown(
    path,
    registry.known_migrations([], ["removed_extension_rewrite"]),
  )
  |> should.equal(Ok([]))
  cleanup(path)
}

@external(erlang, "albedo_runtime_test_support", "temporary_database")
fn temporary_database() -> String

@external(erlang, "albedo_runtime_test_support", "cleanup")
fn cleanup(path: String) -> Nil
