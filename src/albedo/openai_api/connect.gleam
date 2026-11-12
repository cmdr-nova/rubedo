//// Select a usable connection under one establishment deadline. Socket and
//// process ownership stay in the native adapter; HTTP bytes are sent only by
//// the transport after this function returns.

import albedo/clock
import gleam/list

pub type Transport {
  Tcp
  Tls
}

pub type Family {
  Ipv4
  Ipv6
}

pub type Endpoint {
  Endpoint(transport: Transport, host: String, port: Int)
}

pub type Socket

pub type SocketOptions

pub type Reason

pub type Context

pub type Attempt

pub type Error {
  DeadlineExpired
  ConnectionFailed(reason: Reason)
}

type Phase {
  Connecting
  VerifyingTls
  Transferring
}

type Event {
  Ready(attempt: Attempt, socket: Socket)
  Failed(attempt: Attempt, phase: Phase, reason: Reason)
  WaitExpired
}

type Failure {
  Failure(family: Family, phase: Phase, reason: Reason)
}

/// A fresh connection's budget covers DNS, TCP, TLS, and socket handoff. Cleanup
/// confirms worker termination even when the deadline has already expired.
pub fn connect(
  endpoint: Endpoint,
  options: SocketOptions,
  tls_options: SocketOptions,
  timeout_ms: Int,
) -> Result(Socket, Error) {
  let deadline_ms = clock.monotonic_ms() + timeout_ms
  with_coordinator(fn(context) {
    let attempts =
      families(endpoint.host)
      |> list.map(fn(family) {
        #(
          family,
          start(context, endpoint, family, options, tls_options, deadline_ms),
        )
      })
    let result = choose(context, attempts, [], deadline_ms)
    cleanup(context)
    case result {
      Ok(socket) ->
        case publish(context, socket, deadline_ms) {
          Ok(socket) -> Ok(socket)
          Error(reason) -> Error(connection_error(reason))
        }
      Error(error) -> Error(error)
    }
  })
}

fn choose(
  context: Context,
  pending: List(#(Family, Attempt)),
  failures: List(Failure),
  deadline_ms: Int,
) -> Result(Socket, Error) {
  let remaining_ms = deadline_ms - clock.monotonic_ms()
  case remaining_ms <= 0, pending {
    True, _ -> Error(DeadlineExpired)
    False, [] -> Error(choose_error(list.reverse(failures)))
    False, _ ->
      case receive_event(context, remaining_ms) {
        Ready(attempt, socket) ->
          case adopt(context, attempt, socket, deadline_ms) {
            Ok(socket) -> Ok(socket)
            Error(reason) ->
              failed(
                context,
                pending,
                failures,
                attempt,
                Transferring,
                reason,
                deadline_ms,
              )
          }
        Failed(attempt, phase, reason) ->
          failed(
            context,
            pending,
            failures,
            attempt,
            phase,
            reason,
            deadline_ms,
          )
        WaitExpired -> Error(DeadlineExpired)
      }
  }
}

fn failed(
  context: Context,
  pending: List(#(Family, Attempt)),
  failures: List(Failure),
  attempt: Attempt,
  phase: Phase,
  reason: Reason,
  deadline_ms: Int,
) -> Result(Socket, Error) {
  let failures = case list.find(pending, fn(entry) { entry.1 == attempt }) {
    Ok(#(family, _)) -> [Failure(family, phase, reason), ..failures]
    Error(_) -> failures
  }
  choose(
    context,
    list.filter(pending, fn(entry) { entry.1 != attempt }),
    failures,
    deadline_ms,
  )
}

// A refusal on one family must not hide certificate verification failure on
// the other. Otherwise prefer a substantive failure over an absent family.
fn choose_error(failures: List(Failure)) -> Error {
  case
    list.find(failures, fn(failure) {
      case failure.phase {
        VerifyingTls -> True
        Connecting | Transferring -> False
      }
    })
  {
    Ok(failure) -> connection_error(failure.reason)
    Error(_) -> choose_connection_error(failures)
  }
}

fn choose_connection_error(failures: List(Failure)) -> Error {
  case list.find(failures, fn(failure) { !is_missing_family(failure.reason) }) {
    Ok(failure) -> connection_error(failure.reason)
    Error(_) ->
      case list.find(failures, fn(failure) { failure.family == Ipv4 }) {
        Ok(failure) -> connection_error(failure.reason)
        Error(_) ->
          case failures {
            [failure, ..] -> connection_error(failure.reason)
            [] -> DeadlineExpired
          }
      }
  }
}

fn connection_error(reason: Reason) -> Error {
  case is_timeout(reason) {
    True -> DeadlineExpired
    False -> ConnectionFailed(reason)
  }
}

@external(erlang, "albedo_connect", "with_coordinator")
fn with_coordinator(
  run: fn(Context) -> Result(Socket, Error),
) -> Result(Socket, Error)

@external(erlang, "albedo_connect", "families")
fn families(host: String) -> List(Family)

@external(erlang, "albedo_connect", "start")
fn start(
  context: Context,
  endpoint: Endpoint,
  family: Family,
  options: SocketOptions,
  tls_options: SocketOptions,
  deadline_ms: Int,
) -> Attempt

@external(erlang, "albedo_connect", "receive_event")
fn receive_event(context: Context, remaining_ms: Int) -> Event

@external(erlang, "albedo_connect", "adopt")
fn adopt(
  context: Context,
  attempt: Attempt,
  socket: Socket,
  deadline_ms: Int,
) -> Result(Socket, Reason)

@external(erlang, "albedo_connect", "cleanup")
fn cleanup(context: Context) -> Nil

@external(erlang, "albedo_connect", "publish")
fn publish(
  context: Context,
  socket: Socket,
  deadline_ms: Int,
) -> Result(Socket, Reason)

@external(erlang, "albedo_connect", "is_timeout")
fn is_timeout(reason: Reason) -> Bool

@external(erlang, "albedo_connect", "is_missing_family")
fn is_missing_family(reason: Reason) -> Bool
