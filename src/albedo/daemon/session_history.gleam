//// Transcript projection, provider attribution, and interrupted tool recovery.

import albedo/daemon/active_output
import albedo/daemon/conversation
import albedo/daemon/events as view
import albedo/daemon/http_history
import albedo/daemon/image_fit
import albedo/daemon/message_content
import albedo/daemon/projection
import albedo/daemon/session_state
import albedo/daemon/tool_results
import albedo/daemon/transcript
import albedo/harness/runtime
import albedo/openai_api/types
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

fn raw_inputs(entries: List(transcript.Entry)) -> List(types.Input) {
  list.map(entries, fn(entry) { entry.input })
}

pub fn projected_for(
  history: Option(List(transcript.Entry)),
  provider: String,
  protocol: types.Protocol,
) -> Result(List(types.Input), String) {
  case history {
    None -> Error("transcript is not loaded")
    Some(history) -> projection.for_model(history, provider, protocol)
  }
}

pub fn tag_unknown_provider(
  entries: List(transcript.Entry),
  provider: String,
) -> List(transcript.Entry) {
  case provider {
    "" -> entries
    provider ->
      list.map(entries, fn(entry) {
        case entry.provider {
          Some(_) -> entry
          None -> transcript.Entry(..entry, provider: Some(provider))
        }
      })
  }
}

/// Rows keep the profile name they were written under; the session's notes
/// say which profile renamed since owns them.
fn follow_renames(
  entries: List(transcript.Entry),
  renames: List(conversation.ProfileRename),
) -> List(transcript.Entry) {
  case renames {
    [] -> entries
    _ ->
      list.map(entries, fn(entry) {
        case entry.provider, entry.source {
          Some(name), Some(source) ->
            transcript.Entry(
              ..entry,
              provider: Some(conversation.renamed(renames, name, source.seq)),
            )
          _, _ -> entry
        }
      })
  }
}

