//// What an agent may ask of the daemon that only the session registry can do:
//// start a child, stop or close one, see whether it runs, and list models.
//// Extensions reach the registry through this seam, so the harness never
//// imports the server; the server registers the handler when it starts.

import albedo/daemon/conversation
import albedo/harness/sdk/session_identity as identity
import gleam/json
import gleam/option.{type Option}

pub type Op {
  /// `parent` starts a child named `name` on `model` ("" for its own) with
  /// `task` as its first letter. An optional `effort` overrides the model's
  /// default reasoning effort.
  Spawn(
    parent: String,
    name: String,
    task: String,
    model: String,
    effort: Option(String),
    cwd: String,
    verifier: String,
    cyber_access: option.Option(String),
  )
  /// Start a root peer owned by the caller.
  Start(
    caller: String,
    task: String,
    name: String,
    model: String,
    cwd: String,
    role: String,
    effort: Option(String),
  )
  /// Switch an owned session at its next model request.
  Switch(caller: String, session: String, model: String)
  /// Interrupt a running turn; the session and its work stay.
  Stop(session: String)
  /// Stop, mark closed, and release the kernel. Transcript and files stay.
  Close(session: String)
  /// Whether a session is running a turn right now.
  Running(session: String)
  /// The models a child of `session` may run on.
  Models(session: String, cyber_access: Option(String))
  /// Replace `session`'s kernel with an empty one; `by` names the agent
  /// that asked, None for the user.
  RestartKernel(session: String, by: Option(String))
}

pub type Reply {
  Spawned(member: identity.Member)
  Started(info: conversation.Info)
  RunningState(Bool)
  Stopped(Bool)
  Closed
  Switched(model: String, pending: Bool)
  AvailableModels(List(String))
  RestartedKernel(report: json.Json)
}

@external(erlang, "albedo_agents", "call")
pub fn call(op: Op) -> Result(Reply, String)

@external(erlang, "albedo_agents", "register")
pub fn register(handler: fn(Op) -> Result(Reply, String)) -> Nil
