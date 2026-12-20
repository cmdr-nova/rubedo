//// The frame's held deltas (`session/session_state.merge`) against the merge
//// that joined each text to the one after it: the same events in the same
//// order, neighbours of one message joined, a thinking spell's time from its
//// latest delta that has one. The defect is a long backlog joined one delta at
//// a time, which copies the merged text once per delta.

import albedo/observation/events as view
import albedo/session/session_state
import albedo_property
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qcheck.{type Generator}

fn event() -> Generator(view.Event) {
  let run =
    qcheck.from_generators(qcheck.constant("r1"), [qcheck.constant("r2")])
  let id = qcheck.from_generators(qcheck.constant("a"), [qcheck.constant("b")])
  let text =
    qcheck.from_generators(qcheck.constant("x"), [
      qcheck.constant(""),
      qcheck.constant("é€"),
      qcheck.constant("line\n"),
    ])
  let elapsed =
    qcheck.from_generators(qcheck.constant(None), [
      qcheck.map(qcheck.bounded_int(0, 9), Some),
    ])
  qcheck.from_weighted_generators(#(4, qcheck.map3(run, id, text, view.Text)), [
    #(
      4,
      qcheck.map4(run, id, text, elapsed, fn(run, id, text, elapsed) {
        view.Thinking(run, id, text, elapsed)
      }),
    ),
    #(1, qcheck.constant(view.Responding)),
  ])
}

pub fn held_deltas_merge_as_one_join_per_message_test_() -> albedo_property.Timed {
  use <- albedo_property.within(60)
  use newest <- albedo_property.run(
    300,
    qcheck.generic_list(event(), qcheck.bounded_int(0, 40)),
  )
  assert session_state.merge(newest, []) == joined(newest, [])
}

/// A backlog of many deltas merges into one event with all their text.
pub fn a_long_backlog_merges_into_one_event_test() -> Nil {
  let newest = list.repeat(view.Text("r", "a", "token "), 20_000)
  let assert [view.Text("r", "a", text)] = session_state.merge(newest, [])
  assert string.length(text) == 120_000
}

/// The merge as it was: each older text joined to the merged one after it.
fn joined(
  newest: List(view.Event),
  merged: List(view.Event),
) -> List(view.Event) {
  case newest, merged {
    [], _ -> merged
    [view.Text(run, id, text), ..rest], [view.Text(r, i, later), ..others]
      if r == run && i == id
    -> joined(rest, [view.Text(run, id, text <> later), ..others])
    [view.Thinking(run, id, text, elapsed), ..rest],
      [view.Thinking(r, i, later, closed), ..others]
      if r == run && i == id
    ->
      joined(rest, [
        view.Thinking(run, id, text <> later, option.or(closed, elapsed)),
        ..others
      ])
    [event, ..rest], _ -> joined(rest, [event, ..merged])
  }
}
