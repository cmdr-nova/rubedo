//// The daemon's end of `sdk/session_control`: the coordinator the session
//// registry installs as it starts, and the `Control` the host binds into
//// `host.Context.control` and `extension.Daemon.control`. Daemon modules that
//// cannot import the registry, such as a session's commands, call it here.
////
//// Calls come from kernel host routes and HTTP request processes, outside
//// every actor, so the handler lives in a shared table rather than in a
//// process the caller would have to find.

import albedo/daemon/keyed
import albedo/harness/sdk/session_control.{type Op, type Reply}

/// The table holding the one coordinator handler, under `Handler`.
type Table {
  AlbedoAgents
}

type Key {
  Handler
}

/// Ask the installed coordinator. With no handler installed, or when the
/// handler crashes, this returns an error instead of crashing the caller.
pub fn call(op: Op) -> Result(Reply, String) {
  keyed.call(
    AlbedoAgents,
    Handler,
    fn(handler: fn(Op) -> Result(Reply, String)) { handler(op) },
    missing: Error("agents are unavailable"),
    crashed: Error("agents are unavailable; outcome unknown"),
  )
}

/// Install the coordinator's handler. The session registry calls this once as
/// it starts.
pub fn register(handler: fn(Op) -> Result(Reply, String)) -> Nil {
  keyed.register(AlbedoAgents, Handler, handler)
}
