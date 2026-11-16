//// Owned startup for the warmer and memory former raw workers.
//// Business messages wait for runtime adoption. Runtime death ends the worker
//// at its next receive. Synchronous form or ping work has no hard deadline.
//// Returned startup errors and close confirm termination of the exact worker.

import albedo/harness/sdk/extension
import albedo_process/actor_call
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/result

/// The worker process's own view of its inbox and lifetime.
pub opaque type Running(message) {
  Running(
    inbox: Subject(message),
    control: Subject(Control),
    runtime: Pid,
    monitor: Monitor,
  )
}

/// Worker inbox and callbacks for explicit lifecycle attachment. Close
/// confirms the exact worker process is gone.
pub type Started(message) {
  Started(
    inbox: Subject(message),
    adopt: fn() -> Result(Nil, String),
    close: fn() -> Nil,
  )
}

type Control {
  Adopt(Pid, Subject(Result(Nil, String)))
}

type Lifecycle {
  Control(Control)
  OwnerDown
}

type Next(message) {
  Business(message)
  Lifecycle(Lifecycle)
}

type Startup(message) {
  Ready(Subject(message), Subject(Control))
  Stopped
}

/// Adoption is a mailbox round trip to an idle worker, never I/O.
const adopt_ms = 5000

/// Starts a worker that watches `owner`'s preparer and runtime before it
/// reports ready, and calls `run` only once the runtime adopts it.
pub fn start(
  owner: extension.PreparationOwner,
  run: fn(Running(message)) -> Nil,
  wait_ms: Int,
) -> Result(Started(message), Nil) {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let runtime = extension.runtime_owner(owner)
      let monitor = process.monitor(runtime)
      let preparer = process.monitor(extension.preparer(owner))
      let running =
        Running(process.new_subject(), process.new_subject(), runtime, monitor)
      process.send(ready, Ready(running.inbox, running.control))
      await_adoption(running, preparer, run)
    })
  let monitor = process.monitor(pid)
  let outcome =
    process.new_selector()
    |> process.select_map(ready, fn(message) { message })
    |> process.select_specific_monitor(monitor, fn(_) { Stopped })
    |> process.selector_receive(wait_ms)
  process.demonitor_process(monitor)
  case outcome {
    Ok(Ready(inbox, control)) ->
      Ok(Started(inbox, fn() { adopt(control) }, fn() { close(pid) }))
    _ -> {
      close(pid)
      // Readiness precedes this worker's DOWN, so this drain is final.
      let _ = process.receive(ready, 0)
      Error(Nil)
    }
  }
}

/// Starts a worker like `start` and packages an owned contribution whose
/// `observe` forwards each session event through `observed` to the worker.
/// Adoption and close are the started worker's own. A startup failure is
/// `Error(Nil)`; callers attach their own message with `replace_error`.
pub fn observer(
  owner: extension.PreparationOwner,
  run: fn(Running(message)) -> Nil,
  observed: fn(extension.Session, extension.SessionEvent) -> message,
  wait_ms: Int,
) -> Result(extension.Owned, Nil) {
  use started <- result.map(start(owner, run, wait_ms))
  let inbox = started.inbox
  extension.owned(
    extension.Managed(..extension.empty(), observe: fn(handle, event) {
      process.send(inbox, observed(handle, event))
    }),
    started.adopt,
    started.close,
  )
}

fn adopt(control: Subject(Control)) -> Result(Nil, String) {
  let caller = process.self()
  actor_call.try_call(control, adopt_ms, fn(reply) { Adopt(caller, reply) })
  |> result.replace_error("the worker did not acknowledge adoption")
  |> result.flatten
}

fn lifecycle(running: Running(message)) -> process.Selector(Lifecycle) {
  process.new_selector()
  |> process.select_map(running.control, Control)
  |> process.select_specific_monitor(running.monitor, fn(_) { OwnerDown })
}

fn acknowledge(
  running: Running(message),
  caller: Pid,
  reply: Subject(Result(Nil, String)),
) -> Bool {
  case caller == running.runtime && process.is_alive(running.runtime) {
    True -> True
    False -> {
      process.send(reply, Error("only the live runtime may adopt the worker"))
      False
    }
  }
}

fn await_adoption(
  running: Running(message),
  preparer: Monitor,
  run: fn(Running(message)) -> Nil,
) -> Nil {
  case
    lifecycle(running)
    |> process.select_specific_monitor(preparer, fn(_) { OwnerDown })
    |> process.selector_receive_forever
  {
    OwnerDown -> Nil
    Control(Adopt(caller, reply)) ->
      case acknowledge(running, caller, reply) {
        False -> await_adoption(running, preparer, run)
        True -> {
          process.demonitor_process(preparer)
          process.send(reply, Ok(Nil))
          run(running)
        }
      }
  }
}

/// Get the worker's business-message subject. Receive through `receive` so
/// the worker also observes runtime death and adoption control messages.
pub fn inbox(running: Running(message)) -> Subject(message) {
  running.inbox
}

/// Next business message, or Error once the runtime is gone.
pub fn receive(running: Running(message)) -> Result(message, Nil) {
  // A queued business message must not hide an already observed owner death.
  case process.is_alive(running.runtime) {
    False -> Error(Nil)
    True ->
      case
        lifecycle(running)
        |> process.map_selector(Lifecycle)
        |> process.select_map(running.inbox, Business)
        |> process.selector_receive_forever
      {
        Business(message) -> Ok(message)
        Lifecycle(OwnerDown) -> Error(Nil)
        Lifecycle(Control(Adopt(caller, reply))) -> {
          case acknowledge(running, caller, reply) {
            True -> process.send(reply, Ok(Nil))
            False -> Nil
          }
          receive(running)
        }
      }
  }
}

fn close(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  process.kill(pid)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
}
