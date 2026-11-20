//// A slow runtime or reader must not stall the session actor.
////
//// Defects: the actor waits synchronously on a suspended runtime (to
//// release a kernel, observe what is loaded, or hear a late kernel
//// announcement) and stops answering reads; capture loans
//// exhaust the actor's own reader pool and deadlock against a mutation; a
//// status read fails because the runtime took longer than the actor's call
//// deadline. `albedo_session_stall` holds the runtime with `sys:suspend` and
//// sends the session's internal messages, on the in-process harness.

import albedo/session
import albedo/support/turn_harness as h
import gleam/erlang/process.{type Pid, type Subject}

type Kind {
  Awaited
}

@external(erlang, "albedo_session_stall", "suspend")
fn suspend(pid: Pid) -> Nil

@external(erlang, "albedo_session_stall", "resume")
fn resume(pid: Pid) -> Nil

@external(erlang, "albedo_session_stall", "start")
fn start(session: session.Session, kind: Kind, reply: Subject(String)) -> Nil

@external(erlang, "albedo_session_stall", "responsive")
fn responsive(session: session.Session) -> Bool

@external(erlang, "albedo_session_stall", "wait_queued")
fn wait_queued(pid: Pid, tag: Tag) -> String

@external(erlang, "albedo_session_stall", "announce")
fn announce(session: session.Session) -> Nil

@external(erlang, "albedo_session_stall", "capture_lock_order")
fn capture_lock_order(session: session.Session) -> String

type Tag {
  ObserveLoaded
}

fn runtime_pid(harness: h.Harness) -> Pid {
  let assert Ok(pid) = process.subject_owner(harness.host.subject)
  pid
}

pub fn an_awaited_observation_keeps_the_actor_responsive_test() -> Nil {
  let harness = h.start([], [])
  let pid = runtime_pid(harness)
  let outcome = process.new_subject()
  suspend(pid)
  start(harness.session, Awaited, outcome)
  assert wait_queued(pid, ObserveLoaded) == "queued"
  assert responsive(harness.session)
  resume(pid)
  assert process.receive(outcome, 20_000) == Ok("false")
  h.stop(harness)
}

pub fn a_late_kernel_announcement_does_not_query_the_runtime_test() -> Nil {
  let harness = h.start([], [])
  let pid = runtime_pid(harness)
  suspend(pid)
  announce(harness.session)
  let answered = responsive(harness.session)
  resume(pid)
  assert answered
  h.stop(harness)
}

pub fn capture_loans_cannot_exhaust_the_actors_reader_pool_test() -> Nil {
  let harness = h.start([], [])
  assert capture_lock_order(harness.session) == "captured"
  h.stop(harness)
}

/// A session without a kernel asks the runtime what is loaded. Asking from
/// the actor's own call made every read of the session fail once the runtime
/// took longer than that call's 5 s deadline, so the hold must outlast it.
pub fn status_reads_wait_out_a_busy_runtime_test() -> Nil {
  let harness = h.start([], [])
  let pid = runtime_pid(harness)
  let reads = process.new_subject()
  suspend(pid)
  process.spawn(fn() {
    process.send(reads, #(
      "capture",
      result_ok(session.capture(harness.session)),
    ))
  })
  process.spawn(fn() {
    process.send(reads, #(
      "status",
      result_ok(session.status_read(harness.session)),
    ))
  })
  process.sleep(6000)
  resume(pid)
  let assert Ok(first) = process.receive(reads, 30_000)
  let assert Ok(second) = process.receive(reads, 30_000)
  assert first.1 && second.1
  h.stop(harness)
}

fn result_ok(result: Result(a, e)) -> Bool {
  case result {
    Ok(_) -> True
    Error(_) -> False
  }
}
