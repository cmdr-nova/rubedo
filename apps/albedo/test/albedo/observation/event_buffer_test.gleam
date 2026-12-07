//// The session's replay window (`observation/event_buffer`), against the
//// rule in docs/http-streams.md "Session watch": the window keeps the
//// newest events, at most 256 of them and at most `budget` encoded bytes, an
//// event larger than the budget is a gap, and a cursor the window cannot
//// continue from without a gap resets.
////
//// The defects are an off-by-one at the window's oldest edge, a pre-gap event
//// kept after an oversized one, eviction by characters instead of encoded
//// bytes, and a replay out of order. The shared end-to-end stream cannot
//// reach these edges deterministically.

import albedo/observation/event_buffer as buffer
import albedo_property
import gleam/bit_array
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import gleeunit/should
import qcheck.{type Generator}

/// Replayed events as the text a client receives: the buffer keeps them encoded.
fn texts(replayed: Result(List(json.Json), Nil)) -> Result(List(String), Nil) {
  result.map(replayed, list.map(_, json.to_string))
}

pub fn oversized_event_leaves_a_replay_gap_until_the_client_resets_test() -> Nil {
  let events = buffer.new() |> buffer.push(1, json.string("before"))
  let events =
    buffer.push(events, 2, json.string(string.repeat("x", buffer.budget)))
  buffer.since(events, 1, 2) |> should.equal(Error(Nil))
  buffer.since(events, 2, 2) |> should.equal(Ok([]))
  let events = buffer.push(events, 3, json.string("after"))
  buffer.since(events, 1, 3) |> should.equal(Error(Nil))
  buffer.since(events, 2, 3) |> texts |> should.equal(Ok(["\"after\""]))
}

/// One event's text: its sequence number, then two-byte characters, so the
/// encoded size is about twice the character count.
fn event(sequence: Int, chars: Int) -> String {
  json.to_string(json.string(int.to_string(sequence) <> ":" <> copy("é", chars)))
}

fn sizes() -> Generator(List(Int)) {
  let size =
    qcheck.from_weighted_generators(#(20, qcheck.bounded_int(0, 8)), [
      #(2, qcheck.bounded_int(buffer.budget / 6 - 50, buffer.budget / 6)),
      #(2, qcheck.bounded_int(buffer.budget / 4 - 20, buffer.budget / 4)),
      #(1, qcheck.constant(buffer.budget / 2)),
    ])
  // Bursts of small events reach the count limit; single large ones the
  // byte limit.
  let burst = qcheck.map(qcheck.bounded_int(0, 8), list.repeat(_, 260))
  qcheck.generic_list(
    qcheck.from_weighted_generators(#(4, qcheck.map(size, list.wrap)), [
      #(1, burst),
    ]),
    qcheck.bounded_int(0, 10),
  )
  |> qcheck.map(list.flatten)
}

/// The first sequence the window must still hold, given the pushed events
/// newest first: the longest suffix after the last oversized event with at
/// most 256 entries and at most `budget` bytes.
fn retained(newest_first: List(String)) -> Int {
  keep(newest_first, list.length(newest_first) + 1, 0, 0)
}

fn keep(newest_first: List(String), first: Int, count: Int, bytes: Int) -> Int {
  case newest_first {
    [] -> first
    [text, ..older] -> {
      let size = string.code_unit_size(text)
      case count + 1 > 256 || bytes + size > buffer.budget {
        True -> first
        False -> keep(older, first - 1, count + 1, bytes + size)
      }
    }
  }
}

pub fn replay_continues_exactly_the_cursors_the_window_holds_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use sizes <- albedo_property.run(40, sizes())
  let count = list.length(sizes)
  // One case in four puts an oversized event in the middle.
  let oversized = case count > 4 && count % 4 == 0 {
    True -> count / 2
    False -> -1
  }
  let texts =
    list.index_map(sizes, fn(chars, index) {
      case index == oversized {
        True -> event(index + 1, buffer.budget / 2 + 1)
        False -> event(index + 1, chars)
      }
    })
  // Newest first, so each push is constant time.
  let #(window, newest_first) =
    list.fold(texts, #(buffer.new(), []), fn(state, text) {
      let #(window, newest_first) = state
      let newest_first = [text, ..newest_first]
      let sequence = list.length(newest_first)
      let window = buffer.push(window, sequence, raw(text))
      let first = retained(newest_first)
      check(window, newest_first, [first - 2, first - 1, first, sequence - 1])
      #(window, newest_first)
    })
  let first = retained(newest_first)
  check(window, newest_first, [
    -1,
    0,
    first - 3,
    first - 2,
    first - 1,
    first,
    first + 1,
    count - 1,
    count,
    count + 1,
  ])
}

/// The text is already encoded JSON; push it as it is.
@external(erlang, "binary", "copy")
fn copy(text: String, times: Int) -> String

@external(erlang, "gleam_stdlib", "identity")
fn raw(text: String) -> json.Json

fn check(
  window: buffer.Buffer,
  newest_first: List(String),
  afters: List(Int),
) -> Nil {
  let n = list.length(newest_first)
  let first = retained(newest_first)
  list.each(afters, fn(after) {
    let expected = case after >= 0 && after <= n && after >= first - 1 {
      True -> Ok(list.reverse(list.take(newest_first, n - after)))
      False -> Error(Nil)
    }
    // An event's sequence prefix and size name it; comparing whole
    // megabyte texts at every step would dominate the run.
    assert result.map(texts(buffer.since(window, after, n)), list.map(_, label))
      == result.map(expected, list.map(_, label))
  })
}

fn label(text: String) -> #(BitArray, Int) {
  let bytes = bit_array.from_string(text)
  let size = bit_array.byte_size(bytes)
  let assert Ok(prefix) = bit_array.slice(bytes, 0, int.min(size, 12))
  #(prefix, size)
}
