//// A caller outside a closure's owner must always get an answer: `missing`
//// for no closure or one of another arity, `crashed` when it raises.

import albedo_process/registry
import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/process.{type Pid}
import gleam/erlang/reference.{type Reference}
import gleam/list

pub fn call_answers_missing_crashed_or_the_result_test() -> Nil {
  let closures = registry.new(atom.create("albedo_process_registry_call_test"))
  let call = fn(key) {
    registry.call_with(closures, key, 2, missing: -1, crashed: -2)
  }
  let assert -1 = call("absent")
  registry.register(closures, "double", fn(n) { n * 2 })
  let assert 4 = call("double")
  registry.register(closures, "raises", fn(n) {
    case n {
      2 -> panic as "raised on purpose"
      _ -> n
    }
  })
  let assert -2 = call("raises")
  registry.forget(closures, "double")
  let assert -1 = call("double")
  Nil
}

pub fn call_refuses_a_closure_of_another_arity_test() -> Nil {
  let name = atom.create("albedo_process_registry_arity_test")
  registry.register(registry.new(name), "key", fn() { 1 })
  let assert -1 =
    registry.call_with(registry.new(name), "key", 2, missing: -1, crashed: -2)
  let assert 1 =
    registry.call(registry.new(name), "key", missing: -1, crashed: -2)
  Nil
}

/// The longest wait for an event a test expects.
const event_ms = 10_000

/// Concurrent table creation and the detached owner's lifetime: traces
/// every creator to catch losing owners that stay idle.
pub fn concurrent_registration_test() -> Nil {
  let table = atom.create("albedo_process_registry_concurrency_test")
  let registry = registry.new(table)
  let registered = process.new_subject()
  let ids = list.index_map(list.repeat(Nil, 64), fn(_, index) { index + 1 })
  let workers =
    list.map(ids, fn(id) {
      let ready = process.new_subject()
      let pid =
        process.spawn_unlinked(fn() {
          let start = process.new_subject()
          process.send(ready, start)
          process.receive_forever(start)
          registry.register(registry, id, id)
          process.send(registered, id)
        })
      let assert Ok(start) = process.receive(ready, event_ms)
      #(pid, process.monitor(pid), start)
    })
  use <- albedo_protect.finally(after: fn() {
    list.each(workers, fn(worker) { process.kill(worker.0) })
    kill_owner(table)
  })
  list.each(workers, fn(worker) {
    let _ = trace(worker.0, True, [Procs, SetOnSpawn, Tracer(process.self())])
    Nil
  })
  list.each(workers, fn(worker) { process.send(worker.2, Nil) })
  list.each(ids, fn(_) {
    let assert Ok(_) = process.receive(registered, event_ms)
      as "a registration stalled"
  })
  list.each(workers, fn(worker) {
    assert down(worker.1) == Ok(process.Normal) as "a worker stalled"
  })
  let assert Ok(owner) = table_owner(table)
  assert process.is_alive(owner)
  list.each(ids, fn(id) {
    assert registry.lookup(registry, id) == Ok(id)
  })
  assert_creators_exited_except(owner)
  // Reuse is independent of the original registering processes.
  let reused = registry.new(table)
  registry.register(reused, "reused", "value")
  assert table_owner(table) == Ok(owner)
  assert registry.lookup(reused, "reused") == Ok("value")
}

fn assert_creators_exited_except(owner: Pid) -> Nil {
  let creators = creators(trace_delivered(atom.create("all")), [])
  assert list.contains(creators, owner)
  list.each(creators, fn(creator) {
    case creator == owner {
      True -> Nil
      False -> {
        let assert Ok(_) = down(process.monitor(creator))
          as "a losing creator stayed alive"
        Nil
      }
    }
  })
}

/// A killed owner takes its entries; the next register creates the table.
pub fn owner_death_test() -> Nil {
  let table = atom.create("albedo_process_registry_owner_test")
  let registry = registry.new(table)
  registry.register(registry, "key", "first")
  kill_owner(table)
  assert registry.lookup(registry, "key") == Error(Nil)
  registry.forget(registry, "key")
  registry.register(registry, "key", "second")
  assert registry.lookup(registry, "key") == Ok("second")
  kill_owner(table)
}

/// The processes spawned by traced processes, up to the delivery marker
/// `delivered`.
fn creators(delivered: Reference, found: List(Pid)) -> List(Pid) {
  let marker = as_dynamic(delivered)
  let spawn = atom.to_dynamic(atom.create("spawn"))
  let next =
    process.new_selector()
    |> process.select_record(atom.create("trace"), 4, fn(message) {
      case
        decode.run(message, {
          use event <- decode.field(2, decode.dynamic)
          use child <- decode.field(3, decode.dynamic)
          decode.success(#(event, child))
        })
      {
        Ok(#(event, child)) if event == spawn -> Spawned(as_pid(child))
        _ -> OtherTrace
      }
    })
    |> process.select_record(atom.create("trace"), 3, fn(_) { OtherTrace })
    |> process.select_record(atom.create("trace_delivered"), 2, fn(message) {
      case decode.run(message, decode.at([2], decode.dynamic)) {
        Ok(reference) if reference == marker -> Delivered
        _ -> OtherTrace
      }
    })
    |> process.selector_receive(event_ms)
  case next {
    Ok(Spawned(child)) -> creators(delivered, [child, ..found])
    Ok(OtherTrace) -> creators(delivered, found)
    Ok(Delivered) -> found
    Error(Nil) -> panic as "trace delivery stalled"
  }
}

type Traced {
  Spawned(Pid)
  OtherTrace
  Delivered
}

fn kill_owner(table: atom.Atom) -> Nil {
  case table_owner(table) {
    Error(Nil) -> Nil
    Ok(owner) -> {
      let monitor = process.monitor(owner)
      process.kill(owner)
      let assert Ok(_) = down(monitor) as "the owner did not stop"
      Nil
    }
  }
}

fn table_owner(table: atom.Atom) -> Result(Pid, Nil) {
  let owner = ets_info(table, atom.create("owner"))
  case owner == atom.to_dynamic(atom.create("undefined")) {
    True -> Error(Nil)
    False -> Ok(as_pid(owner))
  }
}

fn down(monitor: process.Monitor) -> Result(process.ExitReason, Nil) {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(down) { down.reason })
  |> process.selector_receive(event_ms)
}

/// `erlang:trace` flags, as OTP spells them.
type TraceFlag {
  Procs
  SetOnSpawn
  Tracer(Pid)
}

@external(erlang, "erlang", "trace")
fn trace(pid: Pid, enable: Bool, flags: List(TraceFlag)) -> Int

@external(erlang, "erlang", "trace_delivered")
fn trace_delivered(tracee: atom.Atom) -> Reference

@external(erlang, "ets", "info")
fn ets_info(table: atom.Atom, item: atom.Atom) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn as_pid(value: Dynamic) -> Pid

@external(erlang, "gleam_stdlib", "identity")
fn as_dynamic(value: a) -> Dynamic
