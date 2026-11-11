//// Deterministic process gates exercise preparer/runtime death around readiness
//// and adoption. E2E cannot stop these processes at those mailbox boundaries.

import albedo/harness/extension
import albedo/harness/extension/worker
import gleam/erlang/process.{type Pid, type Subject}
import gleeunit/should

@external(erlang, "albedo_extension_worker_test_support", "ownership")
fn ownership() -> Bool

@external(erlang, "albedo_extension_worker_test_support", "startup_failures")
fn startup_failures() -> Bool

pub fn ownership_and_adoption_preserve_lifetime_and_event_order_test() -> Nil {
  ownership() |> should.be_true
}

pub fn startup_failure_confirms_death_and_discards_readiness_test() -> Nil {
  startup_failures() |> should.be_true
}

type Observed {
  Observed(session: String, event: extension.SessionEvent)
}

type Note {
  WorkerStarted(pid: Pid)
  Delivered(session: String, event: extension.SessionEvent)
}

fn serve_worker(
  running: worker.Running(Observed),
  notes: Subject(Note),
) -> Nil {
  case worker.receive(running) {
    Ok(Observed(session, event)) -> {
      process.send(notes, Delivered(session, event))
      serve_worker(running, notes)
    }
    Error(Nil) -> Nil
  }
}

fn session(id: String) -> extension.Session {
  extension.Session(
    id: id,
    call: fn(_, _) { Error("not used") },
    refresh: fn(_) { Nil },
    awaited: fn() { False },
  )
}

/// Exercise the packaged callbacks together. Native tests above cover owner
/// death and wrong-caller adoption; this catches missing forwarding or wiring.
pub fn observer_forwards_events_and_wires_adopt_and_close_test() -> Nil {
  let notes = process.new_subject()
  let assert Ok(owned) =
    worker.observer(
      extension.preparation_owner(process.self()),
      fn(running) {
        process.send(notes, WorkerStarted(process.self()))
        serve_worker(running, notes)
      },
      fn(handle, event) { Observed(handle.id, event) },
      5000,
    )
  let managed = extension.owned_value(owned)
  managed.observe(session("first"), extension.Stirred)
  let assert Ok(Nil) = managed.adopt()
  let assert Ok(WorkerStarted(worker_pid)) = process.receive(notes, 5000)
  process.receive(notes, 5000)
  |> should.equal(Ok(Delivered("first", extension.Stirred)))
  managed.observe(session("second"), extension.Compacted)
  process.receive(notes, 5000)
  |> should.equal(Ok(Delivered("second", extension.Compacted)))
  managed.close()
  process.is_alive(worker_pid) |> should.be_false
  managed.close()
}
