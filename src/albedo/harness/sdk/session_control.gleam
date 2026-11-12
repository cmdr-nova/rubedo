//// Typed operations on the daemon's session coordinator. Transport errors and
//// admission semantics remain with that owner; callers never send its messages.

import albedo/daemon/agents
import albedo/daemon/session_notes
import albedo/daemon/store
import albedo/harness/sdk/session_identity
import albedo/harness/sdk/session_info
import gleam/option.{type Option}
import gleam/result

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
  )
}

/// Ask the coordinator to create and start a named child with its task and
/// optional model settings. Return its family membership, or the coordinator
/// error. The coordinator owns family limits and admission.
pub fn spawn(child: Child) -> Result(session_identity.Member, String) {
  use reply <- result.try(
    agents.call(agents.Spawn(
      child.parent,
      child.name,
      child.task,
      child.model,
      child.effort,
      child.cwd,
      child.verifier,
      child.cyber_access,
    )),
  )
  case reply {
    agents.Spawned(member) -> Ok(member)
    _ -> Error("spawn answered unexpectedly")
  }
}

/// Ask the coordinator to start a peer session on behalf of the caller.
/// Return session metadata, or the coordinator's admission or startup error.
pub fn start(peer: Peer) -> Result(session_info.Info, String) {
  use reply <- result.try(
    agents.call(agents.Start(
      peer.caller,
      peer.task,
      peer.name,
      peer.model,
      peer.cwd,
      peer.role,
      peer.effort,
    )),
  )
  case reply {
    agents.Started(info) -> Ok(info)
    _ -> Error("start answered unexpectedly")
  }
}

/// Ask which model IDs the session may use under the optional access choice.
/// Transport errors propagate; an unexpected reply returns an empty list.
pub fn models(
  session: String,
  cyber_access: Option(String),
) -> Result(List(String), String) {
  use reply <- result.map(agents.call(agents.Models(session, cyber_access)))
  case reply {
    agents.AvailableModels(models) -> models
    _ -> []
  }
}

/// Request a model change on behalf of `caller`. Return the resolved model
/// and whether the change is pending. Coordinator refusals propagate.
pub fn switch(
  caller: String,
  session: String,
  model: String,
) -> Result(#(String, Bool), String) {
  use reply <- result.try(agents.call(agents.Switch(caller, session, model)))
  case reply {
    agents.Switched(model, pending) -> Ok(#(model, pending))
    _ -> Error("switch answered unexpectedly")
  }
}

/// Ask the coordinator to close a session. Errors propagate; success means
/// the coordinator accepted the close operation, not deletion of its history.
pub fn close(session: String) -> Result(Nil, String) {
  agents.call(agents.Close(session)) |> result.replace(Nil)
}

/// Whether an active turn was stopped, not whether the session was deleted.
pub fn stop(session: String) -> Result(Bool, String) {
  use reply <- result.map(agents.call(agents.Stop(session)))
  case reply {
    agents.Stopped(running) -> running
    _ -> False
  }
}

/// A last-known observation. A failed coordinator lookup reports not running.
pub fn running(session: String) -> Bool {
  case agents.call(agents.Running(session)) {
    Ok(agents.RunningState(running)) -> running
    _ -> False
  }
}

/// Records a note through the owning actor when loaded, or durable storage
/// otherwise. It does not start a model turn.
pub fn record_note(
  ledger: store.Store,
  session: String,
  text: String,
) -> Result(Nil, String) {
  session_notes.record(ledger, session, text)
}
