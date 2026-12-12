//// Owners for the MCP lifecycle tests: a runtime process that runs jobs
//// the test hands it, so adoption comes from the real runtime, and waits for
//// a process's end. Also the context the daemon hands MCP routes.

import albedo/kernel/resources
import albedo/session/command_state
import albedo/session/family as daemon_family
import albedo/session/inbox
import albedo/session/session_control
import albedo/storage/mail
import albedo/workspace/worktree
import albedo_sdk/host
import albedo_sdk/peers
import albedo_sdk/storage
import albedo_sdk/store
import gleam/erlang/process.{type Pid, type Subject}
import gleam/option.{None}

pub type Runtime {
  Runtime(pid: Pid, jobs: Subject(fn() -> Nil))
}

pub fn start_runtime() -> Runtime {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let jobs = process.new_subject()
      process.send(ready, jobs)
      serve(jobs)
    })
  let assert Ok(jobs) = process.receive(ready, 5000)
  Runtime(pid, jobs)
}

fn serve(jobs: Subject(fn() -> Nil)) -> Nil {
  let job = process.receive_forever(jobs)
  job()
  serve(jobs)
}

/// Runs `job` in the runtime process and answers its value.
pub fn on_runtime(runtime: Runtime, job: fn() -> value) -> value {
  let reply = process.new_subject()
  process.send(runtime.jobs, fn() { process.send(reply, job()) })
  let assert Ok(value) = process.receive(reply, 15_000)
  value
}

/// Waits up to ten seconds for the monitored process to end, answering its
/// exit reason.
pub fn down(monitor: process.Monitor) -> process.ExitReason {
  let assert Ok(reason) =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(down) {
      case down {
        process.ProcessDown(reason:, ..) -> reason
        process.PortDown(reason:, ..) -> reason
      }
    })
    |> process.selector_receive(10_000)
  reason
}

/// Kills `pid` and waits for it to end. A process already gone returns.
pub fn kill_wait(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  let _ = down(monitor)
  Nil
}

/// The context the daemon hands an extension's routes, with everything these
/// tests do not exercise left inert.
pub fn route_context(
  ledger: store.Store,
  scope: storage.Storage,
  owner: String,
) -> host.Context {
  host.Context(
    inbox.extension_inbox(),
    mail.letters(),
    owner,
    "/tmp",
    [],
    worktree.capability([], []),
    [],
    fn(_) { Nil },
    fn(_, _, _) { Error("no shell output") },
    fn(_, _, _) { Error("no mail") },
    fn(_, _, _) { Ok(None) },
    daemon_family.correspondents(ledger),
    command_state.context(owner),
    session_control.call,
    fn(_, _) { Error("no cell media") },
    resources.capability(),
    worktree.origins(),
    peers.empty(),
    fn(_, _, _) { Nil },
    scope,
    fn() { Error(Nil) },
  )
}
