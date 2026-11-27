//// Typed operations on the daemon's session coordinator: start a child or a
//// peer, stop or close one, see whether it runs, and list models. The
//// coordinator is the daemon's session registry. Its admission semantics stay
//// with that owner. The host passes it to extensions as a `Control` in
//// `host.Context.control` and `extension.Daemon.control`. Extensions call the
//// typed functions below with that `Control` and never send `Op` values
//// themselves.

import albedo_sdk/prompts
import albedo_sdk/session_identity
import albedo_sdk/session_info
import gleam/json
import gleam/option.{type Option}
import gleam/result

/// What the coordinator is asked. Only this module and the daemon build these.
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
    cyber_access: Option(String),
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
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
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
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
  Spawned(member: session_identity.Member)
  Started(info: session_info.Info)
  RunningState(Bool)
  Stopped(Bool)
  Closed
  Switched(model: String, pending: Bool)
  AvailableModels(List(String))
  RestartedKernel(report: json.Json)
}

/// The coordinator, as the host supplies it. It runs in the caller's process
/// and answers an error, never a crash, when the coordinator is unavailable or
/// fails mid-call.
pub type Control =
  fn(Op) -> Result(Reply, String)

pub type Child {
  Child(
    parent: String,
    name: String,
    task: String,
    model: String,
    effort: Option(String),
    cwd: String,
    verifier: String,
    cyber_access: Option(String),
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
  )
}

pub type Peer {
  Peer(
    caller: String,
    task: String,
    name: String,
    model: String,
    cwd: String,
    role: String,
    effort: Option(String),
    prompts: Option(prompts.PromptSet),
    assistant_name: Option(String),
  )
}

/// Ask the coordinator to create and start a named child with its task and
/// optional model settings. Return its family membership, or the coordinator
/// error. The coordinator owns family limits and admission.
pub fn spawn(
  control: Control,
  child: Child,
) -> Result(session_identity.Member, String) {
  use reply <- result.try(
    control(Spawn(
      child.parent,
      child.name,
      child.task,
      child.model,
      child.effort,
      child.cwd,
      child.verifier,
      child.cyber_access,
      child.prompts,
      child.assistant_name,
    )),
  )
  case reply {
    Spawned(member) -> Ok(member)
    _ -> Error("spawn answered unexpectedly")
  }
}

/// Ask the coordinator to start a peer session on behalf of the caller.
/// Return session metadata, or the coordinator's admission or startup error.
pub fn start(
  control: Control,
  peer: Peer,
) -> Result(session_info.Info, String) {
  use reply <- result.try(
    control(Start(
      peer.caller,
      peer.task,
      peer.name,
      peer.model,
      peer.cwd,
      peer.role,
      peer.effort,
      peer.prompts,
      peer.assistant_name,
    )),
  )
  case reply {
    Started(info) -> Ok(info)
    _ -> Error("start answered unexpectedly")
  }
}

/// Ask which model IDs the session may use under the optional access choice.
/// Transport errors propagate; an unexpected reply returns an empty list.
pub fn models(
  control: Control,
  session: String,
  cyber_access: Option(String),
) -> Result(List(String), String) {
  use reply <- result.map(control(Models(session, cyber_access)))
  case reply {
    AvailableModels(models) -> models
    _ -> []
  }
}

/// Request a model change on behalf of `caller`. Return the resolved model
/// and whether the change is pending. Coordinator refusals propagate.
pub fn switch(
  control: Control,
  caller: String,
  session: String,
  model: String,
) -> Result(#(String, Bool), String) {
  use reply <- result.try(control(Switch(caller, session, model)))
  case reply {
    Switched(model, pending) -> Ok(#(model, pending))
    _ -> Error("switch answered unexpectedly")
  }
}

/// Ask the coordinator to close a session. Errors propagate; success means
/// the coordinator accepted the close operation, not deletion of its history.
pub fn close(control: Control, session: String) -> Result(Nil, String) {
  control(Close(session)) |> result.replace(Nil)
}

/// Whether an active turn was stopped, not whether the session was deleted.
pub fn stop(control: Control, session: String) -> Result(Bool, String) {
  use reply <- result.map(control(Stop(session)))
  case reply {
    Stopped(running) -> running
    _ -> False
  }
}

/// A last-known observation. A failed coordinator lookup reports not running.
pub fn running(control: Control, session: String) -> Bool {
  case control(Running(session)) {
    Ok(RunningState(running)) -> running
    _ -> False
  }
}
