//// These faults require controlling the readiness boundary inside the actual
//// preparation callbacks. Ordinary E2E cannot deterministically hold a worker
//// before readiness or put readiness in flight at the timeout boundary.

import albedo/harness/extension/worker
import gleam/erlang/process
import gleeunit/should

@external(erlang, "albedo_extension_worker_test_support", "failed_preparations")
fn failed_preparations() -> Bool

pub fn failed_preparations_confirm_worker_death_and_discard_ready_test() -> Nil {
  failed_preparations() |> should.be_true
}

pub fn worker_outlives_preparer_and_close_confirms_death_test() -> Nil {
  let prepared = process.new_subject()
  let preparer =
    process.spawn_unlinked(fn() {
      process.send(
        prepared,
        worker.start(
          fn(ready) {
            let inbox = process.new_subject()
            process.send(ready, inbox)
            let _ = process.receive_forever(inbox)
            Nil
          },
          5000,
        ),
      )
    })
  let preparation_monitor = process.monitor(preparer)
  let assert Ok(#(inbox, close)) = process.receive_forever(prepared)
  process.new_selector()
  |> process.select_specific_monitor(preparation_monitor, fn(_) { Nil })
  |> process.selector_receive_forever
  let assert Ok(pid) = process.subject_owner(inbox)
  process.is_alive(pid) |> should.be_true
  let monitor = process.monitor(pid)
  close()
  process.is_alive(pid) |> should.be_false
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
  close()
}

pub fn exit_before_readiness_returns_error_test() -> Nil {
  worker.start(fn(_ready) { Nil }, 5000) |> should.equal(Error(Nil))
}
