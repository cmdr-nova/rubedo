//// Monitored calls shared by actors and their clients.

import albedo_protect
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process.{type Subject}

/// Why a call came back without a reply. The two cases need different
/// treatment: a timeout leaves the callee alive and the request possibly
/// already processed, while a dead callee means nothing will ever answer.
pub type CallError {
  TimedOut
  CalleeDown
}

/// Call an actor without panicking on a timeout or callee exit. The timeout
/// bounds the wait; it does not cancel work already accepted by the callee.
/// The caller chooses how to handle each failure.
pub fn try_call(
  subject: Subject(message),
  waiting timeout: Int,
  sending make_request: fn(Subject(reply)) -> message,
) -> Result(reply, CallError) {
  case process.subject_owner(subject) {
    Error(_) -> Error(CalleeDown)
    Ok(callee) -> {
      use reply, monitor <- with_reply(callee)
      send_to_owner(subject, callee, make_request(reply))
      let answer =
        process.new_selector()
        |> process.select_map(reply, Ok)
        |> process.select_specific_monitor(monitor, fn(_) { Error(CalleeDown) })
        |> process.selector_receive(timeout)
      case answer {
        Ok(outcome) -> outcome
        Error(_) -> Error(TimedOut)
      }
    }
  }
}

/// Wait for a reply or callee death, without treating a live callee's delay as
/// rejection. Use only when the caller must hold its ordering boundary until
/// the operation settles.
pub fn await_reply(
  subject: Subject(message),
  sending make_request: fn(Subject(reply)) -> message,
) -> Result(reply, CallError) {
  case process.subject_owner(subject) {
    Error(_) -> Error(CalleeDown)
    Ok(callee) -> {
      use reply, monitor <- with_reply(callee)
      send_to_owner(subject, callee, make_request(reply))
      process.new_selector()
      |> process.select_map(reply, Ok)
      |> process.select_specific_monitor(monitor, fn(_) { Error(CalleeDown) })
      |> process.selector_receive_forever
    }
  }
}

/// Send `message` to `subject`, dropping it if a named subject has no
/// registered owner. Delivers to the resolved pid so a concurrent exit cannot
/// panic.
pub fn try_send(subject: Subject(message), message: message) -> Nil {
  case process.subject_owner(subject) {
    Ok(owner) -> send_to_owner(subject, owner, message)
    Error(_) -> Nil
  }
}

/// Runs `run` with a reply subject and a monitor of `callee`. The monitor
/// doubles as the reply address, an alias: retiring it drops later replies,
/// and anything delivered before retirement leaves the caller's mailbox too.
pub fn with_reply(
  callee: process.Pid,
  run: fn(Subject(reply), process.Monitor) -> result,
) -> result {
  let alias = monitor(Process, callee, [Alias(Demonitor)])
  let reply = process.unsafely_create_subject(alias_address(alias), alias)
  albedo_protect.finally(
    run: fn() { run(reply, alias_monitor(alias)) },
    after: fn() {
      demonitor(alias, [Flush])
      flush(alias)
    },
  )
}

fn flush(alias: Dynamic) -> Nil {
  let stale =
    process.new_selector()
    |> process.select_record(tag: alias, fields: 1, mapping: fn(_) { Nil })
    |> process.selector_receive(0)
  case stale {
    Ok(Nil) -> flush(alias)
    Error(Nil) -> Nil
  }
}

// A registered name can change owners after monitoring and before sending.
// Deliver to the monitored process, retaining the subject's selector tag.
fn send_to_owner(
  subject: Subject(message),
  owner: process.Pid,
  message: message,
) -> Nil {
  let tag = case process.subject_name(subject) {
    Ok(name) -> to_dynamic(name)
    // `{subject, Owner, Tag}`: its tag is the third element.
    Error(Nil) -> element(3, subject)
  }
  process.send(process.unsafely_create_subject(owner, tag), message)
}

type MonitorKind {
  Process
}

type MonitorOption {
  Alias(AliasMode)
}

type AliasMode {
  Demonitor
}

type DemonitorOption {
  Flush
}

@external(erlang, "erlang", "monitor")
fn monitor(
  kind: MonitorKind,
  callee: process.Pid,
  options: List(MonitorOption),
) -> Dynamic

@external(erlang, "erlang", "demonitor")
fn demonitor(alias: Dynamic, options: List(DemonitorOption)) -> Bool

/// An alias is a reference messages can be sent to, like a pid.
@external(erlang, "gleam_stdlib", "identity")
fn alias_address(alias: Dynamic) -> process.Pid

/// The alias is the monitor's reference, so its DOWN message selects too.
@external(erlang, "gleam_stdlib", "identity")
fn alias_monitor(alias: Dynamic) -> process.Monitor

@external(erlang, "gleam_stdlib", "identity")
fn to_dynamic(value: a) -> Dynamic

@external(erlang, "erlang", "element")
fn element(index: Int, subject: Subject(message)) -> Dynamic
