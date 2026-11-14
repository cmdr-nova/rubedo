//// Session state for commands that run outside the session actor. Each
//// session actor registers the closure that answers its `command.StateOp`s,
//// and `context` reaches it by session id.
////
//// The host hands extensions this access through their contexts: a lookup by
//// session id on `extension.Daemon`, and a context bound to the calling
//// session on `host.Context`. Core calls `context` directly.

import albedo/harness/sdk/command
import gleam/json

/// The command context for `session`. Its state calls serialize through the
/// session's actor, and answer "session unavailable" when that session has no
/// actor here.
pub fn context(session: String) -> command.Context {
  command.Context(fn(op) { call(session, op) })
}

/// Answer `session`'s state operations with `state_op` until `forget`.
@external(erlang, "albedo_commands", "register")
pub fn register(
  session: String,
  state_op: fn(command.StateOp) -> Result(json.Json, String),
) -> Nil

@external(erlang, "albedo_commands", "forget")
pub fn forget(session: String) -> Nil

@external(erlang, "albedo_commands", "call")
fn call(session: String, op: command.StateOp) -> Result(json.Json, String)
