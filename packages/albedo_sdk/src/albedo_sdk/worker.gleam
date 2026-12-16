//// Owned startup for session workers, MCP connectors, and watchers.
//// Business messages wait for runtime adoption. Adoption drops the preparer
//// monitor and retains the runtime monitor so runtime death ends the worker.
//// Returned startup errors and close confirm termination of the exact worker.

import albedo_clock
import albedo_env/log
import albedo_process
import albedo_process/actor_call
import albedo_sdk/extension
import gleam/bool
import gleam/erlang/process.{type Monitor, type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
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

/// Handle to an owned worker started with `spawn_owned`.
pub opaque type Handle {
  Handle(pid: Pid, control: Subject(OwnedControl))
}

/// The owned worker's view of its lifetime monitors and adoption channel.
pub opaque type Lifetime {
  Lifetime(
    control: Subject(OwnedControl),
    preparer: Option(Monitor),
    runtime: Pid,
    runtime_monitor: Monitor,
  )
}

/// A lifetime event received from `signals` by an owned worker's custom loop.
pub type Signal {
  Adoption(caller: Pid, reply: Subject(Result(Nil, String)))
  /// Stop, or the death of the preparer before adoption or of the runtime.
  Ended
}

type Control {
  Adopt(Pid, Subject(Result(Nil, String)))
}

type OwnedControl {
  OwnedAdopt(caller: Pid, reply: Subject(Result(Nil, String)))
  Stop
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

const owned_close_ms = 2500

const not_owned_runtime = "adoption caller is not its runtime"

/// Starts a worker that watches `owner`'s preparer and runtime before it
/// reports ready, and calls `run` only once the runtime adopts it.
pub fn start(
  owner: extension.PreparationOwner,
  run: fn(Running(message)) -> Nil,
  wait_ms: Int,
) -> Result(Started(message), Nil) {
  start_gated(owner, run, wait_ms, ungated)
}

/// Points in `start` where this package's tests hold or watch a worker.
@internal
pub type Gates {
  Gates(
    /// Runs in the starter once the worker is spawned.
    spawned: fn(Pid) -> Nil,
    /// Runs in the worker just before it reports ready.
    before_ready: fn() -> Nil,
    /// Runs in the worker just after it reports ready.
    after_ready: fn() -> Nil,
    /// When set, the starter runs it instead of waiting for readiness and
    /// then treats the start as failed.
    hold_start: Option(fn() -> Nil),
  )
}

const ungated =
  Gates(
    spawned: ignore_pid,
    before_ready: nothing,
    after_ready: nothing,
    hold_start: None,
  )

fn ignore_pid(_: Pid) -> Nil {
  Nil
}

fn nothing() -> Nil {
  Nil
}

/// `start`, with `gates` run at its readiness boundaries.
@internal
pub fn start_gated(
  owner: extension.PreparationOwner,
  run: fn(Running(message)) -> Nil,
  wait_ms: Int,
  gates: Gates,
) -> Result(Started(message), Nil) {
  let ready = process.new_subject()
  let pid =
    process.spawn_unlinked(fn() {
      let runtime = extension.runtime_owner(owner)
      let monitor = process.monitor(runtime)
      let preparer = process.monitor(extension.preparer(owner))
      let running =
        Running(process.new_subject(), process.new_subject(), runtime, monitor)
      gates.before_ready()
      process.send(ready, Ready(running.inbox, running.control))
      gates.after_ready()
      await_adoption(running, preparer, run)
    })
  gates.spawned(pid)
  let monitor = process.monitor(pid)
  let outcome = case gates.hold_start {
    Some(hold) -> {
      hold()
      Error(Nil)
    }
    None ->
      process.new_selector()
      |> process.select_map(ready, fn(message) { message })
      |> process.select_specific_monitor(monitor, fn(_) { Stopped })
      |> process.selector_receive(albedo_clock.delay_ms(wait_ms))
  }
  process.demonitor_process(monitor)
  case outcome {
    Ok(Ready(inbox, control)) ->
      Ok(Started(inbox, fn() { adopt(control) }, fn() { close(pid) }))
    _ -> {
      close(pid)
      // Readiness precedes this worker's DOWN, so this drain is final.
      let _drained = process.receive(ready, 0)
      Error(Nil)
    }
  }
}

/// Starts a trap-exit owned worker for `owner`. `initialise` runs in the new
/// process after both monitors exist; its `ready` value returns to the
/// starter. `run` enters once the runtime adopts it; `stop` cleans up when an
/// owner dies before adoption.
pub fn spawn_owned(
  owner: extension.PreparationOwner,
  wait_ms: Int,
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
          await_owned_adoption(state, lifetime, run, stop)
        }
      }
    })
  let monitor = process.monitor(pid)
  let outcome =
    process.new_selector()
    |> process.select_map(started, Ok)
    |> process.select_specific_monitor(monitor, fn(_) { Error(Nil) })
    |> process.selector_receive(albedo_clock.delay_ms(wait_ms))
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
      // nolint: albedo_process_kill -- Kills unlinked owned worker after startup timeout.
      process.kill(pid)
      await_down(
        pid,
        monitor,
        albedo_clock.monotonic_ms() + albedo_clock.delay_ms(owned_close_ms),
        owned_close_ms,
      )
      // Readiness precedes the DOWN just consumed, so this drain is final.
      let _drained = process.receive(started, 0)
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
  actor_call.try_call(control, albedo_clock.delay_ms(adopt_ms), fn(reply) {
    Adopt(caller, reply)
  })
  |> result.replace_error("the worker did not acknowledge adoption")
  |> result.flatten
}

