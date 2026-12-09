//// The process that owns the extension manager's supervisor for one store. It
//// traps the supervisor's exit, so a supervisor that gives up cannot take the
//// runtime down with it, and it stops the supervisor when the store closes.

import albedo_process
import albedo_protect
import gleam/erlang/atom
import gleam/erlang/process.{type Pid, type Subject}
import gleam/result

type Answer {
  Answered(Result(Nil, String))
  OwnerDown(process.Down)
}

type Ending {
  Ended
  OtherExit
}

/// Starts the supervisor `start` returns in an owner process and hands
/// `register` the owner's stop. It answers `Ok` only after `start` and
/// `register` both succeed while the supervisor and the store still run. On
/// any failure it answers only after the owner has stopped the supervisor
/// and exited, so nothing it started is left running.
pub fn start(
  store_owner: Pid,
  start: fn() -> Result(Pid, String),
  register: fn(fn() -> Nil) -> Result(Nil, String),
) -> Result(Nil, String) {
  start_owned(store_owner, start, register) |> result.replace(Nil)
}

/// As `start`, answering the owner's PID. The owner outlives every restart
/// the supervisor makes, and exits once the supervisor does, whether it gave
/// up or the store closed, so monitoring it tells a process when nothing the
/// supervisor runs will return.
pub fn start_owned(
  store_owner: Pid,
  start: fn() -> Result(Pid, String),
  register: fn(fn() -> Nil) -> Result(Nil, String),
) -> Result(Pid, String) {
  case store_owner == process.self() {
    True -> Error("extension startup cannot run on the store writer")
    False -> {
      let reply = process.new_subject()
      let owner =
        process.spawn_unlinked(fn() { own(store_owner, reply, start, register) })
      let monitor = process.monitor(owner)
      let answer =
        process.new_selector()
        |> process.select_map(reply, Answered)
        |> process.select_specific_monitor(monitor, OwnerDown)
        |> process.selector_receive_forever
      case answer {
        Answered(Ok(Nil)) -> {
          process.demonitor_process(monitor)
          Ok(owner)
        }
        Answered(Error(reason)) -> {
          await_down(monitor)
          Error(reason)
        }
        OwnerDown(down) ->
          Error(
            "extension startup owner stopped: "
            <> albedo_process.describe_down(down),
          )
      }
    }
  }
}

fn own(
  store_owner: Pid,
  reply: Subject(Result(Nil, String)),
  start: fn() -> Result(Pid, String),
  register: fn(fn() -> Nil) -> Result(Nil, String),
) -> Nil {
  process.trap_exits(True)
  let closed = process.monitor(store_owner)
  case start() {
    Error(reason) -> process.send(reply, Error(reason))
    Ok(supervisor) -> {
      let owner = process.self()
      let stop = process.new_subject()
      case
        albedo_protect.guarded(fn() {
          register(fn() { stop_owner(owner, stop) })
        })
      {
        Error(reason) ->
          process.send(
            reply,
            Error("extension shutdown registration failed: " <> reason),
          )
        Ok(Nil) ->
          case process.is_alive(supervisor) && process.is_alive(store_owner) {
            False ->
              process.send(reply, Error("extension stopped during startup"))
            True -> {
              process.send(reply, Ok(Nil))
              process.new_selector()
              |> process.select_map(stop, fn(_) { Ended })
              |> process.select_specific_monitor(closed, fn(_) { Ended })
              |> process.select_trapped_exits(fn(exit) {
                case exit.pid == supervisor {
                  True -> Ended
                  False -> OtherExit
                }
              })
              |> await_end
            }
          }
      }
      stop_supervisor(supervisor)
    }
  }
}

fn await_end(selector: process.Selector(Ending)) -> Nil {
  case process.selector_receive_forever(selector) {
    Ended -> Nil
    OtherExit -> await_end(selector)
  }
}

/// Runs in the store's writer at close: the owner stops the supervisor, and
/// this returns once the owner has exited.
fn stop_owner(owner: Pid, stop: Subject(Nil)) -> Nil {
  let monitor = process.monitor(owner)
  process.send(stop, Nil)
  await_down(monitor)
}

/// A shutdown signal lets OTP terminate the children before the supervisor's
/// DOWN. The manager's child specification allows no shutdown time, so a
/// blocked store read cannot keep the writer from running its close.
fn stop_supervisor(supervisor: Pid) -> Nil {
  let monitor = process.monitor(supervisor)
  process.send_abnormal_exit(supervisor, atom.create("shutdown"))
  await_down(monitor)
}

fn await_down(monitor: process.Monitor) -> Nil {
  process.new_selector()
  |> process.select_specific_monitor(monitor, fn(_) { Nil })
  |> process.selector_receive_forever
}