/// Follows profiles renamed while this session was loaded: its own provider
/// and the rows it holds in memory.
pub fn rename_profiles(
  state: session_state.State(message),
  renames: List(#(String, String)),
) -> session_state.State(message) {
  let rename = fn(name) { list.key_find(renames, name) |> result.unwrap(name) }
  let history =
    option.map(
      state.history,
      list.map(_, fn(entry) {
        transcript.Entry(..entry, provider: option.map(entry.provider, rename))
      }),
    )
  session_state.State(
    ..state,
    info: conversation.Info(..state.info, provider: rename(state.info.provider)),
    history: history,
  )
}

/// Whether the transcript ends with calls no result answers, which only the
/// kernel that ran them can recover.
pub fn needs_kernel(history: Option(List(transcript.Entry))) -> Bool {
  case history {
    Some(history) ->
      tool_results.unanswered(history |> list.reverse |> raw_inputs) != []
    None -> False
  }
}

pub fn recover_pending(
  host: runtime.Runtime,
  history: Option(List(transcript.Entry)),
  kernel: runtime.Session,
  images: types.ImageLimits,
) -> List(#(types.Input, Bool)) {
  let inputs = case history {
    Some(history) -> history |> list.reverse |> raw_inputs
    None -> []
  }
  tool_results.unanswered(inputs)
  |> list.map(runtime.recover(host, kernel, _, images))
}

pub fn ensure_history(
  state: session_state.State(message),
) -> Result(session_state.State(message), String) {
  case state.history {
    Some(_) -> Ok(state)
    None -> {
      let ledger = runtime.ledger(state.host)
      use entries <- result.try(conversation.load_entries(ledger, state.info.id))
      use renames <- result.try(conversation.profile_renames(
        ledger,
        state.info.id,
      ))
      // Transcripts saved before results were kept beside their calls.
      let #(entries, moves) = tool_results.settle_entries(entries)
      use _ <- result.try(conversation.move_rows(ledger, state.info.id, moves))
      Ok(
        session_state.State(
          ..state,
          history: Some(
            entries
            |> follow_renames(renames)
            |> tag_unknown_provider(state.info.provider)
            |> list.reverse,
          ),
        ),
      )
    }
  }
}

pub fn remember(
  state: session_state.State(message),
  inputs: List(types.Input),
  timestamp: Int,
) -> session_state.State(message) {
  remember_response(state, inputs, timestamp, None)
}

/// `remember` for a commit queued behind others: `boundary` is the history
/// as that commit left it, read on the writer, since later commits may have
/// landed by the time the session takes it up.
pub fn remember_committed(
  state: session_state.State(message),
  inputs: List(types.Input),
  timestamp: Int,
  boundary: conversation.Snapshot,
) -> session_state.State(message) {
  remember_with(state, inputs, timestamp, None, None, Ok(boundary))
}

/// Remembers image fits as `conversation.commit_fits` wrote them: the copies
/// stand in for every earlier image, and each note follows.
pub fn remember_fits(
  state: session_state.State(message),
  fits: List(transcript.ImageFit),
  timestamp: Int,
  boundary: conversation.Snapshot,
) -> session_state.State(message) {
  let history =
    option.map(state.history, fn(history) {
      list.map(history, fn(entry) {
        transcript.Entry(
          ..entry,
          input: list.fold(fits, entry.input, image_fit.apply),
        )
      })
    })
  session_state.State(..state, history:)
  |> remember_committed(
    list.map(fits, fn(fit) { types.User(fit.note) }),
    timestamp,
    boundary,
  )
}

/// Remembers committed inputs as `conversation.commit_response` wrote them.
pub fn remember_response(
  state: session_state.State(message),
  inputs: List(types.Input),
  timestamp: Int,
  thought_ms: Option(Int),
) -> session_state.State(message) {
  remember_with(
    state,
    inputs,
    timestamp,
    thought_ms,
    None,
    conversation.snapshot(runtime.ledger(state.host), state.info.id),
  )
}

/// `remember_response` with the boundary its commit left, read on the writer.
pub fn remember_response_committed(
  state: session_state.State(message),
  inputs: List(types.Input),
  timestamp: Int,
  thought_ms: Option(Int),
  boundary: conversation.Snapshot,
  phase: Option(String),
) -> session_state.State(message) {
  remember_with(state, inputs, timestamp, thought_ms, phase, Ok(boundary))
}

fn remember_with(
  state: session_state.State(message),
  inputs: List(types.Input),
  timestamp: Int,
  thought_ms: Option(Int),
  phase: Option(String),
  boundary: Result(conversation.Snapshot, String),
) -> session_state.State(message) {
  let entries =
    conversation.response_entries(
      inputs,
      Some(timestamp),
      Some(state.info.provider),
      thought_ms,
      phase,
    )
  // Committed rows keep their identities in the live cache too, so reconnects
  // recover the same admission metadata before any eviction or restart.
  let entries = case timestamp, inputs {
    0, _ | _, [] -> entries
    _, _ ->
      case boundary {
        Error(_) -> entries
        Ok(conversation.Snapshot(upper: last, ..)) -> {
          let first = last - list.length(entries) + 1
          let #(_, entries) =
            list.map_fold(entries, first, fn(seq, entry) {
              #(
                seq + 1,
                transcript.Entry(
                  ..entry,
                  source: Some(transcript.SourceRef(state.info.id, seq)),
                ),
              )
            })
          entries
        }
      }
  }
  // An unloaded transcript stays unloaded: the entries are already durable and
  // the next load reads them. Starting a list here would pass a transcript of
  // only these entries off as the whole conversation.
  let state = case state.history {
    Some(history) ->
      session_state.State(
        ..state,
        history: Some(settle_recent(
          list.append(list.reverse(entries), history),
          inputs,
        )),
      )
    None -> state
  }
  // A zero timestamp is a candidate projection, not a commit.
  case timestamp, inputs {
    0, _ | _, [] -> state
    _, _ ->
      publish_committed(
        state,
        boundary,
        list.length(entries),
        list.any(inputs, fn(input) {
          case input {
            types.Assistant(_) | types.Replay(_) -> True
            _ -> False
          }
        }),
        list.any(inputs, fn(input) {
          case input {
            types.ToolOutput(_, _, _) -> False
            _ -> True
          }
        }),
      )
  }
}

/// Newest-first `history` with the results in `inputs` settled beside their
/// calls, as `conversation` settles the saved rows: from the oldest of the
/// latest calls they answer.
fn settle_recent(
  history: List(transcript.Entry),
  inputs: List(types.Input),
) -> List(transcript.Entry) {
  let answered = tool_results.answered(inputs)
  case reach(history, answered, 0, 0) {
    0 -> history
    depth -> {
      let #(recent, older) = list.split(history, depth)
      let #(recent, _) = tool_results.settle_entries(list.reverse(recent))
      list.append(list.reverse(recent), older)
    }
  }
}