/// Adopts an owned process started with `spawn_owned` for the calling
/// runtime process.
pub fn adopt_handle(handle: Handle) -> Result(Nil, String) {
  let caller = process.self()
  case
    actor_call.try_call(
      handle.control,
      albedo_clock.delay_ms(adopt_ms),
      fn(reply) { OwnedAdopt(caller, reply) },
    )
  {
    Ok(answer) -> answer
    Error(actor_call.TimedOut) -> Error("worker adoption timed out")
    Error(actor_call.CalleeDown) -> Error("worker exited before adoption")
  }
}

pub fn pid(handle: Handle) -> Pid {
  handle.pid
}

/// Asks the owned process to stop, without waiting.
pub fn stop(handle: Handle) -> Nil {
  process.send(handle.control, Stop)
}

/// Stops every owned process and waits for all within `grace_ms`, killing any
/// still alive at the deadline. Idempotent when processes are already gone.
pub fn close_all(handles: List(Handle), grace_ms: Int) -> Nil {
  let stopping =
    list.map(handles, fn(handle) { #(handle, process.monitor(handle.pid)) })
  list.each(stopping, fn(entry) { stop(entry.0) })
  let deadline = albedo_clock.monotonic_ms() + albedo_clock.delay_ms(grace_ms)
  list.each(stopping, fn(entry) {
    await_down({ entry.0 }.pid, entry.1, deadline, grace_ms)
  })
}

/// Waits for `monitor`'s DOWN until `deadline`, then kills `pid` and waits
/// `grace_ms` more.
pub fn await_down(
  pid: Pid,
  monitor: Monitor,
  deadline: Int,
  grace_ms: Int,
) -> Nil {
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
      // nolint: albedo_process_kill -- Kills unlinked owned worker after drain deadline.
      process.kill(pid)
      case process.selector_receive(down, albedo_clock.delay_ms(grace_ms)) {
        Ok(Nil) -> Nil
        Error(Nil) -> {
          log.error(
            "worker cleanup unconfirmed for " <> albedo_process.format_pid(pid),
          )
          process.demonitor_process(monitor)
        }
      }
    }
  }
}

