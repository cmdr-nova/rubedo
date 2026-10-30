//// Monitored calls shared by actors and their clients.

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
      process.send(subject, make_request(reply))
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

@external(erlang, "albedo_actor_call", "with_reply")
fn with_reply(
  callee: process.Pid,
  run: fn(Subject(reply), process.Monitor) -> result,
) -> result

// A registered name can change owners after monitoring and before sending.
// Deliver to the monitored process, retaining the subject's selector tag.
@external(erlang, "albedo_actor_call", "send_to_owner")
fn send_to_owner(
  subject: Subject(message),
  owner: process.Pid,
  message: message,
) -> Nil
