//// The processes an MCP preparation allocates for its runtime: one
//// connector per server and the watcher. Each monitors the preparer and the
//// runtime before it initializes or reports ready. Until the runtime adopts
//// it, it answers only adoption and stop, and leaves business messages
//// queued. Adoption drops the preparer monitor; the runtime monitor stays.
//// The death of a watched owner, or a stop, runs the process's own cleanup.
////
//// Owned processes trap exits, so a linked dial or refresh worker that
//// crashes settles its attempt instead of ending its connector, and killing
//// the connector still ends its linked workers.

import albedo/actor_call
import albedo/harness/extensions/mcp/endpoint
import albedo/harness/sdk/extension
import albedo/harness/sdk/log
import albedo_clock
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// How long a start waits for readiness and an adoption for its answer.
/// Both are mailbox round trips to a process doing no I/O.
const start_ms = 5000

const adopt_ms = 5000

/// The extra time close gives every stopping process together.
const close_slack_ms = 500

pub type Control {
  /// `caller` claims to be the runtime; anyone else is refused.
  Adopt(caller: Pid, reply: Subject(Result(Nil, String)))
  Stop
}

/// What closes and adopts an owned process.
pub opaque type Handle {
  Handle(pid: Pid, control: Subject(Control))
}

/// The owned process's view of its own lifetime.
pub opaque type Lifetime {
  Lifetime(
    control: Subject(Control),
    preparer: Option(Monitor),
    runtime: Pid,
    runtime_monitor: Monitor,
  )
}

/// A lifetime event an owned process's loop receives.
pub type Signal {
  Adoption(caller: Pid, reply: Subject(Result(Nil, String)))
  /// Stop, or the death of the preparer before adoption or of the runtime.
  Ended
}

const not_runtime = "MCP adoption caller is not its runtime"

/// Starts an owned process for `owner`. `initialise` runs in the new process
/// after both monitors exist; its `ready` value comes back here. `run`
/// starts once the runtime adopts it; `stop` cleans up a process that ends
/// before adoption. Error when initialization fails or does not finish.
pub fn start(
  owner: extension.PreparationOwner,
  initialise: fn() -> Result(#(state, ready), Nil),
  run: fn(state, Lifetime) -> Nil,
  stop: fn(state) -> Nil,
) -> Result(#(Handle, ready), Nil) {
  let started = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      process.trap_exits(True)
      let preparer = process.monitor(extension.preparer(owner))
      let runtime = extension.runtime_owner(owner)
      let runtime_monitor = process.monitor(runtime)
      let control = process.new_subject()
      case initialise() {
        Error(Nil) -> Nil
        Ok(#(state, ready)) -> {
          process.send(started, #(control, ready))
          let lifetime =
            Lifetime(control, Some(preparer), runtime, runtime_monitor)
          await_adoption(state, lifetime, run, stop)
        }
      }
    })
  let monitor = process.monitor(pid)
  let outcome =
    process.new_selector()
    |> process.select_map(started, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive(albedo_clock.delay_ms(start_ms))
  case outcome {
    Ok(Ok(#(control, ready))) -> {
      process.demonitor_process(monitor)
      Ok(#(Handle(pid, control), ready))
    }
    Ok(Error(Nil)) -> {
      process.demonitor_process(monitor)
      Error(Nil)
    }
    Error(Nil) -> {
      process.kill(pid)
      await_down(
        pid,
        monitor,
        albedo_clock.monotonic_ms() + albedo_clock.delay_ms(endpoint.close_ms),
      )
      // Readiness precedes the DOWN just consumed, so this drain is final.
      let _ = process.receive(started, 0)
      Error(Nil)
    }
  }
}

fn await_adoption(
  state: state,
  lifetime: Lifetime,
  run: fn(state, Lifetime) -> Nil,
  stop: fn(state) -> Nil,
) -> Nil {
  case process.selector_receive_forever(signals(lifetime)) {
    Ended -> stop(state)
    Adoption(caller, reply) if caller == lifetime.runtime -> {
      case lifetime.preparer {
        Some(preparer) -> process.demonitor_process(preparer)
        None -> Nil
      }
      process.send(reply, Ok(Nil))
      run(state, Lifetime(..lifetime, preparer: None))
    }
    Adoption(_, reply) -> {
      process.send(reply, Error(not_runtime))
      await_adoption(state, lifetime, run, stop)
    }
  }
}

/// The lifetime events an owned process must keep receiving: control
/// messages and the death of the owners it still watches.
pub fn signals(lifetime: Lifetime) -> process.Selector(Signal) {
  let selector =
    process.new_selector()
    |> process.select_map(lifetime.control, fn(control) {
      case control {
        Adopt(caller, reply) -> Adoption(caller, reply)
        Stop -> Ended
      }
    })
    |> process.select_specific_monitor(lifetime.runtime_monitor, fn(_) { Ended })
  case lifetime.preparer {
    Some(preparer) ->
      process.select_specific_monitor(selector, preparer, fn(_) { Ended })
    None -> selector
  }
}

/// Answers a repeated adoption: the runtime again is accepted, anyone else
/// refused.
pub fn acknowledge(
  lifetime: Lifetime,
  caller: Pid,
  reply: Subject(Result(Nil, String)),
) -> Nil {
  case caller == lifetime.runtime {
    True -> process.send(reply, Ok(Nil))
    False -> process.send(reply, Error(not_runtime))
  }
}

/// Adopts the process for the calling process, which must be its runtime.
pub fn adopt(handle: Handle) -> Result(Nil, String) {
  let caller = process.self()
  case
    actor_call.try_call(
      handle.control,
      albedo_clock.delay_ms(adopt_ms),
      fn(reply) { Adopt(caller, reply) },
    )
  {
    Ok(answer) -> answer
    Error(actor_call.TimedOut) -> Error("MCP adoption timed out")
    Error(actor_call.CalleeDown) -> Error("MCP owner exited before adoption")
  }
}

pub fn pid(handle: Handle) -> Pid {
  handle.pid
}

/// Asks the process to stop, without waiting.
pub fn stop(handle: Handle) -> Nil {
  process.send(handle.control, Stop)
}

/// Stops every process and waits for each within one shared deadline,
/// killing any still alive at it. Closing processes already gone returns at
/// once, so close is idempotent.
pub fn close(handles: List(Handle)) -> Nil {
  let stopping =
    list.map(handles, fn(handle) { #(handle, process.monitor(handle.pid)) })
  list.each(stopping, fn(entry) { stop(entry.0) })
  let deadline =
    albedo_clock.monotonic_ms()
    + albedo_clock.delay_ms(endpoint.close_ms + close_slack_ms)
  list.each(stopping, fn(entry) {
    await_down({ entry.0 }.pid, entry.1, deadline)
  })
}

/// Waits for `monitor`'s DOWN until `deadline`, then kills `pid` and waits
/// `close_ms` more. A killed connector's clients close on their own owner
/// DOWN. A process that outlives that is logged.
pub fn await_down(pid: Pid, monitor: Monitor, deadline: Int) -> Nil {
  let down =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
  case
    process.selector_receive(
      down,
      int.max(0, deadline - albedo_clock.monotonic_ms()),
    )
  {
    Ok(Nil) -> Nil
    Error(Nil) -> {
      process.kill(pid)
      case
        process.selector_receive(down, albedo_clock.delay_ms(endpoint.close_ms))
      {
        Ok(Nil) -> Nil
        Error(Nil) -> {
          log.error("MCP cleanup unconfirmed for " <> string.inspect(pid))
          process.demonitor_process(monitor)
        }
      }
    }
  }
}