/// The lifetime events an owned process keeps receiving: control messages
/// and the death of the owners it still watches.
pub fn signals(lifetime: Lifetime) -> process.Selector(Signal) {
  let selector =
    process.new_selector()
    |> process.select_map(lifetime.control, fn(control) {
      case control {
        OwnedAdopt(caller, reply) -> Adoption(caller, reply)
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
  case caller == lifetime.runtime && process.is_alive(lifetime.runtime) {
    True -> process.send(reply, Ok(Nil))
    False -> process.send(reply, Error(not_owned_runtime))
  }
}

fn await_owned_adoption(
  state: state,
  lifetime: Lifetime,
  run: fn(state, Lifetime) -> Nil,
  stop_state: fn(state) -> Nil,
) -> Nil {
  case process.selector_receive_forever(signals(lifetime)) {
    Ended -> stop_state(state)
    Adoption(caller, reply) if caller == lifetime.runtime ->
      complete_owned_adoption(state, lifetime, reply, run, stop_state)
    Adoption(_, reply) -> {
      process.send(reply, Error(not_owned_runtime))
      await_owned_adoption(state, lifetime, run, stop_state)
    }
  }
}

fn complete_owned_adoption(
  state: state,
  lifetime: Lifetime,
  reply: Subject(Result(Nil, String)),
  run: fn(state, Lifetime) -> Nil,
  stop_state: fn(state) -> Nil,
) -> Nil {
  use <- bool.lazy_guard(
    when: !process.is_alive(lifetime.runtime),
    return: fn() {
      process.send(reply, Error(not_owned_runtime))
      stop_state(state)
    },
  )
  case lifetime.preparer {
    Some(preparer) -> process.demonitor_process(preparer)
    None -> Nil
  }
  process.send(reply, Ok(Nil))
  run(state, Lifetime(..lifetime, preparer: None))
}

fn lifecycle(running: Running(message)) -> process.Selector(Lifecycle) {
  process.new_selector()
  |> process.select_map(running.control, Control)
  |> process.select_specific_monitor(running.monitor, fn(_) { OwnerDown })
}

fn acknowledge_running(
  running: Running(message),
  caller: Pid,
  reply: Subject(Result(Nil, String)),
) -> Bool {
  use <- bool.guard(
    when: caller == running.runtime && process.is_alive(running.runtime),
    return: True,
  )
  process.send(reply, Error("only the live runtime may adopt the worker"))
  False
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
      case acknowledge_running(running, caller, reply) {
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

/// Next business message, or Error once the runtime is gone. A worker that
/// holds over a megabyte collects before it waits: the wait can last an hour,
/// and what its last message replaced would stay referenced through it.
pub fn receive(running: Running(message)) -> Result(message, Nil) {
  // A queued business message must not hide an already observed owner death.
  use <- bool.guard(
    when: !process.is_alive(running.runtime),
    return: Error(Nil),
  )
  albedo_process.collect_over(idle_words)
  case
    lifecycle(running)
    |> process.map_selector(Lifecycle)
    |> process.select_map(running.inbox, Business)
    |> process.selector_receive_forever
  {
    Business(message) -> Ok(message)
    Lifecycle(OwnerDown) -> Error(Nil)
    Lifecycle(Control(Adopt(caller, reply))) -> {
      reply_if_adopted(running, caller, reply)
      receive(running)
    }
  }
}

fn reply_if_adopted(
  running: Running(message),
  caller: Pid,
  reply: Subject(Result(Nil, String)),
) -> Nil {
  use <- bool.guard(
    when: !acknowledge_running(running, caller, reply),
    return: Nil,
  )
  process.send(reply, Ok(Nil))
}

/// A megabyte of heap and referenced binaries, in words.
const idle_words = 131_072

fn close(pid: Pid) -> Nil {
  let monitor = process.monitor(pid)
  // nolint: albedo_process_kill -- Kills unlinked owned worker on close.
  process.kill(pid)
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
}
