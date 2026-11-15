//// Session state for commands that run outside the session actor. Each
//// session actor registers the closure that answers its `command.StateOp`s,
//// and `context` reaches it by session id.
////
//// The host hands extensions this access through their contexts: a lookup by
//// session id on `extension.Daemon`, and a context bound to the calling
//// session on `host.Context`. Core calls `context` directly.

import albedo/daemon/keyed
import albedo/harness/sdk/command
import gleam/json
import gleam/option.{None}

/// The command context for `session`. Its state calls serialize through the
/// session's actor, and answer "session unavailable" when that session has no
/// actor here.
pub fn context(session: String) -> command.Context {
  command.Context(fn(op) { call(session, op) }, session, None)
}

/// The table from session id to the state closure its actor registered.
type Table {
  AlbedoCommands
}

/// Answer `session`'s state operations with `state_op` until `forget`.
pub fn register(
  session: String,
  state_op: fn(command.StateOp) -> Result(json.Json, String),
) -> Nil {
  keyed.register(AlbedoCommands, session, state_op)
}

pub fn forget(session: String) -> Nil {
  keyed.forget(AlbedoCommands, session)
}

/// The registered closure's answer, or an error when the session is not here.
/// A crash may follow a timeout whose message still runs later, so it names
/// the outcome as unknown rather than failed.
fn call(session: String, op: command.StateOp) -> Result(json.Json, String) {
  keyed.call(
    AlbedoCommands,
    session,
    fn(state_op: fn(command.StateOp) -> Result(json.Json, String)) {
      state_op(op)
    },
    missing: Error("session unavailable"),
    crashed: Error("session state call failed; outcome unknown"),
  )
}
