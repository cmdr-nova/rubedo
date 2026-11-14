//// The daemon's end of `sdk/session_control`: the coordinator the session
//// registry installs as it starts, and the `Control` the host binds into
//// `host.Context.control` and `extension.Daemon.control`. Daemon modules that
//// cannot import the registry, such as a session's commands, call it here.

import albedo/harness/sdk/session_control.{type Op, type Reply}

/// Ask the installed coordinator. With no handler installed, or when the
/// handler crashes, this returns an error instead of crashing the caller.
@external(erlang, "albedo_agents", "call")
pub fn call(op: Op) -> Result(Reply, String)

/// Install the coordinator's handler. The session registry calls this once as
/// it starts.
@external(erlang, "albedo_agents", "register")
pub fn register(handler: fn(Op) -> Result(Reply, String)) -> Nil
