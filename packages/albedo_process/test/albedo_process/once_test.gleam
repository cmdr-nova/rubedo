//// Admission and cancellation races need controlled worker lifetimes that
//// provider scenarios cannot expose. The returned PID must own the job.

import albedo_process/once
import gleam/dynamic.{type Dynamic}
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/list

type Event {
  Started(release: Subject(Nil))
}

/// A job that reports its start and then waits to be released, so a test
/// controls exactly when it finishes.
fn held_job(events: Subject(Event)) -> fn() -> Nil {
  fn() {
    let release = process.new_subject()
    process.send(events, Started(release))
    let assert Ok(Nil) = process.receive(release, 5000)
    Nil
  }
}

fn await_down(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  let assert Ok(Nil) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(5000)
  Nil
}

pub fn concurrent_calls_run_one_job_body_test() -> Nil {
  let jobs = once.new("once_test/concurrent")
  let events = process.new_subject()
  let results = process.new_subject()
  list.repeat(Nil, 20)
  |> list.each(fn(_) {
    process.spawn(fn() {
      process.send(results, once.start(jobs, "key", held_job(events)))
    })
  })
  let answers =
    list.repeat(Nil, 20)
    |> list.map(fn(_) {
      let assert Ok(answer) = process.receive(results, 5000)
      answer
    })
  let assert [Ok(holder)] =
    list.filter(answers, fn(answer) { answer != Error(Nil) })
  let assert Ok(Started(release)) = process.receive(events, 5000)
  process.send(release, Nil)
  await_down(holder)
}

pub fn a_call_after_the_job_finishes_runs_again_test() -> Nil {
  let jobs = once.new("once_test/again")
  let events = process.new_subject()
  let assert Ok(first) = once.start(jobs, "key", held_job(events))
  let assert Ok(Started(release)) = process.receive(events, 5000)
  assert once.start(jobs, "key", held_job(events)) == Error(Nil)
  process.send(release, Nil)
  await_down(first)
  let assert Ok(second) = once.start(jobs, "key", held_job(events))
  let assert Ok(Started(release)) = process.receive(events, 5000)
  process.send(release, Nil)
  await_down(second)
}

pub fn a_crashed_job_releases_the_claim_test() -> Nil {
  let jobs = once.new("once_test/crash")
  let assert Ok(holder) = once.start(jobs, "key", fn() { panic as "job crash" })
  await_down(holder)
  let ran = process.new_subject()
  let assert Ok(_) = once.start(jobs, "key", fn() { process.send(ran, Nil) })
  assert process.receive(ran, 5000) == Ok(Nil)
}

pub fn equal_keys_in_different_namespaces_do_not_block_test() -> Nil {
  let events = process.new_subject()
  let assert Ok(first) =
    once.start(once.new("once_test/a"), "key", held_job(events))
  let assert Ok(second) =
    once.start(once.new("once_test/b"), "key", held_job(events))
  let assert Ok(Started(one)) = process.receive(events, 5000)
  let assert Ok(Started(two)) = process.receive(events, 5000)
  process.send(one, Nil)
  process.send(two, Nil)
  await_down(first)
  await_down(second)
}

pub fn killing_returned_process_stops_body_before_replacement_test() -> Nil {
  let jobs = once.new("once_test/cancel")
  let workers = process.new_subject()
  let assert Ok(holder) =
    once.start(jobs, "key", fn() {
      process.send(workers, process.self())
      process.sleep_forever()
    })
  let assert Ok(worker) = process.receive(workers, 5000)
  assert holder == worker
  process.kill(holder)
  await_down(worker)
  let assert Ok(next) = once.start(jobs, "key", fn() { Nil })
  await_down(next)
}

pub fn a_claim_outlives_the_caller_that_created_the_table_test() -> Nil {
  // Start without a table, as on a fresh VM, so this caller creates it.
  case table_owner() {
    Ok(owner) -> {
      process.kill(owner)
      await_down(owner)
    }
    Error(Nil) -> Nil
  }
  let jobs = once.new("once_test/lifetime")
  let events = process.new_subject()
  let holders = process.new_subject()
  let caller =
    process.spawn_unlinked(fn() {
      process.send(holders, once.start(jobs, "key", held_job(events)))
    })
  let assert Ok(Ok(holder)) = process.receive(holders, 5000)
  await_down(caller)
  let assert Ok(owner) = table_owner()
  assert owner != caller
  assert process.is_alive(owner)
  assert once.start(jobs, "key", held_job(events)) == Error(Nil)
  let assert Ok(Started(release)) = process.receive(events, 5000)
  process.send(release, Nil)
  await_down(holder)
}

/// The process that owns the claim table, when there is one.
fn table_owner() -> Result(Pid, Nil) {
  let owner = ets_info(atom.create("albedo_process_once"), atom.create("owner"))
  case owner == atom.to_dynamic(atom.create("undefined")) {
    True -> Error(Nil)
    False -> Ok(coerce(owner))
  }
}

@external(erlang, "ets", "info")
fn ets_info(table: atom.Atom, item: atom.Atom) -> Dynamic

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: Dynamic) -> Pid
