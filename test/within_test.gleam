//// A timeout must kill the helper and a finished call must leave no monitor,
//// which only process inspection can show.

import albedo/within
import gleam/erlang/process
import gleeunit/should

pub fn a_finished_call_answers_test() -> Nil {
  within.within(2000, fn() { "done" }) |> should.equal(Ok("done"))
}

pub fn a_stalled_call_times_out_and_its_helper_is_killed_test() -> Nil {
  let started = process.new_subject()
  within.within(20, fn() {
    process.send(started, process.self())
    process.sleep_forever()
  })
  |> should.equal(Error(Nil))
  let assert Ok(helper) = process.receive(started, 2000)
  process.is_alive(helper) |> should.be_false
}

pub fn a_crashing_call_is_an_error_test() -> Nil {
  within.within(2000, fn() { panic as "boom" }) |> should.equal(Error(Nil))
}
