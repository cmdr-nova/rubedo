//// A home records a breaking migration by name alone, and a daemon refuses a
//// name it does not know, so two migrations sharing a name would let a build
//// that ran only one of them open a home the other rewrote.

import albedo/daemon/registry
import albedo/harness/extensions
import gleam/list
import gleeunit/should

pub fn every_migration_name_is_declared_once_test() -> Nil {
  let names = registry.known_migrations(extensions.declared().extensions)
  list.unique(names) |> should.equal(names)
}
