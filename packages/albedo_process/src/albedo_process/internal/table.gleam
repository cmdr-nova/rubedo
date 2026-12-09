//// Named ETS tables that outlive every caller.
////
//// The first caller that finds no table starts an unlinked owner that runs
//// the table module's own `create`, which calls `ets:new` with the table's
//// name, and then idles for the VM's lifetime. A creator that loses the race
//// acknowledges the winner's table and exits. A killed owner takes its table
//// with it, and the next caller creates it again. Each table module keeps its
//// `ets:new` binding, so each table's registration is reviewed on its own.

import albedo_process
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Subject}

/// Starts the owner of the table `name` when there is no such table.
/// `create` makes the table and runs in the owner.
pub fn ensure(name: name, create: fn() -> created) -> Nil {
  case exists(name) {
    True -> Nil
    False -> {
      let ready = process.new_subject()
      let owner = process.spawn_unlinked(fn() { own(name, create, ready) })
      let monitor = process.monitor(owner)
      let started =
        process.new_selector()
        |> process.select_map(ready, fn(_) { Ok(Nil) })
        |> process.select_specific_monitor(monitor, Error)
        |> process.selector_receive_forever
      process.demonitor_process(monitor)
      case started {
        Ok(Nil) -> Nil
        Error(down) -> {
          // nolint: avoid_panic -- Infallible ETS owner spawn only fails if the VM cannot create the table.
          panic as {
            "table did not start: " <> albedo_process.describe_down(down)
          }
        }
      }
    }
  }
}

/// Whether the table `name` exists.
pub fn exists(name: name) -> Bool {
  ets_whereis(name) != atom.to_dynamic(atom.create("undefined"))
}

/// `run()`, or `missing` when it raises `badarg`, which an ETS call does when
/// its table is gone. Any other exception is raised again.
pub fn unless_missing(run: fn() -> a, missing: a) -> a {
  case albedo_protect.rescue(run) {
    Ok(value) -> value
    Error(crash) ->
      case crash.reason == atom.to_dynamic(atom.create("badarg")) {
        True -> missing
        False -> albedo_protect.raise(crash)
      }
  }
}

/// The creator whose `create` wins owns the table and idles for the VM's
/// lifetime. A losing creator acknowledges the existing table and exits.
fn own(name: name, create: fn() -> created, ready: Subject(Nil)) -> Nil {
  case albedo_protect.rescue(create) {
    Ok(_) -> {
      process.send(ready, Nil)
      process.sleep_forever()
    }
    Error(crash) ->
      case exists(name) {
        True -> process.send(ready, Nil)
        False -> albedo_protect.raise(crash)
      }
  }
}

/// The table's identifier, or `undefined` when it does not exist.
@external(erlang, "ets", "whereis")
fn ets_whereis(name: name) -> Dynamic
