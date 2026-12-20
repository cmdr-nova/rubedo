//// What a session publishes of a streaming reply under each live output mode
//// (`session_state.emit`): under `off` watchers see no text or thinking, yet
//// the active output, which crash salvage and commits read, holds all of it;
//// a session's own choice beats the home's default.

import albedo/history/conversation
import albedo/observation/active_output
import albedo/observation/event_buffer
import albedo/observation/events as view
import albedo/runtime
import albedo/session/session_state
import albedo/settings/live_output
import albedo/support/scratch
import albedo/support/session_state_fixture
import albedo_model as types
import albedo_sdk/session_info
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

fn with_state(
  chosen: Option(live_output.Mode),
  default: live_output.Mode,
  check: fn(session_state.State(Nil)) -> Nil,
) -> Nil {
  let home = scratch.directory("albedo-live-output-")
  live_output.saved_default(home, default)
  let assert Ok(host) = runtime.start_with_extensions(home <> "/fixture.db", [])
  let assert Ok(_) = conversation.initialise(runtime.ledger(host))
  let info =
    session_info.Info(
      "live",
      "fixture",
      home,
      "model",
      "profile",
      types.ChatCompletions,
      session_info.Idle,
      None,
      None,
      False,
      None,
      None,
      None,
    )
  let state = session_state_fixture.state(home, host, info)
  check(session_state.State(..state, live_output: chosen))
  runtime.stop(host)
  scratch.cleanup(home)
}

/// Five thinking deltas and ten text deltas of one reply, each block under
/// its own id as providers name them, then the flush a commit starts with.
fn stream(state: session_state.State(Nil)) -> session_state.State(Nil) {
  let state =
    list.repeat("thought ", 5)
    |> list.fold(state, fn(state, text) {
      session_state.emit(state, view.Thinking("run", "m:thinking", text, None))
    })
  list.repeat("word ", 10)
  |> list.fold(state, fn(state, text) {
    session_state.emit(state, view.Text("run", "m:0:0", text))
  })
  |> session_state.flush_output
}

/// The text and thinking the stream carried, each joined.
fn published(state: session_state.State(Nil)) -> #(String, String) {
  let assert Ok(events) = event_buffer.since(state.events, 0, state.sequence)
  let decoder = {
    use kind <- decode.field("type", decode.string)
    use text <- decode.optional_field(
      "data",
      "",
      decode.optional_field("text", "", decode.string, decode.success),
    )
    decode.success(#(kind, text))
  }
  list.fold(events, #("", ""), fn(acc, event) {
    case json.parse(json.to_string(event), decoder) {
      Ok(#("text", text)) -> #(acc.0 <> text, acc.1)
      Ok(#("thinking", text)) -> #(acc.0, acc.1 <> text)
      _ -> acc
    }
  })
}

fn kept(state: session_state.State(Nil)) -> List(String) {
  let assert Ok(segments) = active_output.contents(state.active_output)
  list.map(segments, fn(segment) { segment.1 })
}

pub fn off_publishes_nothing_and_keeps_the_whole_reply_test() -> Nil {
  use state <- with_state(Some(live_output.Off), live_output.Stream)
  let state = stream(state)
  assert published(state) == #("", "")
  assert kept(state)
    == [string.repeat("thought ", 5), string.repeat("word ", 10)]
}

pub fn stream_publishes_the_whole_reply_test() -> Nil {
  use state <- with_state(Some(live_output.Stream), live_output.Off)
  let state = stream(state)
  assert published(state)
    == #(string.repeat("word ", 10), string.repeat("thought ", 5))
  assert kept(state)
    == [string.repeat("thought ", 5), string.repeat("word ", 10)]
}

pub fn a_session_without_a_choice_follows_the_default_test() -> Nil {
  use state <- with_state(None, live_output.Off)
  assert published(stream(state)) == #("", "")
}

/// A status change still reaches watchers of a reply that is not published.
pub fn off_keeps_publishing_other_events_test() -> Nil {
  use state <- with_state(Some(live_output.Off), live_output.Stream)
  let before = state.sequence
  let state =
    session_state.emit(state, view.Text("run", "m", "word"))
    |> session_state.emit(view.Note("origin", "a note"))
  assert state.sequence > before
}
