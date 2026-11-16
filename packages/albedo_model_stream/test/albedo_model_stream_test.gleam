//// A wrapped reducer carries its state from one payload to the next, so a
//// wire's `finish` settles from everything the body sent before it ended.

import albedo_model as types
import albedo_model_stream.{type Reducer}
import gleam/option.{None, Some}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

/// Counts payloads into the turn's response id, settles on "done", and
/// refuses "bad".
fn counting() -> Reducer {
  albedo_model_stream.wrap(
    "",
    fn(seen, data) {
      case data {
        "bad" -> Error(types.InvalidEvent("bad payload"))
        "done" -> Ok(#(seen <> "+", [], Some(turn(seen <> "+"))))
        text -> Ok(#(seen <> text, [types.ThinkingDelta(text)], None))
      }
    },
    fn(seen) { Ok(turn(seen)) },
  )
}

fn turn(seen: String) -> types.Turn {
  types.Turn(
    response_id: Some(seen),
    output: [],
    tool_calls: [],
    usage: None,
    finish: types.Complete,
    thought_ms: None,
    call_indices: [],
  )
}

pub fn each_feed_returns_the_reducer_for_the_next_payload_test() -> Nil {
  let start = counting()
  let assert Ok(#(after_a, [types.ThinkingDelta("a")], None)) = start.feed("a")
  let assert Ok(#(after_ab, _, None)) = after_a.feed("b")
  // Feeding returns a new reducer; the one fed keeps its own state.
  assert start.finish() == Ok(turn(""))
  assert after_a.finish() == Ok(turn("a"))
  assert after_ab.finish() == Ok(turn("ab"))
}

pub fn a_terminal_payload_settles_and_a_refused_one_fails_test() -> Nil {
  let assert Ok(#(after_a, _, None)) = counting().feed("a")
  let assert Ok(#(_, [], Some(settled))) = after_a.feed("done")
  assert settled == turn("a+")
  let assert Error(types.InvalidEvent("bad payload")) = after_a.feed("bad")
  Nil
}
