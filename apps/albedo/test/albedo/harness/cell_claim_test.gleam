//// A turn's opening waits on the claims for the calls a crash cut off, so
//// they share one deadline (`open_claims`). E2E reaches only a kernel that
//// answers or one never asked: a linked kernel slower than the deadline
//// cannot be staged without a product switch, so the window bookkeeping and
//// what becomes of a claim answered too late are checked here.

import albedo/harness/kernel/recovery
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/json
import gleam/option.{None, Some}
import gleeunit/should

fn frame(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

pub fn each_claim_waits_only_for_what_is_left_of_the_window_test() -> Nil {
  recovery.claim_wait(10_000, 9400) |> should.equal(Ok(600))
  recovery.claim_wait(10_000, 9999) |> should.equal(Ok(1))
}

pub fn a_claim_past_the_window_or_without_one_fails_at_once_test() -> Nil {
  recovery.claim_wait(10_000, 10_000) |> should.equal(Error(Nil))
  recovery.claim_wait(10_000, 12_000) |> should.equal(Error(Nil))
  // No window opened: claims_by is 0.
  recovery.claim_wait(0, 5) |> should.equal(Error(Nil))
}

pub fn a_result_answered_too_late_is_journaled_test() -> Nil {
  let assert Some(#(id, done)) =
    recovery.late_claim(frame(
      "{\"type\":\"cell_claim\",\"id\":\"ask-1\",\"ok\":true,\"done\":{\"type\":\"done\",\"id\":\"s/c\",\"status\":\"ok\",\"output\":\"x\"}}",
    ))
  id |> should.equal("s/c")
  decode.run(done, decode.at(["output"], decode.string))
  |> should.equal(Ok("x"))
}

pub fn a_late_claim_without_an_ended_cell_journals_nothing_test() -> Nil {
  // A backgrounded cell journals its own end; an unknown one has nothing.
  recovery.late_claim(frame(
    "{\"type\":\"cell_claim\",\"id\":\"ask-1\",\"ok\":true,\"done\":{\"type\":\"done\",\"id\":\"s/c\",\"status\":\"backgrounded\"}}",
  ))
  |> should.equal(None)
  recovery.late_claim(frame(
    "{\"type\":\"cell_claim\",\"id\":\"ask-1\",\"ok\":true}",
  ))
  |> should.equal(None)
  recovery.late_claim(frame(
    "{\"type\":\"job_list\",\"id\":\"ask-1\",\"ok\":true}",
  ))
  |> should.equal(None)
}
