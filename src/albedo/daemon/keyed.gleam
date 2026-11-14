//// Typed access to the shared `albedo_registry` tables the daemon keeps by
//// key: live session actors, the registry's runtime host, session command
//// state, session inboxes, and the coordinator handler. Each table's payload
//// contract belongs to the module that names the table.
////
//// `albedo_registry` stays Erlang because ETS has no Gleam library and the
//// SDK and other layers share its tables.

import albedo/harness/sdk/protect
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom

/// Store `value` under `key`, creating the table on first use.
@external(erlang, "albedo_registry", "register")
pub fn register(table: table, key: key, value: value) -> Nil

/// Remove `key`. A missing table or key is not an error.
@external(erlang, "albedo_registry", "forget")
pub fn forget(table: table, key: key) -> Nil

/// The value under `key`, or `Error(Nil)` when the table or the key is gone.
/// The caller states the type the table's owner stored.
pub fn lookup(table: table, key: key) -> Result(value, Nil) {
  let found = registry_lookup(table, key)
  case found == atom.to_dynamic(atom.create("undefined")) {
    True -> Error(Nil)
    False -> Ok(element(2, found))
  }
}

/// Run the closure registered under `key`. Answer `missing` when nothing is
/// registered and `crashed` when the closure raises. Callers run outside the
/// owning actor, so a dead closure must still produce an answer.
pub fn call(
  table: table,
  key: key,
  run: fn(handler) -> answer,
  missing missing: answer,
  crashed crashed: answer,
) -> answer {
  case lookup(table, key) {
    Error(Nil) -> missing
    Ok(handler) ->
      case protect.attempt(fn() { run(handler) }) {
        Ok(answer) -> answer
        Error(_) -> crashed
      }
  }
}

/// `{ok, Value}`, or `undefined` when the table or the entry is gone.
@external(erlang, "albedo_registry", "lookup")
fn registry_lookup(table: table, key: key) -> Dynamic

@external(erlang, "erlang", "element")
fn element(index: Int, tuple: Dynamic) -> a
