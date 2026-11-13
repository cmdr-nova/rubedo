//// Recovery policy for the native MCP watcher. The watcher process owns this
//// value; clocks, probes, receives and refresh callbacks stay with that process.

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}

pub opaque type State {
  State(reasons: List(String), retry_ms: Int, wait_ms: Int, next_ms: Int)
}

pub fn new(retry_ms: Int, now_ms: Int) -> State {
  State([], retry_ms, retry_ms, now_ms + retry_ms)
}

pub fn changed(state: State, name: String) -> State {
  State(
    ..state,
    reasons: list.append(state.reasons, [
      "MCP server " <> name <> " changed what it offers",
    ]),
  )
}

/// A queued turn end survives later activity in the same mailbox burst.
pub fn coalesce(turn_ended: Bool, later_ended: Bool) -> Bool {
  turn_ended || later_ended
}

pub fn should_probe(state: State, has_offline: Bool, now_ms: Int) -> Bool {
  state.reasons == [] && has_offline && now_ms >= state.next_ms
}

/// Called after all probes finish, using their completion time for the deadline.
pub fn probed(state: State, reachable: List(String), now_ms: Int) -> State {
  case reachable {
    [] ->
      State(
        ..state,
        next_ms: now_ms + state.wait_ms,
        wait_ms: int.min(state.wait_ms * 2, state.retry_ms * 20),
      )
    names ->
      State(
        ..state,
        reasons: list.map(names, fn(name) {
          "MCP server " <> name <> " is reachable again"
        }),
        wait_ms: state.retry_ms,
        next_ms: now_ms,
      )
  }
}

/// Keep the reason pending until replacement closes this watcher. A refresh
/// request does not acknowledge that the session has applied it.
pub fn refresh_reason(state: State, turn_ended: Bool) -> Option(String) {
  case turn_ended, state.reasons {
    True, [reason, ..] -> Some(reason)
    _, _ -> None
  }
}
