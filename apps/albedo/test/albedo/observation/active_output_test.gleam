//// A session's provisional output (`observation/active_output`) against a
//// model of docs/http-streams.md "Session watch": a capture holds every
//// unfinished segment in arrival order with its complete prefix, inline
//// while text and thinking together stay within 64 KiB of encoded JSON, and
//// in a spill file past that. A retry or retirement drops the attempt's
//// output, and a flushed text draft recovers after a crash in segment order.
////
//// The defects are text lost or doubled when a segment spills mid-delta,
//// the encoded size counted in raw bytes (escapes and control characters
//// are larger once encoded), a segment reused after a retry, thinking text
//// in the crash draft, an unflushed tail lost, and the inline budget
//// exceeded. The end-to-end suite reached a few of these through a fake
//// provider; the projection runs in process on a temporary home.

import albedo/observation/active_output
import albedo/storage/active_output_store.{type OutputKind, Text, Thinking}
import albedo_property
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{None}
import gleam/string
import qcheck.{type Generator}

@external(erlang, "albedo_runtime_test_support", "temporary_workspace")
fn temporary_workspace() -> String

@external(erlang, "albedo_runtime_test_support", "cleanup_workspace")
fn cleanup_workspace(path: String) -> Nil

type Op {
  /// A delta for message `message`; messages 0 and 2 are text, 1 thinking.
  Observe(run: Int, message: Int, chunk: String)
  FlushText
  /// Read the capture back and compare it with the model.
  Check
  /// Flush the text draft, then recover it as a restarted daemon would.
  Recover
  Retry
  Retire
}

fn kind(message: Int) -> OutputKind {
  case message {
    1 -> Thinking
    _ -> Text
  }
}

fn chunk() -> Generator(String) {
  let piece =
    qcheck.from_generators(qcheck.constant("a"), [
      qcheck.constant("\""),
      qcheck.constant("\\"),
      qcheck.constant("\u{0001}"),
      qcheck.constant("\n"),
      qcheck.constant("é"),
      qcheck.constant("€"),
      qcheck.constant("𝄞"),
    ])
  qcheck.from_weighted_generators(
    #(
      6,
      qcheck.map(
        qcheck.generic_list(piece, qcheck.bounded_int(0, 12)),
        string.concat,
      ),
    ),
    [
      // Large deltas: the first raw, the second twice its size encoded,
      // the third six times (a control character encodes as \u0001).
      #(
        1,
        qcheck.map(qcheck.bounded_int(20_000, 34_000), string.repeat("a", _)),
      ),
      #(
        1,
        qcheck.map(qcheck.bounded_int(10_000, 17_000), string.repeat("\"", _)),
      ),
      #(
        1,
        qcheck.map(qcheck.bounded_int(5000, 6000), string.repeat("\u{0001}", _)),
      ),
    ],
  )
}

fn op() -> Generator(Op) {
  qcheck.from_weighted_generators(
    #(
      10,
      qcheck.map3(
        qcheck.bounded_int(0, 1),
        qcheck.bounded_int(0, 2),
        chunk(),
        Observe,
      ),
    ),
    [
      #(2, qcheck.constant(FlushText)),
      #(3, qcheck.constant(Check)),
      #(2, qcheck.constant(Recover)),
      #(1, qcheck.constant(Retry)),
      #(1, qcheck.constant(Retire)),
    ],
  )
}

/// Segments in arrival order: message, kind and text so far.
type Model =
  List(#(Int, OutputKind, String))

fn message_id(message: Int) -> String {
  "m" <> int.to_string(message)
}

pub fn the_capture_holds_every_prefix_test_() -> albedo_property.Timed {
  use <- albedo_property.within(120)
  use operations <- albedo_property.run(
    120,
    qcheck.generic_list(op(), qcheck.bounded_int(1, 30)),
  )
  let home = temporary_workspace()
  let projection = active_output.new(home, "session", "generation")
  let #(projection, model) =
    list.fold(operations, #(projection, []), fn(state, operation) {
      step(home, state.0, state.1, operation)
    })
  check(projection, model)
  let _ = active_output.retire(projection)
  cleanup_workspace(home)
}

fn step(
  home: String,
  projection: active_output.Projection,
  model: Model,
  operation: Op,
) -> #(active_output.Projection, Model) {
  case operation {
    Observe(run, message, chunk) -> {
      let projection =
        active_output.observe(
          projection,
          "run" <> int.to_string(run),
          message_id(message),
          kind(message),
          chunk,
          None,
        )
      let model = case list.find(model, fn(segment) { segment.0 == message }) {
        Ok(_) ->
          list.map(model, fn(segment) {
            case segment.0 == message {
              True -> #(message, segment.1, segment.2 <> chunk)
              False -> segment
            }
          })
        Error(Nil) -> list.append(model, [#(message, kind(message), chunk)])
      }
      #(projection, model)
    }
    FlushText -> #(active_output.flush_text(projection), model)
    Check -> {
      check(projection, model)
      #(projection, model)
    }
    Recover -> {
      let projection = active_output.flush_text(projection)
      let recovered = active_output.recover(home, "session", 0)
      let text =
        model
        |> list.filter(fn(segment) { segment.1 == Text })
        |> list.map(fn(segment) { segment.2 })
        |> string.concat
      assert recovered.text == text
      #(projection, model)
    }
    Retry -> #(active_output.retry(projection), [])
    Retire -> #(active_output.retire(projection), [])
  }
}

fn check(projection: active_output.Projection, model: Model) -> Nil {
  let assert Ok(contents) = active_output.contents(projection)
  assert contents
    == list.map(model, fn(segment) { #(segment.1, segment.2, None) })
  let assert Ok(snapshots) = active_output.capture(projection)
  // The inline budget: raw and encoded sizes of inline text together.
  let inline =
    list.filter_map(snapshots, fn(snapshot) {
      option.to_result(snapshot.text, Nil)
    })
  assert list.fold(inline, 0, fn(total, text) { total + string.byte_size(text) })
    <= 65_536
  assert list.fold(inline, 0, fn(total, text) {
      total + string.byte_size(json.to_string(json.string(text)))
    })
    <= 65_536
  // Every snapshot reports the bytes of its whole prefix.
  assert list.map(snapshots, fn(snapshot) { snapshot.bytes })
    == list.map(model, fn(segment) { string.byte_size(segment.2) })
  Nil
}

/// The inline budget is 64 KiB of encoded JSON string, quotes included: a
/// 65 534-byte plain delta fits, one byte more spills.
pub fn the_inline_budget_ends_at_a_full_json_string_test() -> Nil {
  let home = temporary_workspace()
  list.each([#(65_533, False), #(65_534, False), #(65_535, True)], fn(case_) {
    let #(size, spills) = case_
    let projection =
      active_output.new(home, "session-" <> int.to_string(size), "generation")
      |> active_output.observe("run", "m", Text, string.repeat("x", size), None)
    let assert Ok([snapshot]) = active_output.capture(projection)
    assert option.is_some(snapshot.content_id) == spills
    let _ = active_output.retire(projection)
    Nil
  })
  cleanup_workspace(home)
}
