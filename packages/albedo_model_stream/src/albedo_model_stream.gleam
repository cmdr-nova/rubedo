//// One provider stream's reduction: each payload its body carries becomes
//// model events, and the turn settles on a terminal payload or when the body
//// ends. Every wire builds its reducer with `wrap`, and the pump in
//// `albedo_model_stream/http` drives it.

import albedo_model as types
import gleam/option.{type Option}
import gleam/result

/// One stream's reduction. `feed` takes each SSE data payload; `finish`
/// settles the turn when the body ends before a terminal event.
pub type Reducer {
  Reducer(
    feed: fn(String) ->
      Result(#(Reducer, List(types.Event), Option(types.Turn)), types.Error),
    finish: fn() -> Result(types.Turn, types.Error),
  )
}

/// Build a reducer from one state value and its two transitions: `feed`
/// returns the state the next payload reduces, and `finish` settles the turn
/// when the body ends first. A provider with its own wire format starts here.
pub fn wrap(
  state: s,
  feed: fn(s, String) ->
    Result(#(s, List(types.Event), Option(types.Turn)), types.Error),
  finish: fn(s) -> Result(types.Turn, types.Error),
) -> Reducer {
  Reducer(
    feed: fn(data) {
      use #(state, events, turn) <- result.map(feed(state, data))
      #(wrap(state, feed, finish), events, turn)
    },
    finish: fn() { finish(state) },
  )
}
