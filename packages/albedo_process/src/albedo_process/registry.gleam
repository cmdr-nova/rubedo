//// Keyed values in named ETS tables that outlive every caller.
////
//// A `Registry(key, value)` names one public ETS `set`, created with
//// `read_concurrency`, under the atom its owner chooses. Name the table after
//// the owning module, since every table shares the VM's one namespace of
//// table names. The first `register` that finds no table starts an unlinked
//// owner that creates it and idles for the VM's lifetime, as `once` and
//// `subscriptions` do. A creator that loses the race acknowledges the
//// winner's table and exits. A killed owner takes its table and every entry
//// with it; reads then find nothing, and the next `register` creates the
//// table again.
////
//// The handle fixes the key and value types, so build it in the one module
//// that owns the table. That module may also run its own ETS operations on
//// the table, such as a compare-and-delete, under the same name.

import albedo_process/internal/table
import albedo_protect
import gleam/erlang/atom.{type Atom}

/// A keyed table of `value`s, the ETS table named by its atom.
pub opaque type Registry(key, value) {
  Registry(table: Atom)
}

/// The registry kept in the ETS table `table`.
pub fn new(table: Atom) -> Registry(key, value) {
  Registry(table)
}

/// Stores `value` under `key`, replacing any value there, and creates the
/// table when there is none.
pub fn register(registry: Registry(key, value), key: key, value: value) -> Nil {
  let name = registry.table
  table.ensure(name, fn() {
    ets_new(name, [Public, NamedTable, ReadConcurrency(True)])
  })
  case table.unless_missing(fn() { insert(name, #(key, value)) }, False) {
    True -> Nil
    // The table vanished between creating and inserting.
    False -> register(registry, key, value)
  }
}

/// Removes `key`. A missing table or key is not an error.
pub fn forget(registry: Registry(key, value), key: key) -> Nil {
  table.unless_missing(
    fn() {
      delete(registry.table, key)
      Nil
    },
    Nil,
  )
}

/// The value under `key`, or `Error(Nil)` when the table or the key is gone.
pub fn lookup(registry: Registry(key, value), key: key) -> Result(value, Nil) {
  case table.unless_missing(fn() { ets_lookup(registry.table, key) }, []) {
    [#(_, value)] -> Ok(value)
    _ -> Error(Nil)
  }
}

/// Runs the closure registered under `key`. Answers `missing` when nothing is
/// registered, or when the entry is not a closure of no arguments, and
/// `crashed` when it raises. The caller runs outside the closure's owner, so
/// a dead closure must still produce an answer, not an exception.
pub fn call(
  registry: Registry(key, fn() -> answer),
  key: key,
  missing missing: answer,
  crashed crashed: answer,
) -> answer {
  run(registry, key, 0, fn(closure) { closure() }, missing, crashed)
}

/// `call` for a closure of one argument, passing it `argument`.
pub fn call_with(
  registry: Registry(key, fn(argument) -> answer),
  key: key,
  argument: argument,
  missing missing: answer,
  crashed crashed: answer,
) -> answer {
  run(registry, key, 1, fn(closure) { closure(argument) }, missing, crashed)
}

/// The arity check keeps an entry some other writer stored under the same
/// table name from running as the caller's closure.
fn run(
  registry: Registry(key, closure),
  key: key,
  arity: Int,
  apply: fn(closure) -> answer,
  missing: answer,
  crashed: answer,
) -> answer {
  case lookup(registry, key) {
    Ok(closure) ->
      case is_function(closure, arity) {
        True ->
          case albedo_protect.rescue(fn() { apply(closure) }) {
            Ok(answer) -> answer
            Error(_) -> crashed
          }
        False -> missing
      }
    Error(Nil) -> missing
  }
}

/// `ets:new` options, as OTP spells them. The table is a `set`, ETS's
/// default.
type TableOption {
  Public
  NamedTable
  ReadConcurrency(Bool)
}

@external(erlang, "ets", "new")
fn ets_new(name: Atom, options: List(TableOption)) -> Atom

@external(erlang, "ets", "insert")
fn insert(table: Atom, row: #(key, value)) -> Bool

@external(erlang, "ets", "delete")
fn delete(table: Atom, key: key) -> Bool

@external(erlang, "ets", "lookup")
fn ets_lookup(table: Atom, key: key) -> List(#(key, value))

@external(erlang, "erlang", "is_function")
fn is_function(value: closure, arity: Int) -> Bool
