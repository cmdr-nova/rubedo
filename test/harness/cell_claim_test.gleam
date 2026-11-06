//// A turn's opening waits on the claims for the calls a crash cut off, so
//// they share one deadline (`open_claims`). E2E reaches only a kernel that
//// answers or one never asked: a linked kernel slower than the deadline
//// cannot be staged without a product switch, so the window bookkeeping and
//// what becomes of a claim answered too late are checked here.

import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom.{type Atom}
import gleam/json
import gleeunit/should

@external(erlang, "albedo_python", "claim_wait")
fn claim_wait(claims_by: Int, now: Int) -> Dynamic

@external(erlang, "albedo_python", "late_claim")
fn late_claim(frame: Dynamic) -> Dynamic

fn frame(text: String) -> Dynamic {
  let assert Ok(value) = json.parse(text, decode.dynamic)
  value
}

fn tag(value: Dynamic) -> Result(Atom, List(decode.DecodeError)) {
  decode.run(
    value,
    decode.one_of(decode.at([0], atom.decoder()), [atom.decoder()]),
  )
}

pub fn each_claim_waits_only_for_what_is_left_of_the_window_test() -> Nil {
  let assert Ok(left) =
    decode.run(claim_wait(10_000, 9400), decode.at([1], decode.int))
  left |> should.equal(600)
  let assert Ok(left) =
    decode.run(claim_wait(10_000, 9999), decode.at([1], decode.int))
  left |> should.equal(1)
}

pub fn a_claim_past_the_window_or_without_one_fails_at_once_test() -> Nil {
  tag(claim_wait(10_000, 10_000)) |> should.equal(Ok(atom.create("expired")))
  tag(claim_wait(10_000, 12_000)) |> should.equal(Ok(atom.create("expired")))
  // No window opened: claims_by is 0.
  tag(claim_wait(0, 5)) |> should.equal(Ok(atom.create("expired")))
}

pub fn a_result_answered_too_late_is_journaled_test() -> Nil {
  let late =
    late_claim(frame(
      "{\"type\":\"cell_claim\",\"id\":\"ask-1\",\"ok\":true,\"done\":{\"type\":\"done\",\"id\":\"s/c\",\"status\":\"ok\",\"output\":\"x\"}}",
    ))
  tag(late) |> should.equal(Ok(atom.create("finish")))
  decode.run(late, decode.at([1], decode.string)) |> should.equal(Ok("s/c"))
  decode.run(late, decode.at([2], decode.at(["output"], decode.string)))
  |> should.equal(Ok("x"))
}

pub fn a_late_claim_without_an_ended_cell_journals_nothing_test() -> Nil {
  // A backgrounded cell journals its own end; an unknown one has nothing.
  late_claim(frame(
    "{\"type\":\"cell_claim\",\"id\":\"ask-1\",\"ok\":true,\"done\":{\"type\":\"done\",\"id\":\"s/c\",\"status\":\"backgrounded\"}}",
  ))
  |> tag
  |> should.equal(Ok(atom.create("none")))
  late_claim(frame("{\"type\":\"cell_claim\",\"id\":\"ask-1\",\"ok\":true}"))
  |> tag
  |> should.equal(Ok(atom.create("none")))
  late_claim(frame("{\"type\":\"job_list\",\"id\":\"ask-1\",\"ok\":true}"))
  |> tag
  |> should.equal(Ok(atom.create("none")))
}