/// How many newest entries reach back to the latest call of every id found.
fn reach(
  history: List(transcript.Entry),
  ids: List(String),
  depth: Int,
  reached: Int,
) -> Int {
  case ids, history {
    [], _ | _, [] -> reached
    _, [entry, ..rest] -> {
      let found =
        message_content.calls(entry.input)
        |> list.map(fn(call) { call.id })
        |> list.filter(list.contains(ids, _))
      case found {
        [] -> reach(rest, ids, depth + 1, reached)
        _ ->
          reach(
            rest,
            list.filter(ids, fn(id) { !list.contains(found, id) }),
            depth + 1,
            depth + 1,
          )
      }
    }
  }
}

/// Project committed rows through the same native history projection as GET.
/// Only the newly durable range is read; a loaded transcript is never required.
fn publish_committed(
  state: session_state.State(message),
  boundary: Result(conversation.Snapshot, String),
  count: Int,
  replace_live: Bool,
  publish_rows: Bool,
) -> session_state.State(message) {
  let state = session_state.flush_output(state)
  let live = case replace_live {
    True -> active_output.kinds(state.active_output)
    False -> []
  }
  let ids = list.map(live, fn(segment) { segment.0 })
  // This runs only after a durable commit; a failed projection read cannot
  // leave its provisional prefix beside the already committed history.
  let state = case replace_live {
    True ->
      session_state.State(
        ..state,
        active_output: active_output.retire(state.active_output),
      )
    False -> state
  }
  case boundary {
    Error(reason) ->
      session_state.emit(
        state,
        view.Failure(None, "history_publication_failed", reason),
      )
    Ok(snapshot) -> {
      let state = case publish_rows {
        True ->
          publish_range(state, snapshot, snapshot.upper - count, 0, True, live).0
        False -> state
      }
      session_state.emit(
        state,
        view.Committed(snapshot.upper, ids, replace_live),
      )
    }
  }
}

/// `live` holds the provisional segments not yet claimed by a published
/// entry. Text segment IDs end in output and content indexes, so each
/// assistant entry claims one output item's content segments.
fn publish_range(
  state: session_state.State(message),
  snapshot: conversation.Snapshot,
  after: Int,
  continuation_after: Int,
  include_rows: Bool,
  live: List(#(String, String)),
) -> #(session_state.State(message), List(#(String, String))) {
  case
    conversation.read_range(
      runtime.ledger(state.host),
      conversation.Range(
        snapshot,
        conversation.After(after),
        200,
        continuation_after,
      ),
    )
  {
    Error(error) -> #(
      session_state.emit(
        state,
        view.Failure(None, "history_publication_failed", error),
      ),
      live,
    )
    Ok(page) -> {
      let #(state, live) =
        list.fold(http_history.project(page), #(state, live), fn(acc, entry) {
          case include_rows || entry.kind == "continuation" {
            False -> acc
            True -> publish_entry(acc.0, entry, acc.1)
          }
        })
      let marker =
        list.fold(page.continuations, continuation_after, fn(acc, marker) {
          int.max(acc, marker.order)
        })
      case page.more_continuations, page.has_more {
        True, _ ->
          case marker > continuation_after {
            True -> publish_range(state, snapshot, after, marker, False, live)
            False -> #(
              session_state.emit(
                state,
                view.Failure(
                  None,
                  "history_publication_failed",
                  "continuation page made no progress",
                ),
              ),
              live,
            )
          }
        False, True -> {
          let position =
            list.last(page.entries)
            |> result.map(fn(row) { row.source.seq })
            |> result.unwrap(after)
          case position > after {
            True -> publish_range(state, snapshot, position, marker, True, live)
            False -> #(state, live)
          }
        }
        False, False -> #(state, live)
      }
    }
  }
}

fn publish_entry(
  state: session_state.State(message),
  entry: http_history.Entry,
  live: List(#(String, String)),
) -> #(session_state.State(message), List(#(String, String))) {
  let claims = case entry.kind {
    "assistant" if entry.parts != [] -> "text"
    "thinking" -> "thinking"
    _ -> ""
  }
  let group =
    list.find(live, fn(segment) { segment.1 == claims })
    |> result.map(fn(segment) {
      segment.0
      |> string.split(":")
      |> list.reverse
      |> list.drop(1)
      |> list.reverse
      |> string.join(":")
    })
  let #(claimed, rest) =
    list.partition(live, fn(segment) {
      segment.1 == claims
      && case group {
        Ok(prefix) -> string.starts_with(segment.0, prefix <> ":")
        Error(_) -> False
      }
    })
  case entry.kind {
    "tool_call" | "tool_result" -> #(state, live)
    _ -> #(
      session_state.emit(
        state,
        view.Message(entry, list.map(claimed, fn(segment) { segment.0 })),
      ),
      rest,
    )
  }
}
