//// A timeout must kill the helper and a finished call must leave no monitor,
//// which only process inspection can show.

import albedo_process/within
import gleam/erlang/process
import gleeunit/should

pub fn a_finished_call_answers_test() -> Nil {
  within.run(30_000, fn() { "done" }) |> should.equal(Ok("done"))
}

pub fn a_stalled_call_times_out_and_its_helper_is_killed_test() -> Nil {
  let started = process.new_subject()
  // The helper names itself first thing. A deadline it could miss before it
  // ever runs, as a starved scheduler can make 20 ms, leaves nothing to check.
  within.run(1000, fn() {
    process.send(started, process.self())
    process.sleep_forever()
  })
  |> should.equal(Error(Nil))
  let assert Ok(helper) = process.receive(started, 10_000)
  process.is_alive(helper) |> should.be_false
}

pub fn a_crashing_call_is_an_error_test() -> Nil {
  within.run(30_000, fn() { panic as "boom" }) |> should.equal(Error(Nil))
}
