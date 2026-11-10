//// A second target during a claim needs two HTTP creations inside one handler
//// window; E2E cannot control that window. These transitions prevent duplicates.

import albedo/daemon/side_question as side
import gleam/option.{Some}
import gleeunit/should

pub fn continuation_claim_serializes_targets_test() -> Nil {
  let exchange =
    side.Exchange(
      "question",
      "why?",
      1,
      side.Answered("because", 10, side.NotContinued),
    )
  let assert Ok(#(claimed, _)) = side.claim(Some(exchange), "question", "first")
  side.claim(Some(claimed), "question", "second")
  |> should.equal(Error(side.ContinuingElsewhere))
  let assert Ok(_) = side.claim(Some(claimed), "question", "first")
  let settled = side.settle(claimed, "first", True)
  side.claim(Some(settled), "question", "second")
  |> should.equal(Error(side.ContinuedElsewhere("first")))
  let assert Ok(_) = side.claim(Some(settled), "question", "first")
  let released = side.settle(claimed, "first", False)
  let assert Ok(_) = side.claim(Some(released), "question", "second")
  side.settle(claimed, "second", True) |> should.equal(claimed)
}
